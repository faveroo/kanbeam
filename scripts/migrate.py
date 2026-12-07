"""Apply pending numbered migrations with a transaction and database-wide lock."""
import os
from pathlib import Path

import psycopg


def migrate(connection):
    directory = Path(__file__).resolve().parents[1] / "db" / "migrations"
    with connection.transaction():
        connection.execute("SELECT pg_advisory_xact_lock(419073285)")
        connection.execute(
            "CREATE TABLE IF NOT EXISTS schema_migrations "
            "(name text PRIMARY KEY, applied_at timestamptz DEFAULT now())"
        )
        applied = {row[0] for row in connection.execute("SELECT name FROM schema_migrations")}
        for path in sorted(directory.glob("*.sql")):
            if path.name in applied:
                continue
            connection.execute(path.read_text(encoding="utf-8"))
            connection.execute("INSERT INTO schema_migrations(name) VALUES (%s)", (path.name,))
            print(f"Applied {path.name}", flush=True)


if __name__ == "__main__":
    with psycopg.connect(os.environ["DATABASE_URL"]) as database:
        migrate(database)
