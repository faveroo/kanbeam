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
        email = self.scalar("SELECT email FROM accounts WHERE id=%s", self.viewer)
        self.command("member.remove", {"email": email}, 2)
        self.assertIsNone(self.scalar("SELECT assignee FROM tasks WHERE board_id=%s", self.board))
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

    def test_labels_are_case_insensitive_and_board_scoped(self):
        def label(action, arguments, version=1, user=None, board=None):
            return self.scalar("SELECT board_label_command(%s,%s,%s,%s,%s,%s)",
                               user or self.owner, board or self.board, version,
                               uuid4().hex, action, Jsonb(arguments))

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
