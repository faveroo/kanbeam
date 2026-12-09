ALTER TABLE board_integrations
  ADD COLUMN triage_only_matching boolean NOT NULL DEFAULT false,
  ADD COLUMN triage_version integer NOT NULL DEFAULT 0,
  ADD COLUMN triage_preview jsonb;

CREATE TABLE github_triage_rules (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  board_id text NOT NULL,
  integration_id text NOT NULL,
  label text NOT NULL CHECK (length(btrim(label)) BETWEEN 1 AND 50),
  lane_id text NOT NULL,
  FOREIGN KEY (board_id,integration_id) REFERENCES board_integrations(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id,lane_id) REFERENCES lanes(board_id,id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX github_triage_label ON github_triage_rules(integration_id,label_name_key(label));

CREATE FUNCTION github_entry(integration board_integrations, payload jsonb)
RETURNS TABLE(admitted boolean, destination text, matched boolean) LANGUAGE sql STABLE AS $$
  WITH marked AS (
    SELECT r.lane_id FROM github_triage_rules r JOIN lanes l ON l.id=r.lane_id
      WHERE r.integration_id=integration.id AND NOT l.completes_tasks
        AND NOT EXISTS (SELECT FROM board_integration_done_lanes d
          WHERE d.integration_id=integration.id AND d.lane_id=r.lane_id)
        AND EXISTS (SELECT FROM jsonb_array_elements(payload->'labels') labels(entry)
          WHERE label_name_key(labels.entry->>'name')=label_name_key(r.label))
      ORDER BY r.id LIMIT 1
  )
  SELECT NOT integration.triage_only_matching OR EXISTS (SELECT FROM marked),
    coalesce((SELECT lane_id FROM marked),integration.new_lane),EXISTS (SELECT FROM marked)
$$;

CREATE FUNCTION board_github_triage_command(actor_id text, target text, expected integer, command_key text,
                                            kind text, args jsonb)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  signature text := md5(jsonb_build_array(kind,args)::text);
  previous integer := prepare_board_change(actor_id,target,expected,command_key,signature,true);
  integration board_integrations%rowtype;
  rule_label text := btrim(args->>'label');
  destination text := args->>'lane';
BEGIN
  IF previous IS NOT NULL THEN RETURN previous; END IF;
  SELECT * INTO integration FROM board_integrations i WHERE i.id=args->>'integration' AND i.board_id=target;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
  CASE kind
    WHEN 'github.triage_rule' THEN
      IF NOT EXISTS (SELECT FROM lanes l WHERE l.board_id=target AND l.id=destination AND NOT l.completes_tasks)
        OR EXISTS (SELECT FROM board_integration_done_lanes d WHERE d.integration_id=integration.id AND d.lane_id=destination)
        OR ((SELECT count(*) FROM github_triage_rules r WHERE r.integration_id=integration.id)>=20
          AND NOT EXISTS (SELECT FROM github_triage_rules r WHERE r.integration_id=integration.id
            AND label_name_key(r.label)=label_name_key(rule_label)))
        THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      INSERT INTO github_triage_rules(board_id,integration_id,label,lane_id)
        VALUES (target,integration.id,rule_label,destination)
        ON CONFLICT (integration_id,label_name_key(label)) DO UPDATE SET label=excluded.label,lane_id=excluded.lane_id;
    WHEN 'github.triage_remove' THEN
      DELETE FROM github_triage_rules r WHERE r.integration_id=integration.id AND r.id=(args->>'rule')::bigint;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    WHEN 'github.triage_settings' THEN
      UPDATE board_integrations SET triage_only_matching=(args->>'only_matching')::boolean WHERE id=integration.id;
    WHEN 'github.triage_preview' THEN
      IF integration.status<>'active' THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      PERFORM github_enqueue(target,integration.id,'scan','preview:'||integration.triage_version,
        jsonb_build_object('mode','preview','page',1,'triage_version',integration.triage_version));
    ELSE RAISE EXCEPTION USING ERRCODE='KB422';
  END CASE;
  IF kind<>'github.triage_preview' THEN
    UPDATE board_integrations SET triage_version=triage_version+1,triage_preview=NULL WHERE id=integration.id;
  END IF;
  RETURN record_board_change(actor_id,target,command_key,kind,signature,'GitHub');
END $$;

CREATE FUNCTION github_save_triage_preview(job_id bigint, lease text, issues jsonb)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE j integration_outbox%rowtype;
DECLARE link board_integrations%rowtype;
DECLARE results jsonb;
BEGIN
  SELECT * INTO j FROM integration_outbox WHERE id=job_id AND lease_token=lease AND state='leased' AND data->>'mode'='preview';
  IF NOT FOUND THEN RETURN ''; END IF;
  PERFORM FROM boards WHERE id=j.board_id FOR UPDATE;
  SELECT * INTO link FROM board_integrations WHERE id=j.integration_id AND status='active'
    AND triage_version=(j.data->>'triage_version')::integer;
  IF NOT FOUND OR coalesce((link.triage_preview->>'job')::bigint,0)>job_id THEN RETURN ''; END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('number',p.value->>'number','title',p.value->>'title',
    'lane',l.title,'state',CASE WHEN x.task_id IS NOT NULL THEN 'linked'
      WHEN EXISTS (SELECT FROM github_detached_issues d WHERE d.integration_id=link.id
        AND d.issue_id=(p.value->>'id')::bigint) THEN 'detached'
      WHEN route.admitted THEN 'admitted' ELSE 'excluded' END) ORDER BY p.ordinal),'[]')
    INTO results
    FROM jsonb_array_elements(issues) WITH ORDINALITY p(value,ordinal)
    CROSS JOIN LATERAL github_entry(link,p.value) route
    LEFT JOIN task_external_links x ON x.integration_id=link.id AND x.issue_id=(p.value->>'id')::bigint
    LEFT JOIN LATERAL (
      SELECT candidate.title FROM lanes candidate WHERE candidate.id=CASE
        WHEN link.sync_state AND p.value->>'state'='closed' THEN (
          SELECT d.lane_id FROM board_integration_done_lanes d JOIN lanes done ON done.id=d.lane_id
          WHERE d.integration_id=link.id ORDER BY done.position LIMIT 1)
        ELSE route.destination END
    ) l ON true;
  UPDATE board_integrations SET triage_preview=jsonb_build_object('job',job_id::text,'items',results,'created_at',now())
    WHERE id=link.id;
  RETURN '';
