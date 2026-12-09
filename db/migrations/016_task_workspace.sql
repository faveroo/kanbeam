ALTER TABLE tasks
  ADD COLUMN due_date date CHECK (due_date BETWEEN DATE '0001-01-01' AND DATE '9999-12-31'),
  ADD COLUMN blocked_reason text CHECK (length(blocked_reason) BETWEEN 1 AND 300),
  ADD COLUMN lane_entered_at timestamptz;
ALTER TABLE lanes
  ADD COLUMN work_limit integer CHECK (work_limit BETWEEN 1 AND 100000),
  ADD COLUMN stagnant_days integer CHECK (stagnant_days BETWEEN 1 AND 365);
UPDATE tasks SET lane_entered_at=now() WHERE archived_at IS NULL AND completed_at IS NULL;

CREATE INDEX tasks_my_open ON tasks(assignee,due_date,board_id,id)
  WHERE assignee IS NOT NULL AND archived_at IS NULL AND completed_at IS NULL;

CREATE TABLE task_checklist_items (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL,
  task_id text NOT NULL,
  title text NOT NULL CHECK (length(btrim(title)) BETWEEN 1 AND 200),
  done boolean NOT NULL DEFAULT false,
  position integer NOT NULL CHECK (position>=0),
  FOREIGN KEY (board_id,task_id) REFERENCES tasks(board_id,id) ON DELETE CASCADE,
  UNIQUE (task_id,position)
);

CREATE TABLE checklist_templates (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL REFERENCES boards ON DELETE CASCADE,
  title text NOT NULL CHECK (length(btrim(title)) BETWEEN 1 AND 100),
  items text[] NOT NULL CHECK (cardinality(items) BETWEEN 1 AND 100)
);
CREATE UNIQUE INDEX checklist_template_name ON checklist_templates(board_id,label_name_key(title));

CREATE TABLE task_comments (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL,
  task_id text NOT NULL,
  author_id text NOT NULL REFERENCES accounts,
  body text NOT NULL CHECK (length(btrim(body)) BETWEEN 1 AND 4000),
  mentions text[] NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (board_id,task_id) REFERENCES tasks(board_id,id) ON DELETE CASCADE
);
CREATE INDEX task_comment_page ON task_comments(board_id,task_id,created_at DESC,id DESC);

CREATE TABLE task_notifications (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL,
  task_id text NOT NULL,
  recipient_id text NOT NULL,
  actor_id text REFERENCES accounts,
  kind text NOT NULL CHECK (kind IN ('assignment','mention')),
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at timestamptz,
  FOREIGN KEY (board_id,task_id) REFERENCES tasks(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id,recipient_id) REFERENCES members(board_id,account_id) ON DELETE CASCADE
);
CREATE INDEX task_notification_page ON task_notifications(recipient_id,created_at DESC,id DESC);

CREATE FUNCTION track_task_lane() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    NEW.lane_entered_at := now();
  ELSIF NEW.lane_id IS DISTINCT FROM OLD.lane_id OR
    (OLD.archived_at IS NOT NULL AND NEW.archived_at IS NULL) THEN
    NEW.lane_entered_at := now();
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER task_lane_clock BEFORE INSERT OR UPDATE OF lane_id,archived_at ON tasks
  FOR EACH ROW EXECUTE FUNCTION track_task_lane();

CREATE FUNCTION notify_task_assignment() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE actor text := nullif(current_setting('kanbeam.board_actor',true),'');
BEGIN
  IF NEW.assignee IS NULL OR NEW.assignee=actor THEN RETURN NEW; END IF;
  IF TG_OP='UPDATE' THEN
    IF OLD.assignee IS NOT DISTINCT FROM NEW.assignee THEN RETURN NEW; END IF;
  END IF;
  INSERT INTO task_notifications(board_id,task_id,recipient_id,actor_id,kind)
    VALUES (NEW.board_id,NEW.id,NEW.assignee,actor,'assignment');
  RETURN NEW;
