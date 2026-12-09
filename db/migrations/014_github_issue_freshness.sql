CREATE FUNCTION github_keep_issue_event_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  -- A redelivered older event can be merged into the pending job for this issue.
  NEW.data := NEW.data || jsonb_build_object('issue_updated_at',greatest(
    (OLD.data->>'issue_updated_at')::bigint,(NEW.data->>'issue_updated_at')::bigint));
  RETURN NEW;
END $$;

CREATE TRIGGER github_issue_event_version BEFORE UPDATE OF data ON integration_outbox
  FOR EACH ROW WHEN (OLD.kind='issue' AND OLD.data ? 'issue_updated_at')
  EXECUTE FUNCTION github_keep_issue_event_version();
