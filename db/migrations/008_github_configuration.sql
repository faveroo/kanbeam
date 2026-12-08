CREATE TABLE github_installations (
  id bigint PRIMARY KEY CHECK (id>0)
);
CREATE TABLE github_repositories (
  installation_id bigint NOT NULL REFERENCES github_installations ON DELETE CASCADE,
  repository_id bigint NOT NULL CHECK (repository_id>0),
  display_name text NOT NULL CHECK (length(display_name) BETWEEN 3 AND 201),
  PRIMARY KEY (installation_id,repository_id)
);
-- Provisioned by the deployment operator after checking the requester's GitHub access.
CREATE TABLE github_repository_grants (
  installation_id bigint NOT NULL,
  repository_id bigint NOT NULL,
  account_id text NOT NULL REFERENCES accounts ON DELETE CASCADE,
  PRIMARY KEY (installation_id,repository_id,account_id),
  FOREIGN KEY (installation_id,repository_id) REFERENCES github_repositories ON DELETE CASCADE
);
CREATE INDEX github_grants_by_account ON github_repository_grants(account_id,installation_id,repository_id);

CREATE TABLE github_identities (
  github_user_id bigint PRIMARY KEY CHECK (github_user_id>0),
  account_id text NOT NULL UNIQUE REFERENCES accounts ON DELETE CASCADE
);

CREATE TABLE board_integrations (
  id text PRIMARY KEY DEFAULT gen_random_uuid()::text,
  board_id text NOT NULL REFERENCES boards ON DELETE CASCADE,
  installation_id bigint NOT NULL,
  repository_id bigint NOT NULL,
  owner_id text NOT NULL,
  new_lane text NOT NULL,
  reopen_lane text NOT NULL,
  sync_title boolean NOT NULL DEFAULT true,
  sync_description boolean NOT NULL DEFAULT true,
  sync_labels boolean NOT NULL DEFAULT true,
  sync_assignees boolean NOT NULL DEFAULT false,
  sync_state boolean NOT NULL DEFAULT true,
  status text NOT NULL DEFAULT 'checking' CHECK (status IN ('checking','active','paused','blocked')),
  reconcile_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (board_id,id),
  UNIQUE (board_id,repository_id),
  FOREIGN KEY (installation_id,repository_id,owner_id) REFERENCES github_repository_grants ON DELETE CASCADE,
  FOREIGN KEY (board_id,new_lane) REFERENCES lanes(board_id,id) DEFERRABLE INITIALLY DEFERRED,
  FOREIGN KEY (board_id,reopen_lane) REFERENCES lanes(board_id,id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX github_integrations_by_repository ON board_integrations(installation_id,repository_id);
CREATE INDEX github_integrations_reconcile ON board_integrations(reconcile_at) WHERE status='active';

CREATE TABLE board_integration_done_lanes (
  board_id text NOT NULL,
  integration_id text NOT NULL,
  lane_id text NOT NULL,
  PRIMARY KEY (integration_id,lane_id),
  FOREIGN KEY (board_id,integration_id) REFERENCES board_integrations(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id,lane_id) REFERENCES lanes(board_id,id) DEFERRABLE INITIALLY DEFERRED
);

CREATE TABLE task_external_links (
  board_id text NOT NULL,
  integration_id text NOT NULL,
  task_id text NOT NULL UNIQUE,
  issue_id bigint NOT NULL CHECK (issue_id>0),
  issue_number bigint NOT NULL CHECK (issue_number>0),
  remote jsonb NOT NULL,
  updated_at timestamptz NOT NULL,
  PRIMARY KEY (integration_id,issue_id),
  UNIQUE (integration_id,issue_number),
  FOREIGN KEY (board_id,task_id) REFERENCES tasks(board_id,id) ON DELETE CASCADE,
  FOREIGN KEY (board_id,integration_id) REFERENCES board_integrations(board_id,id) ON DELETE CASCADE
);

CREATE TABLE webhook_deliveries (
  id text PRIMARY KEY CHECK (id ~ '^[A-Za-z0-9-]{1,80}$'),
  received_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX webhook_deliveries_received ON webhook_deliveries(received_at);

CREATE TABLE integration_outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  board_id text NOT NULL,
  integration_id text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('verify','issue','label','scan','push','create')),
  item text NOT NULL DEFAULT '',
  data jsonb NOT NULL DEFAULT '{}',
  state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','leased','done','failed')),
  attempts integer NOT NULL DEFAULT 0,
  available_at timestamptz NOT NULL DEFAULT now(),
  lease_token text,
  error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (board_id,integration_id) REFERENCES board_integrations(board_id,id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX integration_outbox_pending ON integration_outbox(integration_id,kind,item) WHERE state='pending';
CREATE INDEX integration_outbox_due ON integration_outbox(available_at,id) WHERE state IN ('pending','leased');
CREATE INDEX integration_outbox_board ON integration_outbox(board_id,state,id);
CREATE INDEX integration_outbox_task ON integration_outbox(integration_id,item,id DESC)
  WHERE kind IN ('push','create');

CREATE FUNCTION github_enqueue(target text, integration text, operation text, item_key text, payload jsonb DEFAULT '{}')
RETURNS void LANGUAGE sql AS $$
  INSERT INTO integration_outbox(board_id,integration_id,kind,item,data)
  VALUES (target,integration,operation,item_key,payload)
  ON CONFLICT (integration_id,kind,item) WHERE state='pending' DO NOTHING
$$;

CREATE FUNCTION github_board_settings(actor_id text, target text)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object(
    'repositories',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'key',g.installation_id::text||':'||g.repository_id::text,'name',r.display_name)
      ORDER BY r.display_name) FROM github_repository_grants g
      JOIN github_repositories r USING (installation_id,repository_id) WHERE g.account_id=actor_id),'[]'),
    'integrations',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'id',i.id,'name',r.display_name,'status',i.status,'new_lane',i.new_lane,'reopen_lane',i.reopen_lane,
      'done',ARRAY(SELECT d.lane_id FROM board_integration_done_lanes d WHERE d.integration_id=i.id),
      'title',i.sync_title,'description',i.sync_description,'labels',i.sync_labels,
      'assignees',i.sync_assignees,'state',i.sync_state) ORDER BY r.display_name)
      FROM board_integrations i JOIN github_repositories r USING (installation_id,repository_id)
      WHERE i.board_id=target),'[]'),
    'failures',coalesce((SELECT jsonb_agg(to_jsonb(f) ORDER BY f.id DESC)
      FROM (SELECT j.id::text AS id,j.kind,j.error,r.display_name AS repository
        FROM integration_outbox j JOIN board_integrations i ON i.id=j.integration_id
        JOIN github_repositories r USING (installation_id,repository_id)
        WHERE j.board_id=target AND j.state='failed' ORDER BY j.id DESC LIMIT 30) f),'[]'))::text
  FROM members WHERE board_id=target AND account_id=actor_id AND role='owner'
$$;

CREATE FUNCTION board_github_command(actor_id text, target text, expected integer, command_key text,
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
      UPDATE board_integrations SET new_lane=args->>'new',reopen_lane=args->>'reopen',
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