END $$;
CREATE TRIGGER task_assignment_notification AFTER INSERT OR UPDATE OF assignee ON tasks
  FOR EACH ROW EXECUTE FUNCTION notify_task_assignment();

CREATE FUNCTION board_task_workspace_command(actor_id text, target text, expected integer, command_key text,
                                             kind text, args jsonb)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  signature text := md5(jsonb_build_array(kind,args)::text);
  previous integer := prepare_board_change(actor_id,target,expected,command_key,signature,false);
  item text := args->>'item';
  entry text := args->>'entry';
  subject text;
  entries text[];
  notified text[];
  last_position integer;
BEGIN
  IF previous IS NOT NULL THEN RETURN previous; END IF;
  IF kind='lane.flow' THEN
    UPDATE lanes SET work_limit=nullif(args->>'limit','')::integer,
      stagnant_days=nullif(args->>'days','')::integer
    WHERE board_id=target AND id=item RETURNING title INTO subject;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    RETURN record_board_change(actor_id,target,command_key,kind,signature,subject);
  END IF;
  IF kind='checklist.template_delete' THEN
    DELETE FROM checklist_templates WHERE board_id=target AND id=entry RETURNING title INTO subject;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    RETURN record_board_change(actor_id,target,command_key,kind,signature,subject);
  END IF;
  SELECT title INTO subject FROM tasks WHERE board_id=target AND id=item AND archived_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;

  CASE kind
    WHEN 'task.comment' THEN
      SELECT ARRAY(SELECT m.account_id FROM members m
        WHERE m.board_id=target AND m.account_id=ANY(string_to_array(args->>'mentions',',')))
        INTO notified;
      IF cardinality(notified)>25 THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      INSERT INTO task_comments(board_id,task_id,author_id,body,mentions)
        VALUES (target,item,actor_id,btrim(args->>'body'),notified);
      INSERT INTO task_notifications(board_id,task_id,recipient_id,actor_id,kind)
        SELECT target,item,recipient,actor_id,'mention' FROM unnest(notified) recipient WHERE recipient<>actor_id;
    WHEN 'checklist.add','checklist.apply' THEN
      IF kind='checklist.add' THEN
        SELECT ARRAY(SELECT btrim(line) FROM regexp_split_to_table(args->>'items',E'[\\r\\n]+')
          WITH ORDINALITY AS parts(line,ordinal) WHERE btrim(line)<>'' ORDER BY ordinal) INTO entries;
      ELSE
        SELECT items INTO entries FROM checklist_templates WHERE board_id=target AND id=entry;
        IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      END IF;
      IF cardinality(entries)=0 OR cardinality(entries) +
        (SELECT count(*) FROM task_checklist_items WHERE task_id=item)>100
        THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      SELECT coalesce(max(position),-1) INTO last_position FROM task_checklist_items WHERE task_id=item;
      INSERT INTO task_checklist_items(board_id,task_id,title,position)
        SELECT target,item,line,last_position+ordinal FROM unnest(entries) WITH ORDINALITY AS e(line,ordinal);
    WHEN 'checklist.toggle' THEN
      UPDATE task_checklist_items SET done=(args->>'done')::boolean WHERE task_id=item AND id=entry;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    WHEN 'checklist.edit' THEN
      UPDATE task_checklist_items SET title=btrim(args->>'title') WHERE task_id=item AND id=entry;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    WHEN 'checklist.remove' THEN
      DELETE FROM task_checklist_items WHERE task_id=item AND id=entry;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    WHEN 'checklist.template_save' THEN
      IF (SELECT count(*) FROM checklist_templates WHERE board_id=target)>=50
        THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      SELECT ARRAY(SELECT title FROM task_checklist_items WHERE task_id=item ORDER BY position) INTO entries;
      INSERT INTO checklist_templates(board_id,title,items) VALUES (target,btrim(args->>'title'),entries);
    ELSE RAISE EXCEPTION USING ERRCODE='KB422';
  END CASE;
  RETURN record_board_change(actor_id,target,command_key,kind,signature,subject);
