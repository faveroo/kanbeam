-- Commands already hold the board row lock; take it here as well for direct inserts.
CREATE FUNCTION limit_board_tasks() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  PERFORM 1 FROM boards WHERE id=NEW.board_id FOR UPDATE;
  IF (SELECT count(*) FROM tasks WHERE board_id=NEW.board_id) >= 2000 THEN
    RAISE EXCEPTION USING ERRCODE='KB422';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER board_capacity BEFORE INSERT ON tasks
  FOR EACH ROW EXECUTE FUNCTION limit_board_tasks();
