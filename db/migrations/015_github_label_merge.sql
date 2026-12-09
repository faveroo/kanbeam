CREATE FUNCTION github_complete_push(job_id bigint, lease text, payload jsonb, context jsonb, reconcile boolean)
RETURNS text LANGUAGE plpgsql SET kanbeam.github_inbound='on' AS $$
DECLARE
  job integration_outbox%rowtype;
  link task_external_links%rowtype;
  current_fields jsonb;
  sent_fields jsonb := context->'desired';
  sent_names text[];
  remote_labels text[] := '{}';
  label_payload jsonb;
  local_label text;
  result_board text;
  owner text;
  changed boolean := false;
BEGIN
  SELECT * INTO job FROM integration_outbox WHERE id=job_id AND lease_token=lease AND state='leased';
  IF NOT FOUND THEN RETURN ''; END IF;
  PERFORM 1 FROM boards WHERE id=job.board_id FOR UPDATE;
  current_fields := github_push_context(job_id,lease)::jsonb->'desired';
  IF current_fields IS NULL THEN RETURN ''; END IF;
  SELECT * INTO link FROM task_external_links WHERE integration_id=job.integration_id AND task_id=job.item;
  IF NOT FOUND OR link.issue_id IS DISTINCT FROM (payload->>'id')::bigint
    OR link.updated_at>(payload->>'updated_at')::timestamptz THEN RETURN ''; END IF;

  IF sent_fields ? 'labels' AND current_fields ? 'labels' THEN
    sent_names := ARRAY(SELECT label_name_key(name) FROM jsonb_array_elements_text(sent_fields->'labels') AS expected(name));
    FOR label_payload IN SELECT value FROM jsonb_array_elements(payload->'labels') LIMIT 100 LOOP
      local_label := github_label(job.board_id,job.integration_id,label_payload);
      IF local_label IS NOT NULL THEN remote_labels := array_append(remote_labels,local_label); END IF;
    END LOOP;

    -- Apply the public result only where local membership has not changed during the request.
    DELETE FROM task_labels tl USING labels l WHERE tl.task_id=job.item
      AND tl.board_id=l.board_id AND tl.label_id=l.id AND label_name_key(l.name)=ANY(sent_names)
      AND NOT(tl.label_id=ANY(remote_labels));
    changed := FOUND;
    INSERT INTO task_labels(board_id,task_id,label_id)
      SELECT job.board_id,job.item,l.id FROM labels l WHERE l.board_id=job.board_id
        AND l.id=ANY(remote_labels) AND NOT(label_name_key(l.name)=ANY(sent_names))
      ON CONFLICT DO NOTHING;
    changed := changed OR FOUND OR (link.remote->'labels' IS DISTINCT FROM payload->'labels');
  END IF;

  result_board := github_apply_issue(job_id,lease,payload,
    CASE WHEN reconcile AND current_fields=sent_fields THEN 'conflict' ELSE 'push_ack' END);
  IF result_board='' AND changed THEN
    SELECT i.owner_id INTO owner FROM board_integrations i WHERE i.id=job.integration_id;
    PERFORM record_board_change(owner,job.board_id,gen_random_uuid()::text,'github.issue','','#'||link.issue_number);
    RETURN job.board_id;
  END IF;
  RETURN result_board;
END $$;
