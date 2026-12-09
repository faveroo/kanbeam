"""HTTP and WebSocket integration tests against a running disposable instance."""
import hashlib
import hmac
import json
import os
import secrets
import subprocess
import time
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

    @unittest.skipUnless(os.getenv("GITHUB_WEBHOOK_SECRET"), "requires the disposable webhook secret")
    def test_github_rejects_invalid_signature_and_changed_body(self):
        body = b'{"installation":{"id":101},"repository":{"id":202},"action":"opened","issue":{"id":22,"number":45}}'
        signature = "sha256=" + hmac.new(os.environ["GITHUB_WEBHOOK_SECRET"].encode(), body, hashlib.sha256).hexdigest()
        headers = {"Content-Type":"application/json","X-GitHub-Event":"issues",
                   "X-GitHub-Delivery":str(uuid4()),"X-Hub-Signature-256":signature}
        endpoint = self.base + "/webhooks/github"
        self.assertEqual(requests.post(endpoint,data=body+b" ",headers=headers,timeout=10).status_code, 401)
        self.assertEqual(requests.post(endpoint,data=body,headers=headers,timeout=10).status_code, 202)
        headers["X-Hub-Signature-256"] = "sha256=" + "0"*64
        self.assertEqual(requests.post(endpoint,data=body,headers=headers,timeout=10).status_code, 401)

    @unittest.skipUnless(os.getenv("KANBEAM_TEST_PERSONAL_GITHUB"), "requires disposable personal GitHub settings")
    def test_personal_github_settings_and_webhook_authentication(self):
        import psycopg

        path = "/api/profile/github"
        self.assertEqual(requests.get(self.base + path, timeout=10).status_code, 401)
        self.assertEqual(self.post("profile/github", operation="save", installation="1").status_code, 422)
        original = self.client.get(self.base + path, timeout=10).json()
        self.assertTrue(original["enabled"])
        self.assertIsNone(original["installation"])
        installation = secrets.randbits(60) + 1
        secret = secrets.token_hex(32)
        # The fixture can verify webhooks and has no GitHub private key.
        seal = """
          [Installation, Secret] = init:get_plain_arguments(),
          Key = binary:decode_hex(list_to_binary(os:getenv("GITHUB_CREDENTIALS_KEY"))),
          Nonce = crypto:strong_rand_bytes(12),
          AAD = iolist_to_binary(["kanbeam-github-v1:", Installation]),
          Plain = iolist_to_binary(json:encode(#{secret => list_to_binary(Secret)})),
          {Cipher, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Plain, AAD, 16, true),
          io:put_chars(base64:encode(<<Nonce/binary, Tag/binary, Cipher/binary>>)), halt().
        """
        sealed = subprocess.run(["erl", "-noshell", "-eval", seal, "-extra", str(installation), secret],
                                capture_output=True, text=True, check=True, timeout=15).stdout.strip()

        with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as db:
            owner = db.execute("SELECT id FROM accounts WHERE email=%s", (self.email,)).fetchone()[0]
            db.execute("SELECT github_authorize_repository(%s,%s,'',%s,202,'example/personal')",
                       (owner, installation, sealed))
            try:
                settings = self.client.get(self.base + path, timeout=10).json()
                self.assertEqual(settings, {**original, "installation": str(installation),
                                            "repositories": ["example/personal"]})

                def deliver(body_installation, signing_secret):
                    body = json.dumps(dict(installation={"id": body_installation}, repository={"id": 202},
                                           action="opened", issue={"id": 7, "number": 5})).encode()
                    signature = hmac.new(signing_secret.encode(), body, hashlib.sha256).hexdigest()
                    return requests.post(settings["webhook"], data=body, timeout=10, headers={
                        "Content-Type": "application/json", "X-GitHub-Event": "issues",
                        "X-GitHub-Delivery": str(uuid4()), "X-Hub-Signature-256": "sha256=" + signature,
                    }).status_code

                self.assertEqual(deliver(installation, "wrong-secret"), 401)
                self.assertEqual(deliver(installation + 1, secret), 401)
                self.assertEqual(deliver(installation, secret), 202)
                self.assertEqual(self.post("profile/github", operation="remove").status_code, 200)
                self.assertEqual(deliver(installation, secret), 404)
            finally:
                db.execute("DELETE FROM github_installations WHERE id=%s", (installation,))

    @unittest.skipUnless(os.getenv("KANBEAM_TEST_WORKER"), "requires the disposable GitHub App configuration")
    def test_github_worker_persists_key_failure_and_remains_available(self):
        import psycopg

        installation = secrets.randbits(62)
        repository = secrets.randbits(62)
        with psycopg.connect(os.environ["DATABASE_URL"],autocommit=True) as db:
            owner = db.execute("SELECT id FROM accounts WHERE email=%s",(self.email,)).fetchone()[0]
            db.execute("INSERT INTO github_installations VALUES (%s)",(installation,))
            try:
                db.execute("INSERT INTO github_repositories VALUES (%s,%s,'example/public')",(installation,repository))
                db.execute("INSERT INTO github_repository_grants VALUES (%s,%s,%s)",(installation,repository,owner))
                first,reopen,done = [row[0] for row in db.execute(
                    "SELECT id FROM lanes WHERE board_id=%s ORDER BY position",(self.id,))]
                reply = self.command("github.connect",1,repository=f"{installation}:{repository}",
                                     new=first,reopen=reopen,done=done,title="true",state="true")
                self.assertEqual(reply.status_code,200,reply.text)
                deadline = time.monotonic()+8
                row = None
                while time.monotonic()<deadline:
                    row = db.execute("SELECT error,state FROM integration_outbox WHERE board_id=%s",(self.id,)).fetchone()
                    if row and row[0]:
                        break
                    time.sleep(.2)
                self.assertIsNotNone(row)
                self.assertEqual(row,("GitHub HTTP/status 503","leased"))
                self.assertEqual(self.client.get(self.base+"/health",timeout=5).status_code,200)
            finally:
                db.execute("DELETE FROM github_installations WHERE id=%s",(installation,))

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

    def test_two_participants_receive_committed_edits_and_role_changes(self):
        editor = requests.Session()
        self.addCleanup(editor.close)
        editor.headers["Origin"] = self.base
        email = uuid4().hex + "@example.test"
        for action in ["register", "login"]:
            editor.post(self.base+"/api/auth/"+action, data=dict(name="Rui", email=email,
                        password=self.password), timeout=10).raise_for_status()
        self.command("member.set", 1, email=email, role="editor").raise_for_status()
        endpoint = self.base + "/api/boards/" + self.id
        with self.socket() as first:
            self.assertEqual(json.loads(first.recv(timeout=5))["online"], 1)
            with self.socket(editor) as second:
                for ws in [first, second]:
                    self.assertEqual(json.loads(ws.recv(timeout=5)), {"version": 2, "online": 2})
                command = dict(action="board.rename", title="\tRevisão compartilhada\n", key=uuid4().hex, version=2)
                editor.post(endpoint, data=command, timeout=10).raise_for_status()
                for ws in [first, second]:
                    self.assertEqual(json.loads(ws.recv(timeout=5))["version"], 3)
                self.assertEqual(self.client.get(endpoint, timeout=10).json()["title"], command["title"].strip())
                self.command("member.set", 3, email=email, role="viewer").raise_for_status()
                command.update(key=uuid4().hex, version=4)
                self.assertEqual(editor.post(endpoint, data=command, timeout=10).status_code, 403)
        editor.post(self.base+"/api/logout", data={"logout":"1"}, timeout=10).raise_for_status()
        self.assertEqual(editor.get(endpoint, timeout=10).status_code, 401)
