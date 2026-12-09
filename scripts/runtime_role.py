"""Provision the local Compose runtime role using the migration connection."""
import os

import psycopg
from psycopg import sql

with psycopg.connect(os.environ["DATABASE_URL"]) as db:
    existing = db.execute("SELECT 1 FROM pg_roles WHERE rolname='kanbeam_app'").fetchone()
    statement = "ALTER ROLE kanbeam_app LOGIN PASSWORD {}" if existing else "CREATE ROLE kanbeam_app LOGIN PASSWORD {}"
    db.execute(sql.SQL(statement).format(sql.Literal(os.environ["APP_DB_PASSWORD"])))
    db.execute("GRANT USAGE ON SCHEMA public TO kanbeam_app")
    db.execute("GRANT SELECT ON schema_migrations TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE ON accounts TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, DELETE ON sessions TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON boards, members, lanes, tasks, login_limits TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT ON board_receipts, changes TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON labels, task_labels TO kanbeam_app")
    db.execute("GRANT SELECT ON github_installations, github_repositories, github_repository_grants, github_identities TO kanbeam_app")
    db.execute("GRANT INSERT, DELETE, UPDATE(credential) ON github_installations TO kanbeam_app")
    db.execute("GRANT INSERT, UPDATE(display_name) ON github_repositories TO kanbeam_app")
    db.execute("GRANT INSERT, UPDATE(account_id) ON github_repository_grants TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON board_integrations, board_integration_done_lanes, task_external_links, webhook_deliveries, integration_outbox TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON github_api_backoff, github_global_backoff TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON github_label_links, github_detached_issues TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON task_checklist_items, checklist_templates, github_triage_rules TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT ON task_comments TO kanbeam_app")
    db.execute("GRANT SELECT, INSERT, UPDATE(read_at) ON task_notifications TO kanbeam_app")
