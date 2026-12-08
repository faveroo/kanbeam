ALTER TABLE webhook_deliveries ADD COLUMN event text NOT NULL,
  ADD COLUMN installation_id bigint NOT NULL,
  ADD COLUMN repository_id bigint,
  ADD COLUMN issue_number bigint;
ALTER TABLE integration_outbox ADD COLUMN delivery_id text REFERENCES webhook_deliveries ON DELETE SET NULL;
ALTER TABLE board_integrations ADD COLUMN active_since timestamptz,
  ADD COLUMN last_scan timestamptz;

CREATE TABLE github_api_backoff (
  installation_id bigint PRIMARY KEY REFERENCES github_installations ON DELETE CASCADE,
  until_at timestamptz NOT NULL
);
CREATE TABLE github_global_backoff (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  until_at timestamptz NOT NULL
);

CREATE FUNCTION github_receive(delivery text, event_name text, installation bigint, repository bigint,
                               issue bigint, external_id bigint, event_data jsonb)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (
    SELECT FROM board_integrations i WHERE i.installation_id=installation
      AND (repository=0 OR i.repository_id=repository) AND i.status IN ('active','checking','blocked')
  ) THEN RETURN false; END IF;
  INSERT INTO webhook_deliveries(id,event,installation_id,repository_id,issue_number)
    VALUES (delivery,event_name,installation,nullif(repository,0),nullif(issue,0)) ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN RETURN false; END IF;
  INSERT INTO integration_outbox(board_id,integration_id,kind,item,data,delivery_id)
    SELECT i.board_id,i.id,
      CASE event_name WHEN 'issue' THEN 'issue' WHEN 'label' THEN 'label' ELSE 'verify' END,
      CASE event_name WHEN 'issue' THEN issue::text WHEN 'label' THEN external_id::text ELSE '' END,
      CASE event_name WHEN 'issue' THEN event_data || jsonb_build_object('issue_id',external_id)
        ELSE '{}'::jsonb END,
      delivery
    FROM board_integrations i
    WHERE i.installation_id=installation AND (repository=0 OR i.repository_id=repository)
      AND (i.status='active' OR (event_name='access' AND i.status IN ('checking','blocked')))
    ON CONFLICT (integration_id,kind,item) WHERE state='pending' DO UPDATE SET
      data=CASE WHEN excluded.kind='issue' THEN integration_outbox.data || excluded.data ||
        jsonb_build_object('opened',coalesce((integration_outbox.data->>'opened')::boolean,false)
          OR coalesce((excluded.data->>'opened')::boolean,false),
        'reopened_at',greatest(integration_outbox.data->>'reopened_at', excluded.data->>'reopened_at'))
        ELSE integration_outbox.data END;
  RETURN true;
END $$;

CREATE FUNCTION github_schedule() RETURNS void LANGUAGE plpgsql AS $$
DECLARE item board_integrations%rowtype;
BEGIN
  FOR item IN SELECT i.* FROM board_integrations i WHERE i.status='active' AND i.reconcile_at<=now()
    ORDER BY i.reconcile_at LIMIT 8 FOR UPDATE SKIP LOCKED
  LOOP
    PERFORM github_enqueue(item.board_id,item.id,'scan','reconcile:1',
      jsonb_build_object('mode','reconcile','page',1,'since',coalesce(item.last_scan,item.active_since)-interval '2 minutes',
        'started',now()));
    UPDATE board_integrations SET reconcile_at=now()+interval '30 minutes' WHERE id=item.id;
  END LOOP;
END $$;