END $$;

CREATE OR REPLACE FUNCTION board_command(actor_id text, target text, expected integer, command_key text,
                             kind text, args jsonb)
RETURNS integer LANGUAGE plpgsql SET kanbeam.board_actor='' AS $$
DECLARE
  rev integer;
  access_role text;
  previous changes%rowtype;
  sig text := md5(jsonb_build_array(kind,args)::text);
  item text := args->>'item';
  dest text := args->>'lane';
  label text := btrim(args->>'title');
  idx integer;
  original integer;
  source_lane text;
  participant text;
  total integer;
  archived timestamptz;
BEGIN
  IF kind='board.delete' AND EXISTS (SELECT FROM board_receipts WHERE account_id=actor_id
      AND command_id=command_key AND board_id=target AND board_receipts.kind='board.delete' AND fingerprint=sig)
    THEN RETURN 0; END IF;
  SELECT version INTO rev FROM boards WHERE id=target FOR UPDATE;
  SELECT role INTO access_role FROM members WHERE account_id=actor_id AND board_id=target;
  IF access_role IS NULL THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
  IF access_role='viewer' OR (kind IN ('member.set','member.remove','board.delete','board.archive_settings','lane.completion')
      AND access_role<>'owner') THEN RAISE EXCEPTION USING ERRCODE='KB403'; END IF;
  SELECT * INTO previous FROM changes WHERE board_id=target AND account_id=actor_id AND command_id=command_key;
  IF FOUND THEN
    IF previous.fingerprint<>sig THEN RAISE EXCEPTION USING ERRCODE='KB409'; END IF;
    RETURN previous.version;
  END IF;
  IF rev IS DISTINCT FROM expected THEN RAISE EXCEPTION USING ERRCODE='KB409'; END IF;
  CASE kind
    WHEN 'board.rename' THEN UPDATE boards SET title=label WHERE id=target;
    WHEN 'board.delete' THEN
      INSERT INTO board_receipts(account_id,command_id,board_id,kind,fingerprint)
        VALUES (actor_id,command_key,target,kind,sig);
      DELETE FROM boards WHERE id=target;
      RETURN 0;
    WHEN 'board.archive_settings' THEN
      UPDATE boards SET archive_days=nullif(args->>'days','')::integer WHERE id=target;
      label := coalesce(nullif(args->>'days',''),'Desativado');
    WHEN 'lane.completion' THEN
      UPDATE lanes SET completes_tasks=(args->>'completed')::boolean WHERE id=item AND board_id=target
      RETURNING title INTO label;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      UPDATE tasks SET completed_at=CASE WHEN (args->>'completed')::boolean THEN coalesce(completed_at,now()) END
        WHERE board_id=target AND lane_id=item AND archived_at IS NULL;
    WHEN 'lane.create' THEN
      SELECT count(*) INTO total FROM lanes WHERE board_id=target;
      IF total>=64 THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      INSERT INTO lanes(board_id,title,position) VALUES (target,label,total);
    WHEN 'lane.rename','lane.delete','lane.move' THEN
      SELECT position INTO original FROM lanes WHERE board_id=target AND id=item;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      IF kind='lane.rename' THEN UPDATE lanes SET title=label WHERE id=item;
      ELSIF kind='lane.delete' THEN
        IF EXISTS (SELECT FROM tasks WHERE lane_id=item) THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        DELETE FROM lanes WHERE id=item;
        UPDATE lanes SET position=position-1 WHERE board_id=target AND position>original;
      ELSE
        idx := (args->>'position')::integer;
        SELECT count(*) INTO total FROM lanes WHERE board_id=target;
        IF idx IS NULL OR idx<0 OR idx>=total THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        UPDATE lanes SET position=CASE WHEN id=item THEN idx WHEN idx<original THEN position+1 ELSE position-1 END
          WHERE board_id=target AND position BETWEEN least(original,idx) AND greatest(original,idx);
      END IF;
    WHEN 'task.create' THEN
      PERFORM set_config('kanbeam.board_actor',actor_id,true);
      IF NOT EXISTS (SELECT FROM lanes WHERE id=dest AND board_id=target) THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      INSERT INTO tasks(board_id,lane_id,title,description,priority,assignee,position,completed_at,due_date,blocked_reason)
        SELECT target,dest,label,coalesce(args->>'description',''),args->>'priority',nullif(args->>'assignee',''),
          next_task_position(target,dest),CASE WHEN completes_tasks THEN now() END,
          nullif(args->>'due_date','')::date,nullif(btrim(args->>'blocked_reason'),'') FROM lanes WHERE id=dest;
    WHEN 'task.edit','task.delete','task.move','task.archive','task.restore' THEN
      SELECT lane_id,position,archived_at INTO source_lane,original,archived FROM tasks WHERE id=item AND board_id=target;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      IF kind='task.edit' THEN
        PERFORM set_config('kanbeam.board_actor',actor_id,true);
        UPDATE tasks SET title=label,description=coalesce(args->>'description',''),priority=args->>'priority',
          assignee=nullif(args->>'assignee',''),
          due_date=CASE WHEN args ? 'due_date' THEN nullif(args->>'due_date','')::date ELSE due_date END,
          blocked_reason=CASE WHEN args ? 'blocked_reason' THEN nullif(btrim(args->>'blocked_reason'),'') ELSE blocked_reason END
          WHERE id=item;
      ELSIF kind='task.archive' THEN
        SELECT title INTO label FROM tasks WHERE id=item;
        PERFORM archive_tasks(target,ARRAY[item]);
      ELSIF kind='task.restore' THEN
        SELECT title INTO label FROM tasks WHERE id=item;
        IF archived IS NOT NULL THEN
          UPDATE tasks SET archived_at=NULL,restored_at=now(),position=next_task_position(target,source_lane)
            WHERE id=item;
        END IF;
      ELSIF kind='task.delete' THEN
        SELECT title INTO label FROM tasks WHERE id=item;
        DELETE FROM tasks WHERE id=item;
        IF archived IS NULL THEN
          UPDATE tasks SET position=position-1 WHERE board_id=target AND lane_id=source_lane
            AND archived_at IS NULL AND position>original;
        END IF;
      ELSE
        IF archived IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        IF NOT EXISTS (SELECT FROM lanes WHERE id=dest AND board_id=target) THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
        total := next_task_position(target,dest) - CASE WHEN source_lane=dest THEN 1 ELSE 0 END;
        idx := CASE args->>'placement'
          WHEN 'top' THEN 0
          WHEN 'bottom' THEN total
          ELSE (args->>'position')::integer
        END;
        IF idx IS NULL OR idx<0 OR idx>total THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        IF source_lane=dest THEN
          UPDATE tasks SET position=CASE WHEN idx<original THEN position+1 ELSE position-1 END
            WHERE board_id=target AND lane_id=dest AND archived_at IS NULL AND id<>item
              AND position BETWEEN least(original,idx) AND greatest(original,idx);
        ELSE
          UPDATE tasks SET position=position-1 WHERE board_id=target AND lane_id=source_lane
            AND archived_at IS NULL AND position>original;
          UPDATE tasks SET position=position+1 WHERE board_id=target AND lane_id=dest
            AND archived_at IS NULL AND position>=idx;
        END IF;
        UPDATE tasks SET lane_id=dest,position=idx,completed_at=CASE WHEN l.completes_tasks
          THEN coalesce(tasks.completed_at,now()) END FROM lanes l WHERE tasks.id=item AND l.id=dest RETURNING tasks.title INTO label;
      END IF;
    WHEN 'member.set','member.remove' THEN
      SELECT id,name INTO participant,label FROM accounts WHERE email=lower(btrim(args->>'email'));
      IF participant IS NULL OR participant=actor_id THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      IF kind='member.set' THEN
        IF args->>'role' IS NULL OR args->>'role' NOT IN ('editor','viewer') THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        INSERT INTO members VALUES (target,participant,args->>'role')
          ON CONFLICT(board_id,account_id) DO UPDATE SET role=excluded.role;
      ELSE
        DELETE FROM members WHERE board_id=target AND account_id=participant;
        IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      END IF;
    ELSE RAISE EXCEPTION USING ERRCODE='KB422';
  END CASE;
  UPDATE boards SET version=version+1 WHERE id=target RETURNING version INTO rev;
  INSERT INTO changes(board_id,version,account_id,command_id,fingerprint,action,subject)
    VALUES (target,rev,actor_id,command_key,sig,kind,coalesce(label,''));
  RETURN rev;