END $$;

CREATE OR REPLACE FUNCTION github_apply_issue(job_id bigint, lease text, payload jsonb, mode text)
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
  entry record;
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
    IF task_key IS NULL THEN
      SELECT * INTO entry FROM github_entry(integration,payload);
      IF NOT entry.admitted OR NOT (mode='import'
        OR (mode='issue' AND (coalesce((job.data->>'opened')::boolean,false) OR entry.matched))
        OR (mode='reconcile' AND (coalesce((payload->>'created_at')::timestamptz>=integration.active_since,false)
          OR entry.matched))) THEN RETURN ''; END IF;
      SELECT l.id INTO destination FROM lanes l JOIN board_integration_done_lanes d ON d.lane_id=l.id
        WHERE d.integration_id=integration.id ORDER BY l.position LIMIT 1;
      IF NOT (completed AND integration.sync_state) THEN destination := entry.destination; END IF;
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

CREATE OR REPLACE FUNCTION github_board_settings(actor_id text, target text)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object(
    'version',(SELECT version FROM boards WHERE id=target),
    'repositories',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'key',g.installation_id::text||':'||g.repository_id::text,'name',r.display_name)
      ORDER BY r.display_name) FROM github_repository_grants g
      JOIN github_repositories r USING (installation_id,repository_id) WHERE g.account_id=actor_id),'[]'),
    'integrations',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'id',i.id,'name',r.display_name,'status',i.status,'new_lane',i.new_lane,'reopen_lane',i.reopen_lane,
      'done',ARRAY(SELECT d.lane_id FROM board_integration_done_lanes d WHERE d.integration_id=i.id),
      'title',i.sync_title,'description',i.sync_description,'labels',i.sync_labels,
      'assignees',i.sync_assignees,'state',i.sync_state,
      'triage_only_matching',i.triage_only_matching,'triage_preview',i.triage_preview,
      'triage_pending',EXISTS (SELECT FROM integration_outbox p WHERE p.integration_id=i.id
        AND p.kind='scan' AND p.data->>'mode'='preview' AND p.state IN ('pending','leased')
        AND (p.data->>'triage_version')::integer=i.triage_version
        AND coalesce((i.triage_preview->>'job')::bigint,0)<p.id),
      'triage_preview_failed',EXISTS (SELECT FROM integration_outbox p WHERE p.integration_id=i.id
        AND p.kind='scan' AND p.data->>'mode'='preview' AND p.state='failed'
        AND (p.data->>'triage_version')::integer=i.triage_version
        AND coalesce((i.triage_preview->>'job')::bigint,0)<p.id),
      'linked_count',(SELECT count(*) FROM task_external_links x WHERE x.integration_id=i.id),
      'triage_rules',coalesce((SELECT jsonb_agg(jsonb_build_object('id',r.id::text,'label',r.label,'lane',r.lane_id)
        ORDER BY r.id) FROM github_triage_rules r WHERE r.integration_id=i.id),'[]')) ORDER BY r.display_name)
      FROM board_integrations i JOIN github_repositories r USING (installation_id,repository_id)
      WHERE i.board_id=target),'[]'),
    'failures',coalesce((SELECT jsonb_agg(to_jsonb(f) ORDER BY f.id DESC)
      FROM (SELECT j.id::text AS id,j.kind,j.error,r.display_name AS repository
        FROM integration_outbox j JOIN board_integrations i ON i.id=j.integration_id
        JOIN github_repositories r USING (installation_id,repository_id)
        WHERE j.board_id=target AND j.state='failed' ORDER BY j.id DESC LIMIT 30) f),'[]'))::text
  FROM members WHERE board_id=target AND account_id=actor_id AND role='owner'
