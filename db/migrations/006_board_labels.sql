CREATE TABLE labels (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL REFERENCES boards ON DELETE CASCADE,
  name text NOT NULL CHECK (name=btrim(name) AND length(name) BETWEEN 1 AND 50),
  color text NOT NULL CHECK (color ~ '^#[a-f0-9]{6}$'),
  description text NOT NULL DEFAULT '' CHECK (length(description)<=255),
  UNIQUE (board_id,id)
);
CREATE UNIQUE INDEX labels_board_name ON labels(board_id,lower(normalize(name)));

CREATE TABLE task_labels (
  board_id text NOT NULL,
  task_id text NOT NULL,
  label_id text NOT NULL,
  PRIMARY KEY (board_id,task_id,label_id),
  FOREIGN KEY (board_id,task_id) REFERENCES tasks(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id,label_id) REFERENCES labels(board_id,id) ON DELETE CASCADE
);
CREATE INDEX task_labels_by_label ON task_labels(board_id,label_id,task_id);

CREATE FUNCTION prepare_board_change(actor_id text, target text, expected integer, command_key text,
                                     signature text, owner_only boolean)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  revision integer;
  access_role text;
  previous changes%rowtype;
BEGIN
  SELECT version INTO revision FROM boards WHERE id=target FOR UPDATE;
  SELECT role INTO access_role FROM members WHERE board_id=target AND account_id=actor_id;
  IF access_role IS NULL THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
  IF access_role='viewer' OR (owner_only AND access_role<>'owner')
    THEN RAISE EXCEPTION USING ERRCODE='KB403'; END IF;
  SELECT * INTO previous FROM changes WHERE board_id=target AND account_id=actor_id AND command_id=command_key;
  IF FOUND THEN
    IF previous.fingerprint<>signature THEN RAISE EXCEPTION USING ERRCODE='KB409'; END IF;
    RETURN previous.version;
  END IF;
  IF revision IS DISTINCT FROM expected THEN RAISE EXCEPTION USING ERRCODE='KB409'; END IF;
  RETURN NULL;
END $$;

CREATE FUNCTION record_board_change(actor_id text, target text, command_key text,
                                    kind text, signature text, subject text)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE revision integer;
BEGIN
  UPDATE boards SET version=version+1 WHERE id=target RETURNING version INTO revision;
  INSERT INTO changes(board_id,version,account_id,command_id,fingerprint,action,subject)
  VALUES (target,revision,actor_id,command_key,signature,kind,subject);
  RETURN revision;
END $$;

CREATE FUNCTION board_label_command(actor_id text, target text, expected integer, command_key text,
                                    kind text, args jsonb)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  signature text := md5(jsonb_build_array(kind,args)::text);
  previous integer := prepare_board_change(actor_id,target,expected,command_key,signature,false);
  label_name text := btrim(args->>'title');
  label_color text := lower(args->>'color');
  label_description text := coalesce(args->>'description','');
  target_label text := args->>'label';
  item text := args->>'item';
BEGIN
  IF previous IS NOT NULL THEN RETURN previous; END IF;
  CASE kind
    WHEN 'label.create' THEN
      IF (SELECT count(*) FROM labels WHERE board_id=target)>=500 THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
      INSERT INTO labels(board_id,name,color,description) VALUES (target,label_name,label_color,label_description);
    WHEN 'label.edit' THEN
      UPDATE labels SET name=label_name,color=label_color,description=label_description
        WHERE board_id=target AND id=target_label;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    WHEN 'label.delete' THEN
      DELETE FROM labels WHERE board_id=target AND id=target_label RETURNING name INTO label_name;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
    WHEN 'task.label_add','task.label_remove' THEN
      SELECT name INTO label_name FROM labels l WHERE l.board_id=target AND l.id=target_label;
      IF NOT FOUND OR NOT EXISTS (SELECT FROM tasks WHERE board_id=target AND id=item)
        THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
      IF kind='task.label_add' THEN
        IF (SELECT count(*) FROM task_labels tl WHERE tl.board_id=target AND tl.task_id=item)>=100
          AND NOT EXISTS (SELECT FROM task_labels tl WHERE tl.board_id=target AND tl.task_id=item AND tl.label_id=target_label)
          THEN RAISE EXCEPTION USING ERRCODE='KB422'; END IF;
        INSERT INTO task_labels VALUES (target,item,target_label) ON CONFLICT DO NOTHING;
      ELSE
        DELETE FROM task_labels tl WHERE tl.board_id=target AND tl.task_id=item AND tl.label_id=target_label;
      END IF;
    ELSE RAISE EXCEPTION USING ERRCODE='KB422';
  END CASE;
  RETURN record_board_change(actor_id,target,command_key,kind,signature,label_name);
END $$;
