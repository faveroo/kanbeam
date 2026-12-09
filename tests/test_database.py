"""Run against a migrated PostgreSQL database. Each fixture rolls back."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import unittest
from uuid import uuid4

import psycopg
from psycopg.types.json import Jsonb


class BoardCommands(unittest.TestCase):
    def setUp(self):
        self.db = psycopg.connect(os.environ["DATABASE_URL"])
        self.addCleanup(self.db.close)
        self.owner, self.viewer, self.stranger = [self.account() for _ in range(3)]
        self.board = self.scalar("SELECT create_board(%s,%s,'Delivery')", self.owner, uuid4().hex)
        self.lanes = [row[0] for row in self.db.execute(
            "SELECT id FROM lanes WHERE board_id=%s ORDER BY position", (self.board,)
        )]
        self.db.execute("INSERT INTO members VALUES (%s,%s,'viewer')", (self.board, self.viewer))

    def scalar(self, sql, *params):
        return self.db.execute(sql, params).fetchone()[0]

    def account(self):
        return self.scalar("INSERT INTO accounts(email,name,password_hash,recovery_hash) "
                           "VALUES (%s,'Test','fixture','fixture') RETURNING id", uuid4().hex + "@example.test")

    def command(self, action, args, version=1, user=None, key=None):
        return self.scalar("SELECT board_command(%s,%s,%s,%s,%s,%s)", user or self.owner, self.board,
                           version, key or uuid4().hex, action, Jsonb(args))

    def rejected(self, code, *args, **kwargs):
        with self.assertRaises(psycopg.Error) as failure, self.db.transaction():
            self.command(*args, **kwargs)
        self.assertEqual(failure.exception.sqlstate, code)

    def test_role_isolation(self):
        self.rejected("KB404", "board.rename", {"title": "Forbidden"}, user=self.stranger)
        self.rejected("KB403", "board.rename", {"title": "Forbidden"}, user=self.viewer)
        self.assertEqual(self.scalar("SELECT version FROM boards WHERE id=%s", self.board), 1)

    def test_replay_precedes_version_check(self):
        key = uuid4().hex
        args = {"title": "Revised"}
        self.assertEqual(self.command("board.rename", args, key=key), 2)
        self.assertEqual(self.command("board.rename", args, key=key), 2)
        self.rejected("KB409", "board.rename", {"title": "Different"}, key=key)
        self.rejected("KB409", "board.rename", args)

    def test_move_and_nonempty_column_deletion(self):
        for number in range(3):
            self.command("task.create", {"lane": self.lanes[0], "title": str(number), "priority": "low"}, number+1)
        self.rejected("KB422", "lane.delete", {"item": self.lanes[0]}, version=4)
        task = self.scalar("SELECT id FROM tasks WHERE lane_id=%s AND position=1", self.lanes[0])
        self.command("task.move", {"item": task, "lane": self.lanes[1], "position": 0}, 4)
        self.assertEqual(self.db.execute("SELECT title,position FROM tasks WHERE lane_id=%s ORDER BY position",
                                         (self.lanes[0],)).fetchall(), [("0", 0), ("2", 1)])
        self.assertEqual(self.scalar("SELECT position FROM tasks WHERE id=%s", task), 0)

    def test_cross_board_items_and_foreign_assignees_are_rejected(self):
        second = self.scalar("SELECT create_board(%s,%s,'Second')", self.owner, uuid4().hex)
        lane = self.scalar("SELECT id FROM lanes WHERE board_id=%s LIMIT 1", second)
        self.rejected("KB404", "task.create", {"lane": lane, "title": "Private", "priority": "low"})
        self.rejected("23503", "task.create", {"lane": self.lanes[0], "title": "Private",
                                               "priority": "medium", "assignee": self.stranger})

    def test_removing_participant_unassigns_work_and_preserves_history(self):
        self.command("task.create", {"lane": self.lanes[0], "title": "Draft",
                                     "assignee": self.viewer, "priority": "high"})
        notice_sql = "SELECT my_notification_page(%s,'',false)"
        before = json.loads(self.scalar(notice_sql, self.viewer))["items"]
        self.assertEqual([notice["kind"] for notice in before], ["assignment"])
        self.assertEqual(json.loads(self.scalar(notice_sql, self.stranger))["items"], [])
        email = self.scalar("SELECT email FROM accounts WHERE id=%s", self.viewer)
        self.command("member.remove", {"email": email}, 2)
        self.assertIsNone(self.scalar("SELECT assignee FROM tasks WHERE board_id=%s", self.board))
        self.assertEqual(json.loads(self.scalar(notice_sql, self.viewer))["items"], [])
        self.assertEqual(self.scalar("SELECT count(*) FROM changes WHERE board_id=%s", self.board), 2)

    def test_board_create_and_delete_receipts(self):
        create_key, delete_key = uuid4().hex, uuid4().hex
        for _ in range(2):
            created = self.scalar("SELECT create_board(%s,%s,'Repeated')", self.owner, create_key)
        self.assertEqual(self.scalar("SELECT count(*) FROM lanes WHERE board_id=%s", created), 3)
        self.assertEqual(self.command("board.delete", {}, key=delete_key), 0)
        self.assertEqual(self.command("board.delete", {}, key=delete_key), 0)
        self.rejected("KB404", "board.delete", {}, user=self.stranger, key=delete_key)

    def task(self, title, position_lane=2):
        version = self.scalar("SELECT version FROM boards WHERE id=%s", self.board)
        self.command("task.create", {"lane": self.lanes[position_lane], "title": title,
                                     "priority": "low"}, version)
        return self.scalar("SELECT id FROM tasks WHERE board_id=%s AND title=%s", self.board, title)

    def test_retention_and_restore(self):
        first, keep, last = [self.task(title) for title in ("first", "keep", "last")]
        manual = self.task("manual", 0)
        self.db.execute("UPDATE tasks SET completed_at=now()-interval '40 days' "
                        "WHERE id=ANY(%s)", ([first, last],))
        self.assertEqual(self.scalar("SELECT archived FROM archive_due_tasks(100) "
                                     "WHERE board_id=%s", self.board), 2)
        self.assertEqual(self.scalar("SELECT position FROM tasks WHERE id=%s", keep), 0)
        self.command("task.archive", {"item": manual}, 6)
        self.command("task.restore", {"item": first}, 7)
        self.assertTrue(self.scalar("SELECT archived_at IS NULL AND completed_at IS NOT NULL "
                                    "AND position=1 FROM tasks WHERE id=%s", first))
        self.assertFalse(self.scalar("SELECT EXISTS (SELECT FROM archive_due_tasks(100) "
                                     "WHERE board_id=%s)", self.board))

    def test_manual_archive_and_disabled_retention(self):
        item = self.task("done")
        self.command("board.archive_settings", {"days": ""}, 2)
        self.db.execute("UPDATE tasks SET completed_at=now()-interval '100 days' WHERE id=%s", (item,))
        self.assertFalse(self.scalar("SELECT EXISTS (SELECT FROM archive_due_tasks(100) "
                                     "WHERE board_id=%s)", self.board))
        self.command("task.archive", {"item": item}, 3)
        self.rejected("KB422", "lane.delete", {"item": self.lanes[2]}, version=4)
        self.command("task.restore", {"item": item}, 4)
        self.assertIsNone(self.scalar("SELECT archived_at FROM tasks WHERE id=%s", item))

    def test_jobs_skip_locked_board_during_edit(self):
        item = self.task("draft")
        self.db.execute("UPDATE tasks SET completed_at=now()-interval '40 days' WHERE id=%s", (item,))
        self.db.commit()
        self.addCleanup(self.clean_committed_board)
        self.command("task.edit", {"item": item, "title": "edited", "priority": "low"}, 2)

        def run_job():
            with psycopg.connect(os.environ["DATABASE_URL"]) as db:
                db.execute("SET LOCAL statement_timeout='2s'")
                return db.execute("SELECT archived FROM archive_due_tasks(100) WHERE board_id=%s",
                                  (self.board,)).fetchone()

        with ThreadPoolExecutor(max_workers=1) as pool:
            self.assertIsNone(pool.submit(run_job).result())
            self.db.commit()
            self.assertEqual(pool.submit(run_job).result(), (1,))
        self.assertEqual(self.scalar("SELECT title FROM tasks WHERE id=%s", item), "edited")

    def clean_committed_board(self):
        self.db.rollback()
        self.db.execute("DELETE FROM boards WHERE id=%s", (self.board,))
        self.db.execute("DELETE FROM accounts WHERE id=ANY(%s)", ([self.owner, self.viewer, self.stranger],))
        self.db.commit()

    def label_command(self, action, arguments, version=1, user=None, board=None):
        return self.scalar("SELECT board_label_command(%s,%s,%s,%s,%s,%s)",
                           user or self.owner, board or self.board, version,
                           uuid4().hex, action, Jsonb(arguments))

    def test_labels_are_case_insensitive_and_board_scoped(self):
        label = self.label_command
        self.assertEqual(label("label.create", {"title": " Bug ", "color": "#A0BCDE"}), 2)
        bug = self.scalar("SELECT id FROM labels WHERE board_id=%s AND name='Bug'", self.board)
        with self.assertRaises(psycopg.errors.UniqueViolation), self.db.transaction():
            label("label.create", {"title": "BUG", "color": "#ff0000"}, 2)
        with self.assertRaises(psycopg.Error) as failure, self.db.transaction():
            label("label.delete", {"label": bug}, 2, user=self.viewer)
        self.assertEqual(failure.exception.sqlstate, "KB403")
        label("label.create", {"title": "UX", "color": "#abcdef"}, 2)
        ux = self.scalar("SELECT id FROM labels WHERE board_id=%s AND name='UX'", self.board)
        item = self.task("card")
        label("task.label_add", {"item": item, "label": bug}, 4)
        label("task.label_add", {"item": item, "label": ux}, 5)
        second = self.scalar("SELECT create_board(%s,%s,'Other')", self.owner, uuid4().hex)
        label("label.create", {"title": "Bug", "color": "#abcdef"}, board=second)
        foreign = self.scalar("SELECT id FROM labels WHERE board_id=%s", second)
        with self.assertRaises(psycopg.Error) as failure, self.db.transaction():
            label("task.label_add", {"item": item, "label": foreign}, 6)
        self.assertEqual(failure.exception.sqlstate, "KB404")
        with self.assertRaises(psycopg.errors.ForeignKeyViolation), self.db.transaction():
            self.db.execute("INSERT INTO task_labels VALUES (%s,%s,%s)", (self.board, item, foreign))
        label("label.edit", {"label": bug, "title": "Defect", "color": "#abcdef", "description": "Report"}, 6)
        self.assertEqual(self.scalar("SELECT count(*) FROM task_labels WHERE task_id=%s", item), 2)
        label("task.label_remove", {"item": item, "label": ux}, 7)
        self.command("task.archive", {"item": item}, 8)
        self.assertEqual(self.scalar("SELECT label_id FROM task_labels WHERE task_id=%s", item), bug)
        label("label.delete", {"label": bug}, 9)
        self.assertEqual(self.scalar("SELECT count(*) FROM task_labels WHERE task_id=%s", item), 0)
        label("label.create", {"title": "Ação", "color": "#abcdef"}, 10)
        with self.assertRaises(psycopg.errors.UniqueViolation), self.db.transaction():
            label("label.create", {"title": "AÇÃO", "color": "#abcdef"}, 11)

    def test_active_and_archived_cursors_are_bounded(self):
        self.db.execute("INSERT INTO tasks(board_id,lane_id,title,priority,position,archived_at) "
                        "SELECT %s,%s,'record '||n,'low',n,CASE WHEN n>2499 THEN now() END "
                        "FROM generate_series(0,5499) n", (self.board, self.lanes[0]))
        snapshot = self.scalar("SELECT board_snapshot(%s,%s,'{}')", self.owner, self.board)
        snapshot = json.loads(snapshot)
        self.assertEqual(snapshot["archived"], 3000)
        lane = snapshot["lanes"][0]
        self.assertEqual((lane["total"], len(lane["tasks"]), lane["next"]), (2500, 20, 19))
        next_active = self.scalar("SELECT active_lane_page(%s,%s,%s,'{}')",
                                  self.board, self.lanes[0], lane["next"])
        self.assertEqual([t["position"] for t in next_active["tasks"]], list(range(20, 40)))
        archives = []
        cursor = ""
        while cursor is not None:
            page = json.loads(self.scalar("SELECT board_archive_page(%s,%s,%s,'','', 'low','{}')",
                                          self.owner, self.board, cursor))
            self.assertLessEqual(len(page["tasks"]), 25)
            archives.extend(task["id"] for task in page["tasks"])
            cursor = page["next"]
        self.assertEqual((len(archives), len(set(archives))), (3000, 3000))
        self.assertIsNone(self.scalar("SELECT board_archive_page(%s,%s,'','','','','{}')",
                                      self.stranger, self.board))

    def github_command(self, kind, fields, user=None):
        version = self.scalar("SELECT version FROM boards WHERE id=%s", self.board)
        return self.scalar("SELECT board_github_command(%s,%s,%s,%s,%s,%s)",
                           user or self.owner, self.board, version, uuid4().hex, kind, Jsonb(fields))

    def github_setup(self, personal=False):
        install = 101
        repository = 202
        if personal:
            self.scalar("SELECT github_authorize_repository(%s,101,'','sealed',202,'example/public')", self.owner)
        else:
            self.db.execute("INSERT INTO github_installations VALUES (%s)", (install,))
            self.db.execute("INSERT INTO github_repositories VALUES (%s,%s,'example/public')", (install, repository))
            self.db.execute("INSERT INTO github_repository_grants VALUES (%s,%s,%s)", (install, repository, self.owner))
        fields = dict(repository=f"{install}:{repository}", new=self.lanes[0], reopen=self.lanes[1],
                      done=self.lanes[2], title=True, description=True, labels=True, assignees=True, state=True)
        with self.assertRaises(psycopg.Error) as denied, self.db.transaction():
            self.github_command("github.connect", fields, self.viewer)
        self.assertEqual(denied.exception.sqlstate, "KB403")
        self.github_command("github.connect", fields)
        job = self.github_claim("verify")
        self.scalar("SELECT github_public_name(%s,%s,'example/public')", job["id"], job["lease_token"])
        self.github_result(job)
        return self.scalar("SELECT id FROM board_integrations WHERE board_id=%s", self.board)

    def github_claim(self, kind):
        job = json.loads(self.scalar("SELECT github_claim()"))
        self.assertEqual(job["kind"], kind)
        return job

    def github_result(self, job, state="done", reason="", wait=0):
        return self.scalar("SELECT github_job_result(%s,%s,%s,%s,%s)",
                           job["id"], job["lease_token"], state, reason, wait)

    def github_delivery(self, delivery, metadata=None, repository=202):
        return self.scalar("SELECT github_receive(%s,'issue',101,%s,45,123456,%s)",
                           delivery, repository, Jsonb(metadata or {}))

    def github_issue(self, job, state, date, mode="issue", **fields):
        issue = dict(id=123456, number=45, updated_at=date, created_at=date, state=state,
                     title="Sync test", body="<script>plain text</script>", assignees=[], labels=[])
        issue.update(fields)
        self.scalar("SELECT github_apply_issue(%s,%s,%s,%s)", job["id"], job["lease_token"], Jsonb(issue), mode)
        return self.scalar("SELECT task_id FROM task_external_links WHERE board_id=%s", self.board)

    def test_personal_app_restricts_grants_webhooks_and_credential_replacement(self):
        integration = self.github_setup(personal=True)
        with self.assertRaises(psycopg.Error) as grant, self.db.transaction():
            self.db.execute("INSERT INTO github_repository_grants VALUES (101,202,%s)", (self.stranger,))
        self.assertEqual(grant.exception.sqlstate, "KB403")
        with self.assertRaises(psycopg.Error) as claim, self.db.transaction():
            self.scalar("SELECT github_authorize_repository(%s,101,'','another',202,'example/public')", self.stranger)
        self.assertEqual(claim.exception.sqlstate, "KB409")
        with self.assertRaises(psycopg.Error) as removal, self.db.transaction():
            self.scalar("SELECT github_remove_personal_app(%s,101)", self.owner)
        self.assertEqual(removal.exception.sqlstate, "KB409")

        self.scalar("SELECT github_authorize_repository(%s,101,'sealed','rotated',202,'example/public')", self.owner)
        delivery = "personal-delivery"
        receive = "SELECT github_receive_scoped(%s,'issue',101,202,45,123456,'{}',%s,%s)"
        self.assertFalse(self.scalar(receive, delivery, "", ""))
        self.assertFalse(self.scalar(receive, delivery, self.stranger, "rotated"))
        self.assertFalse(self.scalar(receive, delivery, self.owner, "sealed"))
        self.db.execute("INSERT INTO webhook_deliveries(id,event,installation_id) VALUES (%s,'issue',303)",
                        (delivery,))
        self.assertTrue(self.scalar(receive, delivery, self.owner, "rotated"))
        self.assertFalse(self.scalar(receive, delivery, self.owner, "rotated"))

        self.github_command("github.remove", {"integration": integration})
        self.scalar("SELECT github_remove_personal_app(%s,101)", self.owner)
        self.assertEqual(self.scalar("SELECT count(*) FROM github_repository_grants WHERE installation_id=101"), 0)

    def test_github_deduplicates_imports_and_restores_reopened_issue(self):
        integration = self.github_setup()
        self.github_command("github.import", {"integration": integration})
        scan = self.github_claim("scan")
        item = self.github_issue(scan, "open", "2020-01-01T00:00:00Z", "import",
                                 labels=[dict(id=91, name="Bug", color="ff0000", description="Defect")])
        self.github_result(scan)
        self.assertEqual(self.scalar("SELECT count(*) FROM task_labels WHERE task_id=%s", item), 1)
        self.assertFalse(self.github_delivery("foreign-id", repository=999))
        self.assertTrue(self.github_delivery("closed-delivery"))
        self.assertFalse(self.github_delivery("closed-delivery"))
        closed = self.github_claim("issue")
        self.assertEqual(self.github_issue(closed, "closed", "2021-01-01T00:00:00Z"), item)
        self.github_result(closed)
        self.assertEqual(self.scalar("SELECT lane_id FROM tasks WHERE id=%s", item), self.lanes[2])
        self.assertIsNotNone(self.scalar("SELECT completed_at FROM tasks WHERE id=%s", item))
        version = self.scalar("SELECT version FROM boards WHERE id=%s", self.board)
        self.command("task.archive", {"item": item}, version)
        self.assertEqual(self.scalar("SELECT count(*) FROM integration_outbox WHERE kind='push'"), 0)

        self.db.execute("UPDATE tasks SET archived_at='2022-01-01' WHERE id=%s", (item,))
        self.assertTrue(self.github_delivery("reopened-delivery"))
        reopened = self.github_claim("issue")
        self.assertEqual(self.github_issue(reopened, "open", "2022-02-01T00:00:00Z"), item)
        self.github_result(reopened)
        self.assertEqual(self.db.execute("SELECT lane_id,archived_at,completed_at FROM tasks WHERE id=%s",
                                        (item,)).fetchone(), (self.lanes[1], None, None))
        self.assertTrue(self.github_delivery("out-of-order"))
        stale = self.github_claim("issue")
        self.github_issue(stale, "closed", "2021-01-01T00:00:00Z", title="Old title")
        self.github_result(stale)
        self.assertEqual(self.scalar("SELECT lane_id FROM tasks WHERE id=%s", item), self.lanes[1])
        self.assertEqual(self.scalar("SELECT count(*) FROM tasks WHERE board_id=%s", self.board), 1)
        self.assertEqual(self.scalar("SELECT count(*) FROM integration_outbox WHERE kind='push'"), 0)

    def test_github_pending_issue_keeps_the_newest_webhook_version(self):
        self.github_setup()
        self.assertTrue(self.github_delivery("newer-close", {"issue_updated_at": 1704067202}))
        self.assertTrue(self.github_delivery("older-open", {"issue_updated_at": 1704067201, "opened": True}))
        job = self.github_claim("issue")
        self.assertEqual(job["data"]["issue_updated_at"], 1704067202)
        self.assertTrue(job["data"]["opened"])

    def test_github_triage_previews_and_routes_only_new_matching_cards(self):
        integration = self.github_setup()

        def triage(kind, **fields):
            version = self.scalar("SELECT version FROM boards WHERE id=%s", self.board)
            return self.scalar("SELECT board_github_triage_command(%s,%s,%s,%s,%s,%s)", self.owner,
                               self.board, version, uuid4().hex, "github.triage_" + kind,
                               Jsonb(dict(integration=integration, **fields)))

        triage("rule", label="Bug", lane=self.lanes[1])
        self.github_delivery("ordinary-update")
        ordinary = self.github_claim("issue")
        payload = dict(id=123456, number=45, updated_at="2025-01-01T00:00:00Z", state="open", labels=[])
        self.assertEqual(self.scalar("SELECT github_apply_issue(%s,%s,%s,'issue')",
                                     ordinary["id"], ordinary["lease_token"], Jsonb(payload)), "")
        self.github_result(ordinary)
        triage("settings", only_matching=True)
        triage("preview")
        preview = self.github_claim("scan")
        bug = dict(id=91, name="bug", color="ff0000", description="Defect")
        self.scalar("SELECT github_save_triage_preview(%s,%s,%s)", preview["id"], preview["lease_token"],
                    Jsonb([dict(id=123456, number=45, title="Match", state="open", labels=[bug]),
                           dict(id=765432, number=25, title="Skip", state="open", labels=[])]))
        settings = json.loads(self.scalar("SELECT github_board_settings(%s,%s)", self.owner, self.board))
        self.assertEqual([i["state"] for i in settings["integrations"][0]["triage_preview"]["items"]],
                         ["admitted", "excluded"])
        self.assertEqual(self.scalar("SELECT count(*) FROM tasks WHERE board_id=%s", self.board), 0)
        self.github_result(preview)

        self.github_delivery("missing-label")
        unmatched = self.github_claim("issue")
        self.assertEqual(self.scalar("SELECT github_apply_issue(%s,%s,%s,'issue')",
                                     unmatched["id"], unmatched["lease_token"], Jsonb(payload)), "")
        self.github_result(unmatched)

        self.github_delivery("added-label")
        new = self.github_claim("issue")
        item = self.github_issue(new, "open", "2025-01-02T00:00:00Z", labels=[bug])
        self.github_result(new)
        self.assertEqual(self.scalar("SELECT lane_id FROM tasks WHERE id=%s", item), self.lanes[1])
        self.assertTrue(self.scalar("SELECT task_matches_workspace(t,%s) FROM tasks t WHERE id=%s",
                                    Jsonb({"q": "example/public#45"}), item))

        self.github_delivery("removed-label")
        update = self.github_claim("issue")
        self.assertEqual(self.github_issue(update, "open", "2025-01-03T00:00:00Z", title="Still linked"), item)
        self.github_result(update)
        self.assertEqual(self.scalar("SELECT title FROM tasks WHERE id=%s", item), "Still linked")

    def test_github_local_move_commits_outbox_and_retries_failures(self):
        integration = self.github_setup()
        self.github_delivery("new-issue", {"opened": True})
        inbound = self.github_claim("issue")
        item = self.github_issue(inbound, "open", "2020-01-01T00:00:00Z")
        self.github_result(inbound)
        version = self.scalar("SELECT version FROM boards WHERE id=%s", self.board)
        self.command("task.move", {"item": item, "lane": self.lanes[2], "position": 0}, version)
        push = self.github_claim("push")
        context = json.loads(self.scalar("SELECT github_push_context(%s,%s)", push["id"], push["lease_token"]))
        self.assertEqual(context["desired"]["state"], "closed")
        self.assertEqual(context["baseline"]["state"], "open")
        self.github_result(push, "retry", "GitHub HTTP/status 503", 60)
        self.assertIsNone(self.scalar("SELECT github_claim()"))
        self.assertTrue(self.scalar("SELECT until_at>now() FROM github_api_backoff WHERE installation_id=101"))
        self.db.execute("UPDATE integration_outbox SET available_at=now(),attempts=7 WHERE id=%s", (push["id"],))
        self.db.execute("DELETE FROM github_api_backoff")
        self.db.execute("DELETE FROM github_global_backoff")
        reclaimed = self.github_claim("push")
        self.assertNotEqual(push["lease_token"], reclaimed["lease_token"])
        self.assertEqual(self.github_result(push), "")
        self.github_result(reclaimed, "retry", "GitHub HTTP/status 503")
        failures = json.loads(self.scalar("SELECT github_board_settings(%s,%s)", self.owner, self.board))["failures"]
        self.assertEqual(failures[0]["id"], str(push["id"]))
        self.github_command("github.retry", {"job": push["id"]})
        final = self.github_claim("push")
        self.github_issue(final, "closed", "2020-01-02T00:00:00Z", "push_ack")
        self.github_result(final)
        self.assertEqual(self.scalar("SELECT remote->>'state' FROM task_external_links WHERE task_id=%s", item), "closed")
        self.github_command("github.pause", {"integration": integration})
        self.assertFalse(self.github_delivery("while-paused"))

    def test_github_push_ack_merges_remote_labels_and_preserves_newer_local_edits(self):
        self.github_setup()
        self.github_delivery("new-issue", {"opened": True})
        inbound = self.github_claim("issue")
        item = self.github_issue(inbound, "open", "2024-01-01T00:00:00Z", labels=[
            dict(id=91, name="bug", color="ff0000"),
            dict(id=92, name="accessibility", color="ff0000"),
        ])
        self.github_result(inbound)
        bug = self.scalar("SELECT id FROM labels WHERE board_id=%s AND name='bug'", self.board)
        version = self.scalar("SELECT version FROM boards WHERE id=%s", self.board)
        version = self.label_command("task.label_remove", {"item": item, "label": bug}, version)
        push = self.github_claim("push")
        context = self.scalar("SELECT github_push_context(%s,%s)", push["id"], push["lease_token"])
        version = self.label_command("label.create", {"title": "team", "color": "#112233"}, version)
        team = self.scalar("SELECT id FROM labels WHERE board_id=%s AND name='team'", self.board)
        self.label_command("task.label_add", {"item": item, "label": team}, version)

        public = dict(id=123456, number=45, updated_at="2024-01-01T00:00:01Z", state="open",
                      labels=[dict(id=93, name="documentation", color="ff0000")])
        self.assertEqual(self.scalar("SELECT github_complete_push(%s,%s,%s,%s::jsonb,false)",
                                     push["id"], push["lease_token"], Jsonb(public), context), self.board)
        self.github_result(push)
        self.assertEqual(self.scalar("SELECT array_agg(l.name ORDER BY l.name) FROM task_labels tl "
                                     "JOIN labels l ON l.id=tl.label_id WHERE tl.task_id=%s", item),
                         ["documentation", "team"])
        pending = self.github_claim("push")
        followup = json.loads(self.scalar("SELECT github_push_context(%s,%s)", pending["id"], pending["lease_token"]))
        self.assertEqual(followup["baseline"]["labels"], ["documentation"])
        self.assertEqual(followup["desired"]["labels"], ["documentation", "team"])

    def test_github_explicit_creation_reuses_original_task_after_lost_response(self):
        integration = self.github_setup()
        item = self.task("local only", 0)
        self.assertIsNone(self.scalar("SELECT github_claim()"))
        self.github_command("github.create_issue", {"integration":integration,"item":item})
        opening = self.github_claim("create")
        marker = self.scalar("SELECT github_begin_create(%s,%s)", opening["id"], opening["lease_token"])
        self.assertIsNotNone(marker)
        self.assertIsNone(self.scalar("SELECT github_begin_create(%s,%s)", opening["id"], opening["lease_token"]))
        self.github_result(opening,"failed","GitHub HTTP/status 460")
        self.github_delivery("external-open", {"opened":True})
        incoming = self.github_claim("issue")
        self.assertEqual(self.github_issue(incoming,"open","2023-02-01T00:00:00Z",marker=marker),item)
        self.github_result(incoming)
        self.assertEqual(self.scalar("SELECT count(*) FROM tasks WHERE board_id=%s",self.board),1)
        version = self.scalar("SELECT version FROM boards WHERE id=%s",self.board)
        self.command("task.delete", {"item":item}, version)
        self.assertTrue(self.scalar("SELECT EXISTS (SELECT FROM github_detached_issues WHERE integration_id=%s AND issue_id=123456)",integration))

    def test_github_syncs_mapped_assignee_and_label_catalog(self):
        integration = self.github_setup()
        self.db.execute("INSERT INTO github_identities VALUES (313,%s)", (self.viewer,))
        self.github_delivery("issue-with-label-and-assignee", {"opened":True})
        inbound = self.github_claim("issue")
        item = self.github_issue(inbound,"open","2024-01-02T00:00:00Z",
                                 assignees=[313],labels=[dict(id=91,name="Bug",color="ff0000")])
        self.github_result(inbound)
        self.assertEqual(self.scalar("SELECT assignee FROM tasks WHERE id=%s",item),self.viewer)
        for current in (dict(id=91,name="Defect",color="ff0000"),None):
            self.assertTrue(self.scalar("SELECT github_receive(%s,'label',101,202,0,91,'{}')",uuid4().hex))
            label = self.github_claim("label")
            self.scalar("SELECT github_apply_label(%s,%s,%s)",label["id"],label["lease_token"],
                        Jsonb(current) if current is not None else None)
            self.github_result(label)
            if current:
                self.assertEqual(self.scalar("SELECT name FROM labels WHERE board_id=%s", self.board),"Defect")
        self.assertEqual(self.scalar("SELECT count(*) FROM task_labels WHERE task_id=%s",item),0)
        self.assertEqual(self.scalar("SELECT count(*) FROM integration_outbox WHERE integration_id=%s AND kind='push'",integration),0)
