CREATE TABLE accounts (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  email text NOT NULL UNIQUE CHECK (email = lower(email) AND length(email) BETWEEN 3 AND 254),
  name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 80),
  password_hash text NOT NULL,
  recovery_hash text NOT NULL
);

CREATE TABLE sessions (
  token_hash text PRIMARY KEY,
  account_id text NOT NULL REFERENCES accounts ON DELETE CASCADE,
  expires_at timestamptz NOT NULL DEFAULT now() + interval '14 days'
);
CREATE INDEX sessions_account ON sessions(account_id);
CREATE INDEX sessions_expiry ON sessions(expires_at);

CREATE TABLE login_limits (
  bucket text PRIMARY KEY,
  attempts integer NOT NULL,
  until_at timestamptz NOT NULL
);
CREATE INDEX login_limits_expiry ON login_limits(until_at);

CREATE TABLE boards (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  title text NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 120),
  version integer NOT NULL DEFAULT 1,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE members (
  board_id text NOT NULL REFERENCES boards ON DELETE CASCADE,
  account_id text NOT NULL REFERENCES accounts ON DELETE CASCADE,
  role text NOT NULL CHECK (role IN ('owner','editor','viewer')),
  PRIMARY KEY (board_id, account_id)
);
CREATE UNIQUE INDEX members_owner ON members(board_id) WHERE role = 'owner';
CREATE INDEX members_account ON members(account_id, board_id);

CREATE TABLE lanes (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL REFERENCES boards ON DELETE CASCADE,
  title text NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 100),
  position integer NOT NULL CHECK (position >= 0),
  UNIQUE (board_id, id),
  UNIQUE (board_id, position) DEFERRABLE INITIALLY DEFERRED
);
CREATE TABLE tasks (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL,
  lane_id text NOT NULL,
  title text NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 200),
  description text NOT NULL DEFAULT '' CHECK (length(description) <= 8000),
  priority text NOT NULL CHECK (priority IN ('low','medium','high')),
  assignee text,
  position integer NOT NULL CHECK (position >= 0),
  FOREIGN KEY (board_id, lane_id) REFERENCES lanes(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id, assignee) REFERENCES members(board_id,account_id) ON DELETE SET NULL (assignee),
  UNIQUE (lane_id,position) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX tasks_board_lane ON tasks(board_id,lane_id,position);
CREATE INDEX tasks_assignee ON tasks(board_id,assignee) WHERE assignee IS NOT NULL;

CREATE TABLE changes (
  board_id text NOT NULL REFERENCES boards ON DELETE CASCADE,
  version integer NOT NULL,
  account_id text NOT NULL REFERENCES accounts,
  command_id text NOT NULL CHECK (length(command_id) BETWEEN 16 AND 80),
  fingerprint text NOT NULL,
  action text NOT NULL,
  subject text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (board_id,version),
  UNIQUE (board_id,account_id,command_id)
);
