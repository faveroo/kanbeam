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
