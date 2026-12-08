CREATE FUNCTION github_task_outbox() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  binding task_external_links%rowtype;
  integration board_integrations%rowtype;
  task_key text;
  labels_changed boolean := TG_TABLE_NAME='task_labels';
BEGIN
  IF current_setting('kanbeam.github_inbound',true)='on' THEN RETURN NULL; END IF;
  IF labels_changed THEN
    task_key := CASE WHEN TG_OP='DELETE' THEN OLD.task_id ELSE NEW.task_id END;
  ELSE task_key := NEW.id;
  END IF;
  SELECT * INTO binding FROM task_external_links WHERE task_id=task_key;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO integration FROM board_integrations WHERE id=binding.integration_id;
  IF integration.status<>'active' THEN RETURN NULL; END IF;
  IF labels_changed THEN
    IF NOT integration.sync_labels THEN RETURN NULL; END IF;
  ELSIF NOT ((integration.sync_title AND NEW.title<>OLD.title)
      OR (integration.sync_description AND NEW.description<>OLD.description)
      OR (integration.sync_state AND NEW.archived_at IS NULL AND OLD.archived_at IS NULL
        AND NEW.lane_id<>OLD.lane_id AND
        (EXISTS (SELECT FROM board_integration_done_lanes d WHERE d.integration_id=integration.id AND d.lane_id=NEW.lane_id)
         <> EXISTS (SELECT FROM board_integration_done_lanes d WHERE d.integration_id=integration.id AND d.lane_id=OLD.lane_id)))) THEN
    RETURN NULL;
  END IF;
  PERFORM github_enqueue(binding.board_id,integration.id,'push',task_key);
  RETURN NULL;
END $$;
CREATE TRIGGER github_task_changes AFTER UPDATE OF title,description,lane_id ON tasks
  FOR EACH ROW EXECUTE FUNCTION github_task_outbox();
CREATE TRIGGER github_task_label_changes AFTER INSERT OR DELETE ON task_labels
  FOR EACH ROW EXECUTE FUNCTION github_task_outbox();

CREATE FUNCTION github_remember_detached_task() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF pg_trigger_depth()=1 THEN
    INSERT INTO github_detached_issues
      SELECT integration_id,issue_id FROM task_external_links WHERE board_id=OLD.board_id AND task_id=OLD.id
      ON CONFLICT DO NOTHING;
  END IF;
  RETURN OLD;
END $$;
CREATE TRIGGER github_detach_task BEFORE DELETE ON tasks
  FOR EACH ROW EXECUTE FUNCTION github_remember_detached_task();

CREATE FUNCTION github_local_label_changed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF current_setting('kanbeam.github_inbound',true) IS DISTINCT FROM 'on' AND NEW.name<>OLD.name THEN
    INSERT INTO integration_outbox(board_id,integration_id,kind,item)
      SELECT link.board_id,link.integration_id,'push',link.task_id FROM task_labels tl
      JOIN task_external_links link ON link.board_id=tl.board_id AND link.task_id=tl.task_id
      JOIN board_integrations i ON i.id=link.integration_id
      WHERE tl.board_id=NEW.board_id AND tl.label_id=NEW.id AND i.status='active' AND i.sync_labels
      ON CONFLICT (integration_id,kind,item) WHERE state='pending' DO NOTHING;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER github_local_label_changes AFTER UPDATE OF name ON labels
  FOR EACH ROW EXECUTE FUNCTION github_local_label_changed();

CREATE FUNCTION github_mark_completion_lane() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  UPDATE lanes SET completes_tasks=true WHERE board_id=NEW.board_id AND id=NEW.lane_id AND NOT completes_tasks;
  IF FOUND THEN
    UPDATE tasks SET completed_at=now() WHERE board_id=NEW.board_id AND lane_id=NEW.lane_id
      AND archived_at IS NULL AND completed_at IS NULL;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER github_done_lane_setting AFTER INSERT ON board_integration_done_lanes
  FOR EACH ROW EXECUTE FUNCTION github_mark_completion_lane();

CREATE FUNCTION github_projection(payload jsonb, fields jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'title',CASE WHEN fields ? 'title' THEN payload->'title' END,
    'body',CASE WHEN fields ? 'body' THEN payload->'body' END,
    'state',CASE WHEN fields ? 'state' THEN payload->'state' END,
    'labels',CASE WHEN fields ? 'labels' THEN to_jsonb(ARRAY(SELECT payload_label->>'name'
      FROM jsonb_array_elements(payload->'labels') payload_label ORDER BY payload_label->>'name')) END))
$$;

