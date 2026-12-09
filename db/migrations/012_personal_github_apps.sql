ALTER TABLE github_installations
  ADD COLUMN account_id text UNIQUE REFERENCES accounts ON DELETE CASCADE,
  ADD COLUMN credential text,
  ADD CHECK ((account_id IS NULL)=(credential IS NULL));

CREATE FUNCTION github_check_personal_grant() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT FROM github_installations i WHERE i.id=NEW.installation_id
    AND i.account_id IS NOT NULL AND i.account_id<>NEW.account_id) THEN
    RAISE EXCEPTION USING ERRCODE='KB403';
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER github_personal_grant_owner BEFORE INSERT OR UPDATE ON github_repository_grants
  FOR EACH ROW EXECUTE FUNCTION github_check_personal_grant();

CREATE FUNCTION github_authorize_repository(actor text, installation bigint, previous text,
  saved text, repository bigint, name text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  IF saved<>'' AND previous='' THEN
    INSERT INTO github_installations(id,account_id,credential) VALUES (installation,actor,saved)
      ON CONFLICT DO NOTHING;
  ELSE
    PERFORM 1 FROM github_installations i WHERE i.id=installation AND i.account_id=actor
      AND i.credential=previous FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB409'; END IF;
    IF saved<>'' THEN
      UPDATE github_installations SET credential=saved WHERE id=installation;
    END IF;
  END IF;
  IF NOT EXISTS (SELECT FROM github_installations i WHERE i.id=installation AND i.account_id=actor
      AND i.credential=coalesce(nullif(saved,''),previous)) THEN
    RAISE EXCEPTION USING ERRCODE='KB409';
  END IF;
  INSERT INTO github_repositories VALUES (installation,repository,name)
    ON CONFLICT (installation_id,repository_id) DO UPDATE SET display_name=excluded.display_name;
  INSERT INTO github_repository_grants VALUES (installation,repository,actor) ON CONFLICT DO NOTHING;
  RETURN name;
END $$;

CREATE FUNCTION github_remove_personal_app(actor text, installation bigint) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM 1 FROM github_installations i WHERE i.id=installation AND i.account_id=actor FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='KB404'; END IF;
  -- Lock the referenced grants so a concurrent board connection cannot slip past the check.
  PERFORM 1 FROM github_repository_grants WHERE installation_id=installation FOR UPDATE;
  IF EXISTS (SELECT FROM board_integrations WHERE installation_id=installation) THEN
    RAISE EXCEPTION USING ERRCODE='KB409';
  END IF;
  DELETE FROM github_installations WHERE id=installation AND account_id=actor;
  RETURN '';
END $$;

CREATE FUNCTION github_receive_scoped(delivery text, event_name text, installation bigint, repository bigint,
  issue bigint, external_id bigint, event_data jsonb, actor text, verified_credential text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  PERFORM 1 FROM github_installations i WHERE i.id=installation
    AND coalesce(i.account_id,'')=actor AND coalesce(i.credential,'')=verified_credential FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  RETURN github_receive(delivery,event_name,installation,repository,issue,external_id,event_data);
END $$;
