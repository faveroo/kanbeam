"""Manage GitHub repository grants and verified identity mappings as the deployment operator."""
import argparse
import os
import re

import psycopg


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    for name in ("grant", "revoke"):
        action = actions.add_parser(name)
        action.add_argument("email")
        action.add_argument("installation", type=int)
        action.add_argument("repository", type=int)
        if name == "grant":
            action.add_argument("full_name", help="GitHub owner/repository")
    identity = actions.add_parser("map-identity")
    identity.add_argument("email")
    identity.add_argument("github_user_id", type=int)
    unmap = actions.add_parser("unmap-identity")
    unmap.add_argument("email")
    args = parser.parse_args()

    with psycopg.connect(os.environ["DATABASE_URL"]) as db:
        account = db.execute("SELECT id FROM accounts WHERE email=%s", (args.email.strip().lower(),)).fetchone()
        if not account:
            parser.error("a Kanbeam account must exist for this email")
        account_id = account[0]
        if args.action == "grant":
            if not re.fullmatch(r"[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+", args.full_name):
                parser.error("expected GitHub owner/repository")
            db.execute("INSERT INTO github_installations VALUES (%s) ON CONFLICT DO NOTHING",
                       (args.installation,))
            if db.execute("SELECT 1 FROM github_installations WHERE id=%s AND account_id IS NOT NULL",
                          (args.installation,)).fetchone():
                parser.error("manage personal installations in Meu GitHub")
            db.execute("INSERT INTO github_repositories VALUES (%s,%s,%s) "
                       "ON CONFLICT (installation_id,repository_id) DO UPDATE SET display_name=excluded.display_name",
                       (args.installation,args.repository,args.full_name))
            db.execute("INSERT INTO github_repository_grants VALUES (%s,%s,%s) ON CONFLICT DO NOTHING",
                       (args.installation,args.repository,account_id))
        elif args.action == "revoke":
            db.execute("DELETE FROM github_repository_grants "
                       "WHERE installation_id=%s AND repository_id=%s AND account_id=%s "
                       "AND EXISTS (SELECT FROM github_installations i WHERE i.id=installation_id AND i.account_id IS NULL)",
                       (args.installation,args.repository,account_id))
        elif args.action == "map-identity":
            db.execute("INSERT INTO github_identities VALUES (%s,%s) "
                       "ON CONFLICT (github_user_id) DO UPDATE SET account_id=excluded.account_id",
                       (args.github_user_id,account_id))
        else:
            db.execute("DELETE FROM github_identities WHERE account_id=%s", (account_id,))


if __name__ == "__main__":
    main()