END $$;

CREATE OR REPLACE FUNCTION task_card(t tasks) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('id',t.id,'title',t.title,'description',t.description,'priority',t.priority,
    'assignee',coalesce(t.assignee,''),'position',t.position,'lane',t.lane_id,
    'completed',t.completed_at,'archived',t.archived_at,
    'due_date',to_char(t.due_date,'YYYY-MM-DD'),'blocked_reason',t.blocked_reason,
    'stagnant',t.archived_at IS NULL AND t.completed_at IS NULL AND coalesce(t.lane_entered_at<=
      now()-make_interval(days=>(SELECT stagnant_days FROM lanes WHERE id=t.lane_id)),false),
    'checklist_total',(SELECT count(*) FROM task_checklist_items c WHERE c.task_id=t.id),
    'checklist_done',(SELECT count(*) FROM task_checklist_items c WHERE c.task_id=t.id AND c.done),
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
CREATE FUNCTION task_matches_workspace(t tasks, filters jsonb) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT (coalesce(filters->>'priority','')='' OR t.priority=filters->>'priority')
    AND (CASE coalesce(filters->>'assignee','')
      WHEN '' THEN true WHEN 'unassigned' THEN t.assignee IS NULL
      ELSE t.assignee=filters->>'assignee' END)
    AND (coalesce(filters->>'q','')='' OR
      strpos(lower(t.title),lower(filters->>'q'))>0 OR
      strpos(lower(t.description),lower(filters->>'q'))>0 OR
      EXISTS (SELECT FROM task_external_links x
        JOIN board_integrations i ON i.id=x.integration_id
        JOIN github_repositories r USING (installation_id,repository_id)
        WHERE x.board_id=t.board_id AND x.task_id=t.id AND
          (filters->>'q'='#'||x.issue_number OR
           lower(filters->>'q')=lower(coalesce(i.public_name,r.display_name))||'#'||x.issue_number)))
$$;

CREATE FUNCTION active_lane_page(target text, lane text, after_position integer, required text[], filters jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
  WITH page AS MATERIALIZED (
    SELECT t FROM tasks t
      WHERE t.board_id=target AND t.lane_id=lane AND t.archived_at IS NULL
        AND t.position>after_position AND task_matches_labels(target,t.id,required)
        AND task_matches_workspace(t,filters)
      ORDER BY t.position LIMIT 21
  ), shown AS (
    SELECT t FROM page ORDER BY (t).position LIMIT 20
  )
  SELECT jsonb_build_object(
    'tasks',coalesce((SELECT jsonb_agg(task_card(t) ORDER BY (t).position) FROM shown),'[]'),
    'next',CASE WHEN (SELECT count(*) FROM page)>20 THEN (SELECT max((t).position) FROM shown) END)
$$;

CREATE OR REPLACE FUNCTION active_lane_page(target text, lane text, after_position integer, required text[])
RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT active_lane_page(target,lane,after_position,required,'{}')
$$;

CREATE FUNCTION board_snapshot(actor_id text, target text, required text[], filters jsonb)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('id',b.id,'title',b.title,'version',b.version,'role',m.role,
    'archive_days',b.archive_days,'archived',(SELECT count(*) FROM tasks t WHERE t.board_id=b.id AND t.archived_at IS NOT NULL),
    'lanes',coalesce((SELECT jsonb_agg(active_lane_page(b.id,l.id,-1,required,filters) ||
      jsonb_build_object('id',l.id,'title',l.title,'completes',l.completes_tasks,
        'work_limit',l.work_limit,'stagnant_days',l.stagnant_days,'total',counts.total,'matched',counts.matched)
      ORDER BY l.position) FROM lanes l
      CROSS JOIN LATERAL (
        SELECT count(*) AS total,count(*) FILTER (
          WHERE CASE WHEN (filters='{}' OR filters='{"q":"","priority":"","assignee":""}') AND cardinality(required)=0
            THEN true ELSE task_matches_labels(b.id,t.id,required) AND task_matches_workspace(t,filters) END
        ) AS matched FROM tasks t WHERE t.board_id=b.id AND t.lane_id=l.id AND t.archived_at IS NULL
      ) counts WHERE l.board_id=b.id),'[]'),
    'labels',coalesce((SELECT jsonb_agg(to_jsonb(l)-'board_id' ORDER BY lower(l.name),l.id)
      FROM labels l WHERE l.board_id=b.id),'[]'),
    'members',(SELECT jsonb_agg(jsonb_build_object('id',a.id,'name',a.name,'email',a.email,'role',p.role) ORDER BY a.name,a.id)
      FROM members p JOIN accounts a ON a.id=p.account_id WHERE p.board_id=b.id),
    'history',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.version DESC)
      FROM (SELECT c.version,c.action,c.subject,a.name,
        to_char(c.created_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI') AS date
        FROM changes c JOIN accounts a ON a.id=c.account_id WHERE c.board_id=b.id
        ORDER BY c.version DESC LIMIT 30) h),'[]'))::text
  FROM boards b JOIN members m ON m.board_id=b.id AND m.account_id=actor_id WHERE b.id=target