CREATE FUNCTION github_claim() RETURNS text LANGUAGE sql AS $$
  WITH expired AS (
    UPDATE integration_outbox j SET state='done',lease_token=NULL WHERE j.state='leased' AND j.available_at<=now()
      AND EXISTS (SELECT FROM integration_outbox n WHERE n.integration_id=j.integration_id
        AND n.kind=j.kind AND n.item=j.item AND n.state='pending')
  ), candidate AS (
    SELECT j.id FROM integration_outbox j JOIN board_integrations i ON i.id=j.integration_id
      LEFT JOIN github_api_backoff budget ON budget.installation_id=i.installation_id
      JOIN members m ON m.board_id=i.board_id AND m.account_id=i.owner_id AND m.role='owner'
    WHERE j.state IN ('pending','leased') AND j.available_at<=now()
      AND (budget.until_at IS NULL OR budget.until_at<=now())
      AND NOT EXISTS (SELECT FROM github_global_backoff WHERE until_at>now())
      AND (i.status='active' OR (j.kind='verify' AND i.status IN ('checking','blocked')))
      AND NOT (j.state='leased' AND EXISTS (SELECT FROM integration_outbox n WHERE n.integration_id=j.integration_id
        AND n.kind=j.kind AND n.item=j.item AND n.state='pending'))
      AND NOT EXISTS (SELECT FROM integration_outbox peer WHERE peer.integration_id=j.integration_id
        AND peer.id<>j.id AND peer.state='leased' AND peer.available_at>now())
    ORDER BY j.available_at,j.id LIMIT 1 FOR UPDATE OF j SKIP LOCKED
  ), claimed AS (
    UPDATE integration_outbox j SET state='leased',attempts=attempts+1,
      available_at=now()+interval '10 minutes',lease_token=gen_random_uuid()::text
      FROM candidate c WHERE j.id=c.id RETURNING j.*
  )
  SELECT (to_jsonb(j) || jsonb_build_object('installation',i.installation_id,'repository',i.repository_id))::text
    FROM claimed j JOIN board_integrations i ON i.id=j.integration_id
$$;

CREATE FUNCTION github_job_result(job_id bigint, lease text, result text, failure text, wait_seconds integer)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  job integration_outbox%rowtype;
  integration board_integrations%rowtype;
  new_state text;
BEGIN
  SELECT i.* INTO integration FROM integration_outbox j JOIN board_integrations i ON i.id=j.integration_id
    WHERE j.id=job_id AND j.lease_token=lease;
  IF NOT FOUND THEN RETURN ''; END IF;
  -- All changes visible to clients serialize through the board revision.
  PERFORM 1 FROM boards WHERE id=integration.board_id FOR UPDATE;
  SELECT * INTO job FROM integration_outbox WHERE id=job_id AND state='leased' AND lease_token=lease FOR UPDATE;
  IF NOT FOUND THEN RETURN ''; END IF;
  IF wait_seconds>0 THEN
    INSERT INTO github_api_backoff VALUES (integration.installation_id,now()+make_interval(secs=>wait_seconds))
      ON CONFLICT (installation_id) DO UPDATE SET until_at=greatest(github_api_backoff.until_at,excluded.until_at);
    INSERT INTO github_global_backoff (until_at) VALUES (now()+make_interval(secs=>wait_seconds))
      ON CONFLICT (singleton) DO UPDATE SET until_at=greatest(github_global_backoff.until_at,excluded.until_at);
  END IF;
  IF result='blocked' THEN
    UPDATE board_integrations SET status='blocked' WHERE id=integration.id AND status<>'paused';
  ELSIF result='done' AND job.kind='verify' THEN
    UPDATE board_integrations SET status='active',active_since=coalesce(active_since,now()),
      reconcile_at=now() WHERE id=integration.id AND status<>'paused';
  END IF;
  new_state := CASE WHEN result='done' THEN 'done'
    WHEN result IN ('failed','blocked') OR job.attempts>=8 THEN 'failed'
    WHEN EXISTS (SELECT FROM integration_outbox j WHERE j.integration_id=job.integration_id
      AND j.kind=job.kind AND j.item=job.item AND j.state='pending') THEN 'done'
    ELSE 'pending' END;
  UPDATE integration_outbox SET state=CASE WHEN new_state='pending' THEN 'leased' ELSE new_state END,lease_token=NULL,
    error=CASE WHEN new_state IN ('pending','failed') THEN failure END,
    available_at=now()+make_interval(secs=>greatest(wait_seconds,
      least(900,2^least(job.attempts,9)::integer*2) + floor(random()*8)::integer))
    WHERE id=job_id;
  IF job.kind IN ('push','create','verify') OR new_state='failed' THEN
    UPDATE boards SET version=version+1 WHERE id=job.board_id;
    RETURN job.board_id;
  END IF;
  RETURN '';
END $$;

CREATE FUNCTION github_clean_queue() RETURNS void LANGUAGE sql AS $$
  WITH old_jobs AS (
    SELECT id FROM integration_outbox WHERE state='done' AND created_at<now()-interval '14 days'
      AND kind<>'create' LIMIT 500
  ), discarded AS (DELETE FROM integration_outbox WHERE id IN (SELECT id FROM old_jobs))
  DELETE FROM webhook_deliveries WHERE id IN (
    SELECT id FROM webhook_deliveries WHERE received_at<now()-interval '30 days' LIMIT 500
  )
$$;
