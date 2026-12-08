-- Keep archived cards in the same table so their identities and relationships survive.
DROP TRIGGER board_capacity ON tasks;
DROP FUNCTION limit_board_tasks();

ALTER TABLE boards ADD COLUMN archive_days integer DEFAULT 30
  CHECK (archive_days IN (7,15,30,60,90));
ALTER TABLE lanes ADD COLUMN completes_tasks boolean NOT NULL DEFAULT false;
UPDATE lanes SET completes_tasks=true WHERE position=2 AND title='Concluído';

ALTER TABLE tasks
  ADD COLUMN completed_at timestamptz,
  ADD COLUMN archived_at timestamptz,
  ADD COLUMN restored_at timestamptz,
  ADD COLUMN archive_clock timestamptz GENERATED ALWAYS AS (greatest(completed_at,restored_at)) STORED,
  ADD COLUMN active_position integer GENERATED ALWAYS AS
    (CASE WHEN archived_at IS NULL THEN position END) STORED,
  DROP CONSTRAINT tasks_lane_id_position_key,
  ADD UNIQUE (lane_id,active_position) DEFERRABLE INITIALLY DEFERRED,
  ADD UNIQUE (board_id,id);
CREATE INDEX tasks_active_lane ON tasks(board_id,lane_id,position,id) WHERE archived_at IS NULL;
CREATE INDEX tasks_archive_history ON tasks(board_id,archived_at DESC,id DESC) WHERE archived_at IS NOT NULL;
CREATE INDEX tasks_archive_due ON tasks(board_id,archive_clock,id)
  WHERE archived_at IS NULL AND completed_at IS NOT NULL;

-- Old tasks have no completion timestamp. Start their retention period at migration.
UPDATE tasks t SET completed_at=now() FROM lanes l WHERE t.lane_id=l.id AND l.completes_tasks;

-- All commands and background jobs take the board row lock before touching tasks.
CREATE FUNCTION next_task_position(target text, dest text) RETURNS integer
LANGUAGE sql STABLE AS $$
  SELECT coalesce((SELECT position+1 FROM tasks WHERE board_id=target AND lane_id=dest
    AND archived_at IS NULL ORDER BY position DESC LIMIT 1),0)
$$;

CREATE FUNCTION archive_tasks(target text, items text[]) RETURNS integer
LANGUAGE sql AS $$
  WITH removed AS (
    UPDATE tasks SET archived_at=now()
    WHERE board_id=target AND id=ANY(items) AND archived_at IS NULL RETURNING id,lane_id,position
  ), affected AS (
    SELECT lane_id,min(position) AS first_position FROM removed GROUP BY lane_id
  ), shifts AS (
    SELECT t.id, t.archived_at IS NULL AND NOT(t.id=ANY(items)) AS active,
      count(*) FILTER (WHERE t.id=ANY(items)) OVER (PARTITION BY t.lane_id ORDER BY t.position) AS offset_by
    FROM affected a JOIN tasks t ON t.board_id=target AND t.lane_id=a.lane_id AND t.position>=a.first_position
    WHERE t.archived_at IS NULL
  ), compact AS (
    UPDATE tasks t SET position=t.position-s.offset_by FROM shifts s WHERE t.id=s.id AND s.active
  )
  SELECT count(*)::integer FROM removed
$$;

CREATE FUNCTION archive_due_tasks(batch_size integer) RETURNS TABLE(board_id text, archived integer)
LANGUAGE plpgsql AS $$
DECLARE
  target text;
  retention integer;
  owner_id text;
  revision integer;
  items text[];
BEGIN
  SELECT b.id,b.archive_days INTO target,retention FROM boards b
  WHERE b.archive_days IS NOT NULL AND EXISTS (
    SELECT FROM tasks t WHERE t.board_id=b.id AND t.archived_at IS NULL
    AND t.completed_at IS NOT NULL AND t.archive_clock<=now()-make_interval(days=>b.archive_days)
  ) ORDER BY b.id LIMIT 1 FOR UPDATE OF b SKIP LOCKED;
  IF NOT FOUND THEN RETURN; END IF;

  SELECT array_agg(id) INTO items FROM (
    SELECT id FROM tasks t WHERE t.board_id=target AND t.archived_at IS NULL
    AND t.completed_at IS NOT NULL AND t.archive_clock<=now()-make_interval(days=>retention)
    ORDER BY t.archive_clock,t.id LIMIT least(greatest(batch_size,1),250)
  ) due;
  archived := archive_tasks(target,items);
  IF archived=0 THEN RETURN; END IF;

  UPDATE boards SET version=version+1 WHERE id=target RETURNING version INTO revision;
  SELECT account_id INTO owner_id FROM members m WHERE m.board_id=target AND role='owner';
  IF owner_id IS NOT NULL THEN
    INSERT INTO changes(board_id,version,account_id,command_id,fingerprint,action,subject)
    VALUES (target,revision,owner_id,gen_random_uuid()::text,'','task.auto_archive',archived::text);
  END IF;
  board_id := target;
  RETURN NEXT;
END $$;

CREATE OR REPLACE FUNCTION create_board(actor_id text, command_key text, board_title text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE target text;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended(actor_id || command_key, 0));
  SELECT board_id INTO target FROM board_receipts WHERE account_id=actor_id AND command_id=command_key
    AND kind='board.create' AND fingerprint=md5(board_title);
  IF FOUND THEN RETURN target; END IF;
  INSERT INTO boards(title) VALUES (board_title) RETURNING id INTO target;
  INSERT INTO members VALUES (target,actor_id,'owner');
  INSERT INTO lanes(board_id,title,position,completes_tasks) VALUES
    (target,'A fazer',0,false),(target,'Em andamento',1,false),(target,'Concluído',2,true);
  INSERT INTO board_receipts(account_id,command_id,board_id,kind,fingerprint)
    VALUES (actor_id,command_key,target,'board.create',md5(board_title));
  RETURN target;
END $$;

CREATE OR REPLACE FUNCTION board_command(actor_id text, target text, expected integer, command_key text,
                             kind text, args jsonb)
RETURNS integer LANGUAGE plpgsql AS $$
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
      IF NOT EXISTS (SELECT FROM lanes WHERE id=dest AND board_id=target) THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      INSERT INTO tasks(board_id,lane_id,title,description,priority,assignee,position,completed_at)
        SELECT target,dest,label,coalesce(args->>'description',''),args->>'priority',nullif(args->>'assignee',''),
          next_task_position(target,dest),CASE WHEN completes_tasks THEN now() END FROM lanes WHERE id=dest;
    WHEN 'task.edit','task.delete','task.move','task.archive','task.restore' THEN
      SELECT lane_id,position,archived_at INTO source_lane,original,archived FROM tasks WHERE id=item AND board_id=target;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      IF kind='task.edit' THEN
        UPDATE tasks SET title=label,description=coalesce(args->>'description',''),priority=args->>'priority',
          assignee=nullif(args->>'assignee','') WHERE id=item;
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
        idx := (args->>'position')::integer;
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