$$;

CREATE OR REPLACE FUNCTION board_snapshot(actor_id text, target text, required text[])
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT board_snapshot(actor_id,target,required,'{}')
$$;

CREATE FUNCTION board_task_details(actor_id text, target text, item text, comments_before text)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT (task_card(t)||jsonb_build_object('version',b.version,'role',m.role,
    'people', (SELECT jsonb_agg(jsonb_build_object('id',a.id,'name',a.name) ORDER BY a.name,a.id)
      FROM members p JOIN accounts a ON a.id=p.account_id WHERE p.board_id=target),
    'lanes', (SELECT jsonb_agg(jsonb_build_object('id',l.id,'title',l.title) ORDER BY l.position)
      FROM lanes l WHERE l.board_id=target),
    'checklist',coalesce((SELECT jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'done',c.done) ORDER BY c.position)
      FROM task_checklist_items c WHERE c.task_id=t.id),'[]'),
    'templates',coalesce((SELECT jsonb_agg(jsonb_build_object('id',ct.id,'title',ct.title) ORDER BY lower(ct.title),ct.id)
      FROM checklist_templates ct WHERE ct.board_id=target),'[]'),
    'comments',comments.items,'comments_next',comments.next))::text
  FROM tasks t JOIN boards b ON b.id=t.board_id
    JOIN members m ON m.board_id=t.board_id AND m.account_id=actor_id
    CROSS JOIN LATERAL (
      WITH page AS MATERIALIZED (
        SELECT c.* FROM task_comments c WHERE c.board_id=target AND c.task_id=item
          AND (comments_before='' OR (c.created_at,c.id)<(
            SELECT p.created_at,p.id FROM task_comments p
            WHERE p.board_id=target AND p.task_id=item AND p.id=comments_before))
        ORDER BY c.created_at DESC,c.id DESC LIMIT 26
      ), shown AS (
        SELECT * FROM page ORDER BY created_at DESC,id DESC LIMIT 25
      )
      SELECT coalesce((SELECT jsonb_agg(jsonb_build_object('id',c.id,'author',a.name,'body',c.body,'created_at',c.created_at,
        'mentions',ARRAY(SELECT ma.name FROM accounts ma WHERE ma.id=ANY(c.mentions) ORDER BY ma.name,ma.id))
        ORDER BY c.created_at DESC,c.id DESC) FROM shown c JOIN accounts a ON a.id=c.author_id),'[]') AS items,
        CASE WHEN (SELECT count(*) FROM page)>25 THEN
          (SELECT c.id FROM shown c ORDER BY c.created_at,c.id LIMIT 1) END AS next
    ) comments
  WHERE t.board_id=target AND t.id=item
