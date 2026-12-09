ALTER TABLE integration_outbox DROP CONSTRAINT integration_outbox_delivery_id_fkey;
ALTER TABLE integration_outbox ADD COLUMN delivery_installation_id bigint;
UPDATE integration_outbox j SET delivery_installation_id=d.installation_id
  FROM webhook_deliveries d WHERE d.id=j.delivery_id;

ALTER TABLE webhook_deliveries DROP CONSTRAINT webhook_deliveries_pkey;
ALTER TABLE webhook_deliveries ADD PRIMARY KEY (installation_id,id);
ALTER TABLE integration_outbox ADD FOREIGN KEY (delivery_installation_id,delivery_id)
  REFERENCES webhook_deliveries(installation_id,id) MATCH FULL ON DELETE SET NULL;

CREATE OR REPLACE FUNCTION github_receive(delivery text, event_name text, installation bigint, repository bigint,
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
  INSERT INTO integration_outbox(board_id,integration_id,kind,item,data,delivery_id,delivery_installation_id)
    SELECT i.board_id,i.id,
      CASE event_name WHEN 'issue' THEN 'issue' WHEN 'label' THEN 'label' ELSE 'verify' END,
      CASE event_name WHEN 'issue' THEN issue::text WHEN 'label' THEN external_id::text ELSE '' END,
      CASE event_name WHEN 'issue' THEN event_data || jsonb_build_object('issue_id',external_id)
        ELSE '{}'::jsonb END,
      delivery,installation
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

CREATE OR REPLACE FUNCTION github_clean_queue() RETURNS void LANGUAGE sql AS $$
  WITH old_jobs AS (
    SELECT id FROM integration_outbox WHERE state='done' AND created_at<now()-interval '14 days'
      AND kind<>'create' LIMIT 500
  ), discarded AS (DELETE FROM integration_outbox WHERE id IN (SELECT id FROM old_jobs))
  DELETE FROM webhook_deliveries WHERE (installation_id,id) IN (
    SELECT installation_id,id FROM webhook_deliveries WHERE received_at<now()-interval '30 days' LIMIT 500
  )
$$;