CREATE FUNCTION github_push_context(job_id bigint, lease text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object(
    'number',link.issue_number,'issue_id',link.issue_id,
    'desired',fields.value,'baseline',github_projection(link.remote,fields.value),
    'labels',coalesce(labels.details,'[]'))::text
  FROM integration_outbox j JOIN board_integrations i ON i.id=j.integration_id AND i.status='active'
  JOIN members m ON m.board_id=i.board_id AND m.account_id=i.owner_id AND m.role='owner'
  JOIN tasks t ON t.board_id=j.board_id AND t.id=j.item
  JOIN task_external_links link ON link.integration_id=i.id AND link.task_id=t.id
  CROSS JOIN LATERAL (
    SELECT jsonb_agg(jsonb_build_object('name',l.name,'color',substring(l.color FROM 2),
      'description',l.description) ORDER BY l.name) AS details
    FROM task_labels tl JOIN labels l ON l.board_id=tl.board_id AND l.id=tl.label_id
    WHERE tl.board_id=t.board_id AND tl.task_id=t.id AND i.sync_labels
  ) labels
  CROSS JOIN LATERAL (
    SELECT jsonb_strip_nulls(jsonb_build_object(
      'title',CASE WHEN i.sync_title THEN t.title END,
      'body',CASE WHEN i.sync_description THEN t.description END,
      'labels',CASE WHEN i.sync_labels THEN coalesce((SELECT jsonb_agg(info->>'name') FROM
        jsonb_array_elements(labels.details) info),'[]'::jsonb) END,
      'state',CASE WHEN i.sync_state AND t.archived_at IS NULL THEN
        CASE WHEN EXISTS (SELECT FROM board_integration_done_lanes d WHERE d.integration_id=i.id AND d.lane_id=t.lane_id)
          THEN 'closed' ELSE 'open' END END)) AS value
  ) fields
  WHERE j.id=job_id AND j.state='leased' AND j.lease_token=lease
$$;

CREATE FUNCTION github_create_context(job_id bigint, lease text) RETURNS text LANGUAGE sql AS $$
  SELECT jsonb_build_object('title',t.title,'body',t.description,
    'marker',j.data->>'marker','started',j.data->>'started')::text
    FROM integration_outbox j JOIN board_integrations i ON i.id=j.integration_id AND i.status='active'
    JOIN members m ON m.board_id=i.board_id AND m.account_id=i.owner_id AND m.role='owner'
    JOIN tasks t ON t.board_id=j.board_id AND t.id=j.item
    WHERE j.id=job_id AND j.state='leased' AND j.lease_token=lease
      AND NOT EXISTS (SELECT FROM task_external_links link WHERE link.task_id=t.id)
$$;

CREATE FUNCTION github_begin_create(job_id bigint, lease text) RETURNS text LANGUAGE sql AS $$
  UPDATE integration_outbox j SET data=jsonb_build_object('marker',gen_random_uuid()::text,'started',now()-interval '5 minutes')
  FROM board_integrations i JOIN members m ON m.board_id=i.board_id AND m.account_id=i.owner_id AND m.role='owner'
  WHERE j.id=job_id AND j.state='leased' AND j.lease_token=lease AND j.kind='create'
    AND i.id=j.integration_id AND i.status='active' AND NOT(j.data ? 'marker')
    AND EXISTS (SELECT FROM tasks t WHERE t.id=j.item AND t.board_id=j.board_id)
  RETURNING j.data->>'marker'
$$;

CREATE FUNCTION github_scan_advance(job_id bigint, lease text, more boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE j integration_outbox%rowtype;
DECLARE page integer;
DECLARE mode text;
BEGIN
  SELECT * INTO j FROM integration_outbox WHERE id=job_id AND lease_token=lease AND state='leased';
  IF NOT FOUND THEN RETURN ''; END IF;
  page := (j.data->>'page')::integer + 1;
  mode := j.data->>'mode';
  IF more THEN
    PERFORM github_enqueue(j.board_id,j.integration_id,'scan',mode||':'||page,
      j.data||jsonb_build_object('page',page));
  ELSIF mode='reconcile' THEN
    UPDATE board_integrations SET last_scan=greatest(last_scan,(j.data->>'started')::timestamptz)
      WHERE id=j.integration_id;
  END IF;
  RETURN j.board_id;
END $$;

CREATE OR REPLACE FUNCTION task_card(t tasks) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('id',t.id,'title',t.title,'description',t.description,'priority',t.priority,
    'assignee',coalesce(t.assignee,''),'position',t.position,'lane',t.lane_id,
    'completed',t.completed_at,'archived',t.archived_at,
    'labels',coalesce((SELECT jsonb_agg(tl.label_id ORDER BY tl.label_id) FROM task_labels tl
      WHERE tl.board_id=t.board_id AND tl.task_id=t.id),'[]'),
    'github',(SELECT jsonb_build_object('repository',coalesce(i.public_name,r.display_name),
      'number',link.issue_number,'status',CASE WHEN i.status<>'active' THEN i.status
        WHEN job.state='failed' THEN 'failed' WHEN job.state IN ('pending','leased') THEN 'pending' ELSE 'synced' END)
      FROM task_external_links link JOIN board_integrations i ON i.id=link.integration_id
      JOIN github_repositories r USING (installation_id,repository_id)
      LEFT JOIN LATERAL (SELECT j.state FROM integration_outbox j WHERE j.integration_id=i.id AND j.item=t.id
        AND j.kind IN ('push','create') ORDER BY j.id DESC LIMIT 1) job ON true
      WHERE link.board_id=t.board_id AND link.task_id=t.id),
    'github_request',(SELECT j.state FROM integration_outbox j
      WHERE j.board_id=t.board_id AND j.item=t.id AND j.kind='create' ORDER BY j.id DESC LIMIT 1))
$$;
CREATE INDEX integration_outbox_create_task ON integration_outbox(board_id,item,id DESC) WHERE kind='create';