$$;

CREATE FUNCTION my_task_page(actor_id text, after_id text)
RETURNS text LANGUAGE sql STABLE AS $$
  WITH open_tasks AS NOT MATERIALIZED (
    SELECT t.id,t.board_id,b.title AS board_title,t.title,l.title AS lane_title,
      to_char(t.due_date,'YYYY-MM-DD') AS due_date,t.priority,t.blocked_reason,
      coalesce(t.due_date,'infinity'::date) AS sort_date,
      CASE t.priority WHEN 'high' THEN 0 WHEN 'medium' THEN 1 ELSE 2 END AS sort_priority
    FROM tasks t JOIN members m ON m.board_id=t.board_id AND m.account_id=actor_id
      JOIN boards b ON b.id=t.board_id JOIN lanes l ON l.id=t.lane_id
    WHERE t.assignee=actor_id AND t.completed_at IS NULL AND t.archived_at IS NULL
  ), page AS MATERIALIZED (
    SELECT t.* FROM open_tasks t
      WHERE after_id='' OR (t.sort_date,t.sort_priority,t.id)>(
        SELECT a.sort_date,a.sort_priority,a.id FROM open_tasks a WHERE a.id=after_id)
      ORDER BY t.sort_date,t.sort_priority,t.id LIMIT 51
  ), shown AS (
    SELECT * FROM page ORDER BY sort_date,sort_priority,id LIMIT 50
  )
  SELECT jsonb_build_object('items',coalesce((SELECT jsonb_agg(to_jsonb(s)-'sort_date'-'sort_priority'
    ORDER BY sort_date,sort_priority,id) FROM shown s),'[]'),
    'next',CASE WHEN (SELECT count(*) FROM page)>50 THEN
      (SELECT id FROM shown ORDER BY sort_date DESC,sort_priority DESC,id DESC LIMIT 1) END)::text
