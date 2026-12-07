ALTER TABLE accounts ADD COLUMN credential_version integer NOT NULL DEFAULT 1;
ALTER TABLE sessions ADD COLUMN credential_version integer NOT NULL DEFAULT 1;
