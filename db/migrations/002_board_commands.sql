-- A receipt survives board deletion and covers retries of board creation.
CREATE TABLE board_receipts (
  account_id text NOT NULL REFERENCES accounts ON DELETE CASCADE,
  command_id text NOT NULL CHECK (length(command_id) BETWEEN 16 AND 80),
  board_id text NOT NULL,
  kind text NOT NULL,
  fingerprint text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(account_id, command_id)
);

CREATE FUNCTION create_board(actor_id text, command_key text, board_title text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE target text;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended(actor_id || command_key, 0));
  SELECT board_id INTO target FROM board_receipts WHERE account_id=actor_id AND command_id=command_key
    AND kind='board.create' AND fingerprint=md5(board_title);
  IF FOUND THEN RETURN target; END IF;
  INSERT INTO boards(title) VALUES (board_title) RETURNING id INTO target;
  INSERT INTO members VALUES (target,actor_id,'owner');
  INSERT INTO lanes(board_id,title,position) VALUES
    (target,'A fazer',0),(target,'Em andamento',1),(target,'Concluído',2);
  INSERT INTO board_receipts(account_id,command_id,board_id,kind,fingerprint)
    VALUES (actor_id,command_key,target,'board.create',md5(board_title));
  RETURN target;
END $$;

CREATE FUNCTION board_command(actor_id text, target text, expected integer, command_key text,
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
BEGIN
  IF kind='board.delete' AND EXISTS (SELECT FROM board_receipts WHERE account_id=actor_id
      AND command_id=command_key AND board_id=target AND board_receipts.kind='board.delete' AND fingerprint=sig)
    THEN RETURN 0; END IF;
  SELECT version INTO rev FROM boards WHERE id=target FOR UPDATE;
  SELECT role INTO access_role FROM members WHERE account_id=actor_id AND board_id=target;
  IF access_role IS NULL THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
  IF access_role='viewer' OR (kind IN ('member.set','member.remove','board.delete')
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
      SELECT count(*) INTO total FROM tasks WHERE lane_id=dest;
      IF total>=2000 THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      INSERT INTO tasks(board_id,lane_id,title,description,priority,assignee,position)
        VALUES (target,dest,label,coalesce(args->>'description',''),args->>'priority',nullif(args->>'assignee',''),total);
    WHEN 'task.edit','task.delete','task.move' THEN
      SELECT lane_id,position INTO source_lane,original FROM tasks WHERE id=item AND board_id=target;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      IF kind='task.edit' THEN
        UPDATE tasks SET title=label,description=coalesce(args->>'description',''),priority=args->>'priority',
          assignee=nullif(args->>'assignee','') WHERE id=item;
      ELSIF kind='task.delete' THEN
        SELECT title INTO label FROM tasks WHERE id=item;
        DELETE FROM tasks WHERE id=item;
        UPDATE tasks SET position=position-1 WHERE lane_id=source_lane AND position>original;
      ELSE
        IF NOT EXISTS (SELECT FROM lanes WHERE id=dest AND board_id=target) THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
        SELECT count(*) INTO total FROM tasks WHERE lane_id=dest AND id<>item;
        idx := (args->>'position')::integer;
        IF idx IS NULL OR idx<0 OR idx>total OR total>=2000 THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        UPDATE tasks SET position=position-1 WHERE lane_id=source_lane AND position>original;
        UPDATE tasks SET position=position+1 WHERE lane_id=dest AND id<>item AND position>=idx;
        UPDATE tasks SET lane_id=dest,position=idx WHERE id=item RETURNING title INTO label;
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