$$;

CREATE FUNCTION my_notification_page(account text, after_id text, unread_only boolean)
RETURNS text LANGUAGE sql STABLE AS $$
  WITH page AS MATERIALIZED (
    SELECT n.id,n.board_id,n.task_id,n.kind,n.created_at,n.read_at,
      b.title AS board_title,t.title,coalesce(a.name,'GitHub') AS actor
    FROM task_notifications n
      JOIN members m ON m.board_id=n.board_id AND m.account_id=account
      JOIN boards b ON b.id=n.board_id JOIN tasks t ON t.id=n.task_id
      LEFT JOIN accounts a ON a.id=n.actor_id
    WHERE n.recipient_id=account AND (NOT unread_only OR n.read_at IS NULL)
      AND (after_id='' OR (n.created_at,n.id)<(
        SELECT p.created_at,p.id FROM task_notifications p WHERE p.recipient_id=account AND p.id=after_id))
    ORDER BY n.created_at DESC,n.id DESC LIMIT 51
  ), shown AS (
    SELECT * FROM page ORDER BY created_at DESC,id DESC LIMIT 50
  )
  SELECT jsonb_build_object('items',coalesce((SELECT jsonb_agg(to_jsonb(s) ORDER BY created_at DESC,id DESC) FROM shown s),'[]'),
    'next',CASE WHEN (SELECT count(*) FROM page)>50 THEN
      (SELECT id FROM shown ORDER BY created_at,id LIMIT 1) END)::text
$$;