$$;

CREATE OR REPLACE FUNCTION board_github_command(actor_id text, target text, expected integer, command_key text,
                                     kind text, args jsonb)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  signature text := md5(jsonb_build_array(kind,args)::text);
  previous integer := prepare_board_change(actor_id,target,expected,command_key,signature,true);
  integration board_integrations%rowtype;
  selected_installation bigint;
  selected_repository bigint;
  done_lanes text[];
  task_key text := args->>'item';
  outbox_id bigint;
BEGIN
  IF previous IS NOT NULL THEN RETURN previous; END IF;
  IF kind NOT IN ('github.connect','github.retry') THEN
    SELECT * INTO integration FROM board_integrations i WHERE i.board_id=target AND i.id=args->>'integration';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
  END IF;
  CASE kind
    WHEN 'github.connect','github.configure' THEN
      done_lanes := string_to_array(args->>'done',',');
      IF coalesce(cardinality(done_lanes),0)=0 OR NOT EXISTS (
        SELECT FROM lanes l WHERE l.board_id=target AND l.id=args->>'new'
      ) OR NOT EXISTS (
        SELECT FROM lanes l WHERE l.board_id=target AND l.id=args->>'reopen'
      ) OR args->>'new'=ANY(done_lanes) OR args->>'reopen'=ANY(done_lanes) OR EXISTS (
        SELECT FROM unnest(done_lanes) d(id) WHERE NOT EXISTS (
          SELECT FROM lanes l WHERE l.board_id=target AND l.id=d.id
        )
      ) THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      IF kind='github.connect' THEN
        SELECT g.installation_id,g.repository_id INTO selected_installation,selected_repository
        FROM github_repository_grants g WHERE g.account_id=actor_id
          AND (g.installation_id::text||':'||g.repository_id::text)=args->>'repository';
        IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
        INSERT INTO board_integrations(board_id,installation_id,repository_id,owner_id,new_lane,reopen_lane)
          VALUES (target,selected_installation,selected_repository,actor_id,args->>'new',args->>'reopen')
          RETURNING * INTO integration;
      END IF;
      UPDATE board_integrations SET triage_preview=NULL,triage_version=triage_version+1,new_lane=args->>'new',reopen_lane=args->>'reopen',
        sync_title=coalesce((args->>'title')::boolean,false),
        sync_description=coalesce((args->>'description')::boolean,false),
        sync_labels=coalesce((args->>'labels')::boolean,false),
        sync_assignees=coalesce((args->>'assignees')::boolean,false),
        sync_state=coalesce((args->>'state')::boolean,false)
        WHERE id=integration.id;
      DELETE FROM board_integration_done_lanes d WHERE d.integration_id=integration.id;
      INSERT INTO board_integration_done_lanes SELECT DISTINCT target,integration.id,unnest(done_lanes);
      IF kind='github.connect' THEN PERFORM github_enqueue(target,integration.id,'verify',''); END IF;
    WHEN 'github.pause' THEN
      UPDATE board_integrations SET status='paused' WHERE id=integration.id;
    WHEN 'github.resume' THEN
      UPDATE board_integrations SET status='checking' WHERE id=integration.id;
      PERFORM github_enqueue(target,integration.id,'verify','');
    WHEN 'github.remove' THEN
      DELETE FROM board_integrations WHERE id=integration.id;
    WHEN 'github.import' THEN
      IF integration.status<>'active' THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      PERFORM github_enqueue(target,integration.id,'scan','import:1','{"mode":"import","page":1}');
    WHEN 'github.create_issue' THEN
      IF integration.status<>'active' OR NOT EXISTS (SELECT FROM tasks WHERE board_id=target AND id=task_key) OR EXISTS (
        SELECT FROM task_external_links WHERE board_id=target AND task_id=task_key
      ) OR EXISTS (SELECT FROM integration_outbox j WHERE j.board_id=target AND j.item=task_key AND j.kind='create')
        THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      PERFORM github_enqueue(target,integration.id,'create',task_key);
    WHEN 'github.retry' THEN
      UPDATE integration_outbox j SET state='pending',attempts=0,available_at=now(),error=NULL
        WHERE j.board_id=target AND j.id=(args->>'job')::bigint AND j.state='failed'
          AND NOT EXISTS (SELECT FROM integration_outbox other WHERE other.integration_id=j.integration_id
            AND other.kind=j.kind AND other.item=j.item AND other.state='pending')
        RETURNING j.id INTO outbox_id;
      IF outbox_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    ELSE RAISE EXCEPTION USING ERRCODE='KB422';
  END CASE;
  RETURN record_board_change(actor_id,target,command_key,kind,signature,'GitHub');
END $$;
