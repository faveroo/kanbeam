"""Run against a migrated PostgreSQL database. Each fixture rolls back."""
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
