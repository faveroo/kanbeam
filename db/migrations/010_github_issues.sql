ALTER TABLE board_integrations ADD COLUMN public_name text;
CREATE FUNCTION label_name_key(label_name text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT lower(normalize(label_name) COLLATE "pg_c_utf8")
$$;

-- Merge case variants accepted by databases initialized without Unicode case mapping.
WITH dictionary AS (
  SELECT id,board_id,first_value(id) OVER (PARTITION BY board_id,label_name_key(name) ORDER BY id) AS chosen
  FROM labels
), carried AS (
  INSERT INTO task_labels(board_id,task_id,label_id)
    SELECT tl.board_id,tl.task_id,d.chosen FROM task_labels tl JOIN dictionary d ON d.id=tl.label_id
    WHERE d.id<>d.chosen ON CONFLICT DO NOTHING
)
DELETE FROM labels WHERE id IN (SELECT id FROM dictionary WHERE id<>chosen);
DROP INDEX labels_board_name;
CREATE UNIQUE INDEX labels_board_name ON labels(board_id,label_name_key(name));

CREATE TABLE github_detached_issues (
  integration_id text NOT NULL REFERENCES board_integrations ON DELETE CASCADE,
  issue_id bigint NOT NULL,
  PRIMARY KEY (integration_id,issue_id)
);
CREATE TABLE github_label_links (
  board_id text NOT NULL,
  integration_id text NOT NULL,
  external_id bigint NOT NULL,
  label_id text NOT NULL,
  managed boolean NOT NULL,
  PRIMARY KEY (integration_id,external_id),
  FOREIGN KEY (board_id,integration_id) REFERENCES board_integrations(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id,label_id) REFERENCES labels(board_id,id) ON DELETE CASCADE
);
CREATE INDEX github_label_links_local ON github_label_links(board_id,label_id);

CREATE FUNCTION github_label(target text, integration text, payload jsonb) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  existing github_label_links%rowtype;
  label_external_id bigint := (payload->>'id')::bigint;
  label_name text := btrim(payload->>'name');
  label_color text := '#'||lower(payload->>'color');
  label_description text := coalesce(payload->>'description','');
  item text;
  owned boolean := false;
BEGIN
  IF label_external_id IS NULL OR label_name IS NULL OR label_name='' OR label_color !~ '^#[a-f0-9]{6}$'
    THEN RETURN NULL; END IF;
  SELECT * INTO existing FROM github_label_links g WHERE g.integration_id=integration AND g.external_id=label_external_id;
  IF FOUND THEN
    IF existing.managed AND NOT EXISTS (
      SELECT FROM labels l WHERE l.board_id=target AND l.id<>existing.label_id
        AND label_name_key(l.name)=label_name_key(label_name)
    ) THEN
      UPDATE labels SET name=label_name,color=label_color,description=label_description
        WHERE id=existing.label_id AND (name,color,description) IS DISTINCT FROM (label_name,label_color,label_description);
    END IF;
    RETURN existing.label_id;
  END IF;
  SELECT id INTO item FROM labels l WHERE l.board_id=target AND label_name_key(l.name)=label_name_key(label_name);
  IF item IS NULL THEN
    IF (SELECT count(*) FROM labels l WHERE l.board_id=target)>=500 THEN RETURN NULL; END IF;
    INSERT INTO labels(board_id,name,color,description) VALUES (target,label_name,label_color,label_description)
      RETURNING id INTO item;
    owned := true;
  END IF;
  INSERT INTO github_label_links VALUES (target,integration,label_external_id,item,owned);
  RETURN item;
END $$;

CREATE FUNCTION github_apply_issue(job_id bigint, lease text, payload jsonb, mode text)
RETURNS text LANGUAGE plpgsql SET kanbeam.github_inbound='on' AS $$
DECLARE
  job integration_outbox%rowtype;
  integration board_integrations%rowtype;
  link task_external_links%rowtype;
  card tasks%rowtype;
  stable_id bigint := (payload->>'id')::bigint;
  number bigint := (payload->>'number')::bigint;
  observed timestamptz := (payload->>'updated_at')::timestamptz;
  closed_date timestamptz := coalesce((payload->>'closed_at')::timestamptz,observed);
  destination text;
  completed boolean := payload->>'state'='closed';
  unarchive boolean := false;
  restored timestamptz;
  task_key text;
  prior_assignee text;
  selected_assignee text;
  selected_labels text[];
  desired_labels text[];
  changed boolean := false;
  dirty integer;
  label_payload jsonb;
BEGIN
  SELECT * INTO job FROM integration_outbox WHERE id=job_id AND state='leased' AND lease_token=lease;
  IF NOT FOUND THEN RETURN ''; END IF;
  PERFORM 1 FROM boards WHERE id=job.board_id FOR UPDATE;
  SELECT * INTO integration FROM board_integrations i
    WHERE i.id=job.integration_id AND i.status='active'
      AND EXISTS (SELECT FROM members m WHERE m.board_id=i.board_id AND m.account_id=i.owner_id AND m.role='owner');
  IF NOT FOUND OR (job.kind='issue' AND coalesce((job.data->>'issue_id')::bigint,stable_id)<>stable_id)
    THEN RETURN ''; END IF;
  SELECT * INTO link FROM task_external_links l WHERE l.integration_id=integration.id AND l.issue_id=stable_id;
  IF link.updated_at>observed THEN RETURN ''; END IF;
  IF mode<>'push_ack' AND mode<>'conflict' AND link.task_id IS NOT NULL AND EXISTS (
    SELECT FROM integration_outbox j WHERE j.integration_id=integration.id AND j.kind='push'
      AND j.item=link.task_id AND j.state IN ('pending','leased')
  ) THEN
    -- Pending mutations compare their baseline with GitHub before deciding which side wins.
    RETURN '';
  END IF;
  task_key := link.task_id;
  IF task_key IS NULL THEN
    IF EXISTS (SELECT FROM github_detached_issues d WHERE d.integration_id=integration.id AND d.issue_id=stable_id)
      THEN RETURN ''; END IF;
    IF mode='create_ack' THEN
      SELECT id INTO task_key FROM tasks t WHERE t.board_id=job.board_id AND t.id=job.item
        AND job.data->>'marker'=payload->>'marker';
      IF task_key IS NULL THEN RETURN ''; END IF;
    ELSIF payload->>'marker' IS NOT NULL THEN
      SELECT t.id INTO task_key FROM integration_outbox j JOIN tasks t ON t.board_id=j.board_id AND t.id=j.item
        WHERE j.integration_id=integration.id AND j.kind='create' AND j.data->>'marker'=payload->>'marker'
          AND NOT EXISTS (SELECT FROM task_external_links xl WHERE xl.task_id=t.id)
        LIMIT 1;
      IF task_key IS NOT NULL THEN mode := 'create_ack'; END IF;
    END IF;
    IF task_key IS NULL AND (mode='import' OR (mode='issue' AND coalesce((job.data->>'opened')::boolean,false))
      OR (mode='reconcile' AND (payload->>'created_at')::timestamptz>=integration.active_since)) THEN
      SELECT l.id INTO destination FROM lanes l JOIN board_integration_done_lanes d ON d.lane_id=l.id
        WHERE d.integration_id=integration.id ORDER BY l.position LIMIT 1;
      IF NOT (completed AND integration.sync_state) THEN destination := integration.new_lane; END IF;
      INSERT INTO tasks(board_id,lane_id,title,description,priority,position,completed_at)
        VALUES (job.board_id,destination,coalesce(nullif(btrim(payload->>'title'),''),'Issue #'||number),
          CASE WHEN integration.sync_description THEN coalesce(payload->>'body','') ELSE '' END,
          'medium',next_task_position(job.board_id,destination),
          CASE WHEN completed AND integration.sync_state THEN closed_date END)
        RETURNING id INTO task_key;
    END IF;
    IF task_key IS NULL THEN RETURN ''; END IF;
    INSERT INTO task_external_links VALUES(job.board_id,integration.id,task_key,stable_id,number,payload,observed);
    changed := true;
  END IF;
  IF mode IN ('push_ack','create_ack') THEN
    UPDATE task_external_links SET remote=payload,updated_at=observed,issue_number=number
      WHERE integration_id=integration.id AND issue_id=stable_id;
    IF mode='create_ack' THEN
      UPDATE integration_outbox j SET state='done',error=NULL,lease_token=NULL
        WHERE j.id<>job.id AND j.integration_id=integration.id AND j.kind='create' AND j.item=task_key
          AND j.data->>'marker'=payload->>'marker' AND j.state IN ('pending','failed','leased');
      PERFORM github_enqueue(job.board_id,integration.id,'push',task_key);
    END IF;
  ELSE
    SELECT * INTO card FROM tasks WHERE id=task_key AND board_id=job.board_id;
    SELECT i.account_id INTO selected_assignee
      FROM jsonb_array_elements_text(payload->'assignees') WITH ORDINALITY a(github_id,position)
      JOIN github_identities i ON i.github_user_id=a.github_id::bigint
      JOIN members m ON m.board_id=job.board_id AND m.account_id=i.account_id
      ORDER BY a.position LIMIT 1;
    SELECT i.account_id INTO prior_assignee
      FROM jsonb_array_elements_text(link.remote->'assignees') WITH ORDINALITY a(github_id,position)
      JOIN github_identities i ON i.github_user_id=a.github_id::bigint
      ORDER BY a.position LIMIT 1;
    IF NOT integration.sync_assignees OR (selected_assignee IS NULL AND prior_assignee IS DISTINCT FROM card.assignee)
      THEN selected_assignee := card.assignee; END IF;
    destination := card.lane_id;
    restored := card.restored_at;
    IF integration.sync_state AND completed AND NOT EXISTS (
      SELECT FROM board_integration_done_lanes d WHERE d.integration_id=integration.id AND d.lane_id=card.lane_id
    ) THEN
      SELECT l.id INTO destination FROM lanes l JOIN board_integration_done_lanes d ON d.lane_id=l.id
        WHERE d.integration_id=integration.id ORDER BY l.position LIMIT 1;
    ELSIF integration.sync_state AND NOT completed AND (
      link.remote->>'state'='closed' OR coalesce((job.data->>'reopened_at')::timestamptz,'-infinity')>=observed
      OR EXISTS (SELECT FROM board_integration_done_lanes d WHERE d.integration_id=integration.id AND d.lane_id=card.lane_id)
    ) THEN
      destination := integration.reopen_lane;
      unarchive := card.archived_at IS NOT NULL AND card.archived_at<=observed;
      IF unarchive THEN restored := now(); END IF;
    END IF;
    IF destination<>card.lane_id AND card.archived_at IS NULL THEN
      UPDATE tasks SET position=position-1 WHERE board_id=job.board_id AND lane_id=card.lane_id
        AND archived_at IS NULL AND position>card.position;
    END IF;
    IF (destination<>card.lane_id AND card.archived_at IS NULL) OR unarchive THEN
      card.position := next_task_position(job.board_id,destination);
    END IF;
    IF unarchive THEN card.archived_at := NULL; END IF;
    IF integration.sync_state THEN
      card.completed_at := CASE WHEN completed THEN coalesce(card.completed_at,closed_date) END;
    END IF;
    IF integration.sync_title THEN card.title := coalesce(nullif(btrim(payload->>'title'),''),card.title); END IF;
    IF integration.sync_description THEN card.description := coalesce(payload->>'body',''); END IF;
    UPDATE tasks t SET title=card.title,description=card.description,assignee=selected_assignee,lane_id=destination,
      position=card.position,completed_at=card.completed_at,archived_at=card.archived_at,restored_at=restored
      WHERE t.id=task_key AND
        (t.title,t.description,t.assignee,t.lane_id,t.position,t.completed_at,t.archived_at,t.restored_at)
        IS DISTINCT FROM (card.title,card.description,selected_assignee,destination,card.position,card.completed_at,card.archived_at,restored);
    changed := changed OR FOUND;

    IF integration.sync_labels THEN
      changed := changed OR link.remote->'labels' IS DISTINCT FROM payload->'labels';
      selected_labels := ARRAY[]::text[];
      FOR label_payload IN SELECT value FROM jsonb_array_elements(payload->'labels') LIMIT 100 LOOP
        selected_labels := array_append(selected_labels,github_label(job.board_id,integration.id,label_payload));
      END LOOP;
      selected_labels := array_remove(selected_labels,NULL);
      SELECT ARRAY(SELECT g.label_id FROM github_label_links g WHERE g.integration_id=integration.id
        AND g.external_id IN (SELECT (label->>'id')::bigint FROM jsonb_array_elements(link.remote->'labels') label))
        INTO desired_labels;
      DELETE FROM task_labels tl WHERE tl.board_id=job.board_id AND tl.task_id=task_key
        AND tl.label_id=ANY(desired_labels) AND NOT(tl.label_id=ANY(selected_labels));
      changed := changed OR FOUND;
      INSERT INTO task_labels SELECT DISTINCT job.board_id,task_key,id FROM unnest(selected_labels) id
        ON CONFLICT DO NOTHING;
      changed := changed OR FOUND;
    END IF;
    UPDATE task_external_links SET remote=payload,updated_at=observed,issue_number=number
      WHERE integration_id=integration.id AND issue_id=stable_id AND (remote,updated_at,issue_number) IS DISTINCT FROM (payload,observed,number);
    IF mode='conflict' THEN
      UPDATE integration_outbox SET state='done',error=NULL WHERE integration_id=integration.id
        AND kind='push' AND integration_outbox.item=task_key AND state='pending';
      GET DIAGNOSTICS dirty = ROW_COUNT;
      changed := changed OR dirty>0;
    END IF;
  END IF;
  IF changed THEN
    PERFORM record_board_change(integration.owner_id,job.board_id,gen_random_uuid()::text,'github.issue','',
      '#'||number);
    RETURN job.board_id;
  END IF;
  RETURN '';
END $$;

CREATE FUNCTION github_public_name(job_id bigint, lease text, repository_name text) RETURNS text
LANGUAGE sql AS $$
  UPDATE board_integrations i SET public_name=repository_name
  FROM integration_outbox j WHERE j.id=job_id AND j.integration_id=i.id AND j.lease_token=lease
    AND i.status IN ('active','checking','blocked')
  RETURNING i.id
$$;

CREATE FUNCTION github_apply_label(job_id bigint, lease text, payload jsonb)
RETURNS text LANGUAGE plpgsql SET kanbeam.github_inbound='on' AS $$
DECLARE
  job integration_outbox%rowtype;
  binding github_label_links%rowtype;
  owner text;
BEGIN
  SELECT * INTO job FROM integration_outbox WHERE id=job_id AND lease_token=lease AND state='leased';
  IF NOT FOUND THEN RETURN ''; END IF;
  PERFORM 1 FROM boards WHERE id=job.board_id FOR UPDATE;
  SELECT owner_id INTO owner FROM board_integrations i WHERE i.id=job.integration_id
    AND i.status='active' AND i.sync_labels
    AND EXISTS (SELECT FROM members m WHERE m.board_id=i.board_id AND m.role='owner' AND m.account_id=i.owner_id);
  IF NOT FOUND THEN RETURN ''; END IF;
  SELECT * INTO binding FROM github_label_links g WHERE g.integration_id=job.integration_id
    AND g.external_id=job.item::bigint;
  IF NOT FOUND THEN RETURN ''; END IF;
  IF payload IS NOT NULL THEN
    IF (payload->>'id')::bigint=binding.external_id THEN
      PERFORM github_label(job.board_id,job.integration_id,payload);
    END IF;
  ELSE
    DELETE FROM github_label_links g WHERE g.integration_id=job.integration_id AND g.external_id=binding.external_id;
    IF NOT EXISTS (SELECT FROM github_label_links g WHERE g.integration_id=job.integration_id AND g.label_id=binding.label_id) THEN
      DELETE FROM task_labels tl USING task_external_links link WHERE tl.board_id=job.board_id AND tl.label_id=binding.label_id
        AND link.integration_id=job.integration_id AND link.task_id=tl.task_id;
    END IF;
    IF binding.managed AND NOT EXISTS (SELECT FROM task_labels tl WHERE tl.board_id=job.board_id AND tl.label_id=binding.label_id)
      AND NOT EXISTS (SELECT FROM github_label_links g WHERE g.board_id=job.board_id AND g.label_id=binding.label_id)
    THEN DELETE FROM labels WHERE board_id=job.board_id AND id=binding.label_id; END IF;
  END IF;
  PERFORM record_board_change(owner,job.board_id,gen_random_uuid()::text,'github.label','','GitHub');
  RETURN job.board_id;
END $$;
