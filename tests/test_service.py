"""HTTP and WebSocket integration tests against a running disposable instance."""
import json
import os
import secrets
import unittest
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

import requests
from websockets.sync.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus


class Service(unittest.TestCase):
    def setUp(self):
        self.base = os.environ["APP_ORIGIN"]
        self.email = uuid4().hex + "@example.test"
        self.password = secrets.token_urlsafe()
        self.client = requests.Session()
        self.addCleanup(self.client.close)
        self.client.headers["Origin"] = self.base
        self.recovery = self.post("auth/register", email=self.email, name="Ana", password=self.password).json()["recovery"]
        self.assertEqual(self.post("auth/login", email=self.email, password=self.password).status_code, 200)
        self.id = self.post("boards", title="Entrega", key=uuid4().hex).json()["next"].split("/")[-1]

    def post(self, path, **fields):
        return self.client.post(self.base + "/api/" + path, data=fields, timeout=10)

    def socket(self, client=None):
        session = client if client is not None else self.client
        return connect(self.base.replace("http", "ws", 1) + "/live/" + self.id,
                       origin=self.base, additional_headers={"Cookie": "kanbeam_session="+session.cookies["kanbeam_session"]},
                       open_timeout=5, close_timeout=2)

    def command(self, action, version, **args):
        return self.post("boards/" + self.id, key=uuid4().hex, action=action, version=version, **args)

    def test_simultaneous_writes_and_reconnect(self):
        with self.socket() as ws:
            self.assertEqual(json.loads(ws.recv(timeout=5)), {"version": 1, "online": 1})
            with ThreadPoolExecutor(2) as executor:
                results = list(executor.map(lambda title: self.command("board.rename", 1, title=title).status_code,
                                            ["Sprint A", "Sprint B"]))
            self.assertEqual(sorted(results), [200, 409])
            self.assertEqual(json.loads(ws.recv(timeout=5))["version"], 2)
        self.assertEqual(self.command("board.rename", 2, title="Após reconectar").status_code, 200)
        with self.socket() as ws:
            self.assertEqual(json.loads(ws.recv(timeout=5))["version"], 3)

    def test_origin_and_recovery_invalidate_existing_sessions(self):
        self.client.headers["Origin"] = "https://unrelated.example"
        self.assertEqual(self.command("board.rename", 1, title="Other").status_code, 403)
        self.client.headers["Origin"] = self.base
        new_password = secrets.token_urlsafe()
        self.assertIn("recovery", self.post("auth/recover", email=self.email, code=self.recovery, password=new_password).json())
        self.assertEqual(self.client.get(self.base+"/api/boards/"+self.id).status_code, 401)
        self.assertEqual(self.post("auth/recover", email=self.email, code=self.recovery, password=new_password).status_code, 401)
        self.assertEqual(self.post("auth/login", email=self.email, password=self.password).status_code, 401)
        self.assertEqual(self.post("auth/login", email=self.email, password=new_password).status_code, 200)

    def test_membership_revocation_closes_socket(self):
        other = requests.Session()
        self.addCleanup(other.close)
        other.headers["Origin"] = self.base
        email = uuid4().hex+"@example.test"
        for action in ["register", "login"]:
            other.post(self.base+"/api/auth/"+action,data=dict(name="Bia",email=email,password=self.password)).raise_for_status()
        with self.assertRaises(InvalidStatus):
            self.socket(other)
        self.assertEqual(self.command("member.set", 1, email=email, role="viewer").status_code, 200)
        with self.socket(other) as ws:
            self.assertEqual(json.loads(ws.recv(timeout=5))["version"], 2)
            self.assertEqual(self.command("member.remove", 2, email=email).status_code, 200)
            with self.assertRaises(ConnectionClosed):
                ws.recv(timeout=5)
        self.assertEqual(other.get(self.base+"/api/boards/"+self.id).status_code, 404)
