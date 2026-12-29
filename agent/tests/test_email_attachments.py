"""Email attachments on approved drafts (2026-12-07). Offline: no SMTP, no Bridge, no Prism.

What Alex approves is a list of files BY CONTENT. These tests pin, on the agent side:

* what a turn may attach (hermes/plugins/omni-bridge/attachments.py): a file in the workspace
  or a temporary directory, never a credential, a link, a folder or anything outside;
* that the omni_propose tool and scripts/omni_propose.py hand Prism the BYTES (once) and then
  name the copy by id, and never claim a draft is sent;
* that the REAL proton_send.py, launched the way Prism launches it, re-hashes each file and
  refuses a changed, swapped, missing or foreign one BEFORE the grant is spent, that a grant
  for a draft without attachments cannot send one with, and that a message without
  attachments is byte-for-byte what it was before attachments existed.
"""
import email
import email.policy
import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

import send_grant  # noqa: E402
from test_one_door_review import APR, TOKEN, _Verifier, _closed_port  # noqa: E402

VECTORS = json.loads((ROOT / "tests/fixtures/send-grant-vectors.json").read_text())
GOLDEN = json.loads((ROOT / "tests/fixtures/proton-send-golden.json").read_text())
PLUGIN = ROOT / "hermes" / "plugins" / "omni-bridge"
PDF = b"%PDF-1.7\n" + bytes(range(256)) * 20 + b"\n%%EOF\n"


def _load(name):
    spec = importlib.util.spec_from_file_location("email_att_test_" + name, str(PLUGIN / (name + ".py")))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _spec(path, data, name="Invoice 2026-12.pdf", mime="application/pdf"):
    return {"path": path, "sha256": hashlib.sha256(data).hexdigest(), "size": len(data), "name": name, "mime": mime}


class DigestVectorsTest(unittest.TestCase):
    """The argv Prism builds for a draft WITH attachments, through the real parser, gives Prism's digest."""

    def test_prism_argv_with_attachments_gives_prisms_digest(self):
        import proton_send
        parser = proton_send.build_parser()
        self.assertGreaterEqual(len(VECTORS["emailAttachments"]), 2)
        for v in VECTORS["emailAttachments"]:
            args = parser.parse_args(v["argv"])
            self.assertEqual(len(args.attach), len(v["payload"]["attachments"]), v["argv"])
            d = send_grant.email_digest(args.to, args.cc, args.subject, args.reply_to_note,
                                        args.in_reply_to, args.references, v["body"], args.attach)
            self.assertEqual(d, v["digest"], v["argv"])
            # Without the attachments the digest is another one: they are bound.
            self.assertNotEqual(send_grant.email_digest(args.to, args.cc, args.subject, args.reply_to_note,
                                                        args.in_reply_to, args.references, v["body"]), v["digest"])
            for raw, fact in zip(args.attach, v["payload"]["attachments"]):
                spec = proton_send.parse_attach_arg(raw)
                self.assertEqual({k: spec[k] for k in ("sha256", "size", "name", "mime")},
                                 {k: fact[k] for k in ("sha256", "size", "name", "mime")})
                self.assertEqual(os.path.dirname(spec["path"]), v["store"])
                self.assertTrue(os.path.basename(spec["path"]).startswith(fact["id"] + "."))

    def test_every_change_to_the_attachments_changes_the_digest(self):
        base = (["a@b.co"], None, "S", None, None, None, "body")
        one, two = json.dumps(_spec("/s/da_x.pdf", b"1")), json.dumps(_spec("/s/da_y.pdf", b"2"))
        other_bytes = json.dumps(dict(json.loads(one), sha256=hashlib.sha256(b"3").hexdigest()))
        other_path = json.dumps(dict(json.loads(one), path="/elsewhere/da_x.pdf"))
        seen = {send_grant.email_digest(*base, a) for a in ([], [one], [two], [one, two], [two, one], [other_bytes], [other_path])}
        self.assertEqual(len(seen), 7)
        # No attachments: exactly the digest it always was (old vectors still hold).
        self.assertEqual(send_grant.email_digest(*base), send_grant.email_digest(*base, []))
        self.assertEqual(send_grant.email_digest(*base), send_grant.email_digest(*base, None))
        v = VECTORS["email"][0]
        import proton_send
        a = proton_send.build_parser().parse_args(v["argv"])
        self.assertEqual(send_grant.email_digest(a.to, a.cc, a.subject, a.reply_to_note, a.in_reply_to, a.references,
                                                 v["body"], a.attach), v["digest"])


class NoAttachmentIsUnchangedTest(unittest.TestCase):
    """A message without attachments is the bytes main composed before this change (Date / Message-ID fixed)."""

    def test_byte_for_byte(self):
        import proton_send
        self.assertGreaterEqual(len(GOLDEN["cases"]), 3)
        for case in GOLDEN["cases"]:
            for extra in ({}, {"attachments": []}, {"attachments": None}):
                # ACCOUNT / FROM_NAME are read from the environment at import; another test may have
                # imported the module under a test account. The golden messages are Alex's.
                with mock.patch.object(proton_send, "formatdate", lambda **k: GOLDEN["date"]), \
                        mock.patch.object(proton_send, "make_msgid", lambda **k: GOLDEN["messageId"]), \
                        mock.patch.object(proton_send, "ACCOUNT", "owner@example.com"), \
                        mock.patch.object(proton_send, "FROM_NAME", "Alex Morgan"):
                    r = proton_send.send_email(dry_run=True, **case["args"], **extra)
                self.assertEqual(r["raw"], case["raw"], case["args"]["subject"])
                self.assertNotIn("attachments", r)


class SelfCheckTest(unittest.TestCase):
    def test_proton_send_self_check_passes_offline(self):
        env = dict(os.environ, PROTON_BRIDGE_SMTP_PORT=str(_closed_port()))
        p = subprocess.run([sys.executable, str(ROOT / "scripts/proton_send.py"), "--test"],
                           capture_output=True, env=env, timeout=120)
        out = p.stdout.decode()
        self.assertEqual(p.returncode, 0, out[-2000:])
        self.assertNotIn("FAIL", out)
        for line in ("hash mismatch is refused", "a file swapped, grown or removed after approval is refused",
                     "a path outside the store (or not a store file) is refused",
                     "multipart/mixed parses; text first; bytes round-trip; threading kept"):
            self.assertIn("ok    " + line, out)


class RealProtonSendAttachmentTest(unittest.TestCase):
    """scripts/proton_send.py itself, as Prism launches it: argv + stdin + a grant on fd 3."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="email-att-")
        self.store = os.path.realpath(os.path.join(self.tmp, "store"))
        os.makedirs(self.store)
        os.makedirs(os.path.join(self.tmp, "scripts"))
        for f in ("proton_send.py", "send_grant.py"):
            shutil.copy(ROOT / "scripts" / f, os.path.join(self.tmp, "scripts", f))
        Path(self.tmp, "scripts/proton_mail.py").write_text(
            "def keychain_read(*a):\n    raise SystemExit('KEYCHAIN REACHED')\n"
            "def load_state():\n    return {}\ndef save_state(s):\n    pass\n")
        self.file = os.path.join(self.store, "da_" + "A" * 22 + ".pdf")
        Path(self.file).write_bytes(PDF)
        self.body = "The invoice is attached.\n"
        self.attach = json.dumps(_spec(self.file, PDF))
        self.argv = ["send", "--approved", "--json", "--body-file", "-", "--subject", "Invoice 2026-12",
                     "--to", "kevin@example.org", "--allow-external", "--attach", self.attach]
        self.digest = send_grant.email_digest(["kevin@example.org"], None, "Invoice 2026-12", None, None, None,
                                              self.body, [self.attach])
        self.verifier = _Verifier(self.digest)
        Path(self.tmp, ".env").write_text("PRISM_GRANT_URL=http://127.0.0.1:%d\nOMNI_DRAFT_ATTACHMENT_DIR=%s\n"
                                          % (self.verifier.port, self.store))

    def tearDown(self):
        self.verifier.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_send(self, argv, grant=TOKEN, env_extra=None):
        env = {"PATH": os.environ.get("PATH", ""), "HOME": self.tmp, "PROTON_SEND_ALLOW_EXTERNAL": "1",
               "PROTON_BRIDGE_SMTP_PORT": str(_closed_port())}
        env.update(env_extra or {})
        r, w = os.pipe()
        os.write(w, grant.encode())
        os.close(w)
        env["PRISM_SEND_GRANT_FD"] = str(r)
        env["PRISM_SEND_GRANT_APPROVAL"] = APR
        try:
            return subprocess.run([sys.executable, os.path.join(self.tmp, "scripts/proton_send.py")] + argv,
                                  input=self.body.encode(), capture_output=True, env=env, pass_fds=(r,), timeout=60)
        finally:
            os.close(r)

    def test_approved_bytes_pass_the_gate_once(self):
        p = self.run_send(self.argv)
        self.assertEqual(len(self.verifier.calls), 1)
        self.assertEqual(self.verifier.calls[0][1]["digest"], self.digest, "the digest covers the --attach value")
        # The gate passed and the next step was the (closed) SMTP port: nothing left the machine.
        self.assertIn(b"cannot reach Proton Bridge SMTP", p.stderr)
        self.assertNotIn(b"KEYCHAIN REACHED", p.stderr + p.stdout)

    def test_file_swapped_after_approval_is_refused_before_the_grant_is_spent(self):
        Path(self.file).write_bytes(PDF[:-8] + b"\n%%EVIL\n")  # same size, other bytes
        p = self.run_send(self.argv)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn(b"ERROR: Refusing to send: attachment", p.stderr)
        self.assertIn(b"changed since it was approved", p.stderr)
        self.assertEqual(self.verifier.calls, [], "the grant was never presented")
        self.assertNotIn(b"cannot reach Proton Bridge SMTP", p.stderr)

    def test_missing_or_linked_file_is_refused(self):
        os.unlink(self.file)
        p = self.run_send(self.argv)
        self.assertIn(b"missing from the store", p.stderr)
        elsewhere = os.path.join(self.tmp, "elsewhere.pdf")
        Path(elsewhere).write_bytes(PDF)
        os.symlink(elsewhere, self.file)  # the right bytes, reached through a link: still refused
        p = self.run_send(self.argv)
        self.assertIn(b"missing from the store (or is a link)", p.stderr)
        self.assertEqual(self.verifier.calls, [])

    def test_path_swapped_to_a_file_outside_the_store_is_refused(self):
        # Even with a grant minted for THIS argv (a compromised launcher), a path outside the store is not read.
        outside = os.path.join(self.tmp, "da_" + "B" * 22 + ".pdf")
        Path(outside).write_bytes(PDF)
        attach = json.dumps(_spec(outside, PDF))
        argv = self.argv[:-1] + [attach]
        self.verifier.digest = send_grant.email_digest(["kevin@example.org"], None, "Invoice 2026-12", None, None, None,
                                                       self.body, [attach])
        p = self.run_send(argv)
        self.assertIn(b"is not a file in the draft-attachment store", p.stderr)
        self.assertEqual(self.verifier.calls, [])
        # ...and the store is not taken from the process environment.
        p = self.run_send(argv, env_extra={"OMNI_DRAFT_ATTACHMENT_DIR": self.tmp})
        self.assertIn(b"is not a file in the draft-attachment store", p.stderr)

    def test_path_swapped_under_the_same_grant_is_refused(self):
        # The approved digest names self.file. Another store file (other bytes) under that grant: refused.
        other = os.path.join(self.store, "da_" + "C" * 22 + ".pdf")
        evil = b"%PDF-1.7\nsomething else entirely\n"
        Path(other).write_bytes(evil)
        p = self.run_send(self.argv[:-1] + [json.dumps(_spec(other, evil))])
        self.assertIn(b"Sends must be approved in Omni", p.stderr)
        self.assertNotIn(b"cannot reach Proton Bridge SMTP", p.stderr)
        # The same store file claimed under the approved sha256: refused locally, grant untouched.
        self.verifier = self.verifier  # (same verifier; its grant was burnt by the mismatch above)
        lied = dict(json.loads(self.attach), path=other)
        p = self.run_send(self.argv[:-1] + [json.dumps(lied)])
        self.assertIn(b"changed since it was approved", p.stderr)

    def test_grant_for_the_draft_without_attachments_cannot_send_with(self):
        self.verifier.digest = send_grant.email_digest(["kevin@example.org"], None, "Invoice 2026-12", None, None, None, self.body)
        p = self.run_send(self.argv)
        self.assertIn(b"Sends must be approved in Omni", p.stderr)
        self.assertNotIn(b"cannot reach Proton Bridge SMTP", p.stderr)
        self.assertEqual(len(self.verifier.calls), 1)
        # And the reverse: a grant for the draft WITH its attachment does not send the bare text.
        self.verifier.close()
        self.verifier = _Verifier(self.digest)
        Path(self.tmp, ".env").write_text("PRISM_GRANT_URL=http://127.0.0.1:%d\nOMNI_DRAFT_ATTACHMENT_DIR=%s\n"
                                          % (self.verifier.port, self.store))
        p = self.run_send(self.argv[:-2])
        self.assertIn(b"Sends must be approved in Omni", p.stderr)
        self.assertNotIn(b"cannot reach Proton Bridge SMTP", p.stderr)

    def test_dry_run_composes_a_parsable_multipart_and_opens_nothing(self):
        argv = [a for a in self.argv if a != "--approved"] + ["--dry-run"]
        p = self.run_send(argv)
        self.assertEqual(p.returncode, 0, p.stderr.decode()[-500:])
        self.assertEqual(self.verifier.calls, [], "a dry run needs no grant and spends none")
        self.assertIn(b"Content-Type: multipart/mixed", p.stdout)
        self.assertIn(b'filename="Invoice 2026-12.pdf"', p.stdout)

    def test_library_round_trip(self):
        import proton_send
        with mock.patch.dict(os.environ, {"PROTON_SEND_ALLOW_EXTERNAL": "1"}):
            r = proton_send.send_email(["kevin@example.org"], "Invoice", self.body, dry_run=True, allow_external=True,
                                       attachments=[_spec(self.file, PDF, name="Rechnung \"Müller\" №7.pdf")],
                                       attachment_root_dir=self.store)
        m = email.message_from_bytes(r["raw"].encode("utf-8"), policy=email.policy.SMTP)
        text, att = list(m.iter_parts())
        self.assertEqual(text.get_content_type(), "text/plain")
        self.assertEqual(att.get_filename(), "Rechnung \"Müller\" №7.pdf")
        self.assertEqual(att.get_payload(decode=True), PDF)
        self.assertEqual(r["attachments"], [{"name": "Rechnung \"Müller\" №7.pdf", "mime": "application/pdf",
                                             "size": len(PDF), "sha256": hashlib.sha256(PDF).hexdigest()}])


class AttachPolicyTest(unittest.TestCase):
    """What a turn may attach: hermes/plugins/omni-bridge/attachments.py with the guard's own paths module."""

    def setUp(self):
        self.att, self.paths = _load("attachments"), _load("paths")
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="email-att-home-"))
        self.ws = os.path.join(self.home, "omni-workspace")
        os.makedirs(self.ws)
        self.env = mock.patch.dict(os.environ, {"HOME": self.home, "OMNI_BRIDGE_WORKSPACE": self.ws,
                                                "HERMES_HOME": os.path.join(self.home, ".hermes"),
                                                "OMNI_UPLOAD_DIR": os.path.join(self.home, "omni-uploads")})
        self.env.start()
        self.invoice = self.put(os.path.join(self.ws, "invoices", "Invoice 12.pdf"), PDF)

    def tearDown(self):
        self.env.stop()
        shutil.rmtree(self.home, ignore_errors=True)

    def put(self, path, data):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        Path(path).write_bytes(data)
        return path

    def refused(self, entry, word, budget=None):
        with self.assertRaises(self.att.Refused) as cm:
            self.att.read(entry, self.paths, *([budget] if budget is not None else []))
        self.assertIn(word, str(cm.exception), entry)

    def test_a_workspace_or_temp_file_is_read_once(self):
        self.assertEqual(self.att.read(self.invoice, self.paths), ("Invoice 12.pdf", PDF))
        tmp = tempfile.NamedTemporaryFile(suffix=".pdf", delete=False)
        tmp.write(PDF)
        tmp.close()
        try:
            self.assertEqual(self.att.read(tmp.name, self.paths)[1], PDF)
        finally:
            os.unlink(tmp.name)

    def test_secret_paths_and_names_are_never_attachable(self):
        # Wherever they are — even inside the workspace, even renamed to look like a document.
        for rel in (".env", ".env.local", "id_rsa", "server.pem", "credentials.json", "google_token.json", ".netrc"):
            self.refused(self.put(os.path.join(self.ws, "x", rel), b"SECRET=1\n"), "credential or private file")
        self.refused(self.put(os.path.join(self.home, ".ssh", "id_ed25519.pdf"), PDF), "credential or private file")
        self.refused(self.put(os.path.join(self.home, ".hermes", "auth.json"), b"{}"), "credential or private file")
        self.refused(self.put(os.path.join(self.home, "Library", "Keychains", "login.pdf"), PDF), "credential or private file")
        self.refused(os.path.join(str(ROOT), ".env"), "credential or private file")
        self.refused(os.path.join(str(ROOT), "state", "proton-mail-state.json"), "credential or private file")

    def test_outside_the_roots_is_refused(self):
        # (The test's HOME is itself in a temporary directory, so "outside" is shown with system paths.)
        self.refused("/etc/passwd", "outside")
        self.refused("/usr/local/share/tax.pdf", "outside")
        self.refused(os.path.join(self.ws, "..", "..", "..", "..", "..", "..", "..", "usr", "share", "tax.pdf"), "outside")
        roots = self.att.roots(self.paths)
        self.assertIn(self.ws, roots)
        self.assertIn(os.path.realpath(tempfile.gettempdir()), roots)
        for never in (self.home, "/", "/dev", os.path.join(self.home, "Library", "Caches"), os.path.join(self.home, ".cache"),
                      os.path.join(self.home, "omni-uploads"), str(ROOT)):
            self.assertNotIn(never, roots)
        self.refused("invoice.pdf", "full path")
        self.refused("", "file path or an upload id")
        self.refused(self.invoice + "\x00.pdf", "file path or an upload id")

    def test_links_that_escape_are_refused(self):
        link = os.path.join(self.ws, "looks-fine.pdf")
        os.symlink("/etc/passwd", link)
        self.refused(link, "is a link")
        # A linked FOLDER inside the workspace that leads outside: the real path decides.
        os.symlink("/etc", os.path.join(self.ws, "docs"))
        self.refused(os.path.join(self.ws, "docs", "passwd"), "outside")
        self.refused(os.path.join(self.ws, "docs", "hosts.pdf"), "outside")
        # ...and one that leads into a credential store.
        self.put(os.path.join(self.home, ".ssh", "key.pdf"), PDF)
        os.symlink(os.path.join(self.home, ".ssh"), os.path.join(self.ws, "keys"))
        self.refused(os.path.join(self.ws, "keys", "key.pdf"), "credential or private file")
        # A link to a file INSIDE the workspace is still a link: attach the file itself.
        os.symlink(self.invoice, os.path.join(self.ws, "alias.pdf"))
        self.refused(os.path.join(self.ws, "alias.pdf"), "is a link")

    def test_folders_types_and_sizes(self):
        os.makedirs(os.path.join(self.ws, "folder.pdf"))
        self.refused(os.path.join(self.ws, "folder.pdf"), "not a regular file")
        self.refused(self.ws, "cannot be attached")
        self.refused(self.put(os.path.join(self.ws, "run.sh"), b"#!/bin/sh\n"), "cannot be attached")
        self.refused(self.put(os.path.join(self.ws, "page.html"), b"<html>"), "cannot be attached")
        self.refused(self.put(os.path.join(self.ws, "noext"), PDF), "cannot be attached")
        self.refused(self.put(os.path.join(self.ws, "empty.pdf"), b""), "is empty")
        self.refused(os.path.join(self.ws, "missing.pdf"), "does not exist")
        self.refused(self.invoice, "does not fit", budget=len(PDF) - 1)
        self.assertEqual(self.att.MAX_FILES, 5)
        self.assertEqual(self.att.MAX_TOTAL_BYTES, 18_000_000)

    def test_entries_and_ids(self):
        att = self.att
        up = "u_" + "a" * 22
        self.assertEqual(att.entries(None), [])
        self.assertEqual(att.entries(self.invoice), [self.invoice])
        for bad in ([1], [""], ["a"] * 6, [self.invoice, self.invoice], {"path": self.invoice}):
            with self.assertRaises(att.Refused):
                att.entries(bad)
        self.assertEqual(att.as_id(up), up)
        self.assertEqual(att.as_id("da_" + "b" * 22), "da_" + "b" * 22)
        # The saved path of an upload (what the app tells the agent) means the upload.
        self.put(os.path.join(self.home, "omni-uploads", up + ".pdf"), PDF)
        self.assertEqual(att.as_id(os.path.join(self.home, "omni-uploads", up + ".pdf")), up)
        self.assertEqual(att.as_id(os.path.join(self.ws, up + ".pdf")), "", "only in the upload folder")
        self.assertEqual(att.as_id(self.invoice), "")
        self.assertEqual(att.as_id(os.path.join(self.home, "omni-uploads", "other.pdf")), "")


class ProposeClientAttachmentTest(unittest.TestCase):
    """scripts/omni_propose.py: bytes go to Prism's hook once; the draft names the copy by id; nothing is sent."""

    def setUp(self):
        self.ws = os.path.realpath(tempfile.mkdtemp(prefix="email-att-ws-"))
        self.file = os.path.join(self.ws, "Invoice 12.pdf")
        Path(self.file).write_bytes(PDF)
        self.env = mock.patch.dict(os.environ, {"OMNI_SERVICE_TOKEN": "t" * 32, "OMNI_GATEWAY_URL": "http://127.0.0.1:8787",
                                                "OMNI_BRIDGE_WORKSPACE": self.ws})
        self.env.start()
        self.calls = []

    def tearDown(self):
        self.env.stop()
        shutil.rmtree(self.ws, ignore_errors=True)

    def transport(self, url, data, headers):
        self.calls.append((url, data, headers))
        if "/hooks/draft-attachments" in url:
            fact = {"id": "da_" + "S" * 22, "name": "Invoice 12.pdf", "mime": "application/pdf",
                    "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
            return 201, json.dumps(fact).encode()
        body = json.loads(data.decode("utf-8"))
        facts = [{"id": i, "name": "n.pdf", "mime": "application/pdf", "size": 1, "sha256": "0" * 64}
                 for i in body["payload"].get("attachments", [])]
        return 201, json.dumps({"id": "apr_1", "digest": "x", "status": "pending", "attachments": facts}).encode()

    def test_path_is_staged_then_named_by_id(self):
        import omni_propose
        up = "u_" + "a" * 22
        payload = {"to": ["dana@example.org"], "subject": "Invoice", "body": "Attached.", "attachments": [self.file, up]}
        res = omni_propose.propose("email", payload, transport=self.transport)
        self.assertIs(res["sent"], False)
        self.assertEqual(len(res["attachments"]), 2)
        (stage_url, stage_data, stage_headers), (url, data, _h) = self.calls
        self.assertEqual(stage_url, "http://127.0.0.1:8787/api/omni/hooks/draft-attachments?name=Invoice+12.pdf")
        self.assertEqual(stage_data, PDF, "the file's bytes, exactly, once")
        self.assertEqual(stage_headers["Authorization"], "Bearer " + "t" * 32)
        self.assertEqual(url, "http://127.0.0.1:8787/api/omni/hooks/propose")
        self.assertEqual(json.loads(data)["payload"]["attachments"], ["da_" + "S" * 22, up])
        self.assertEqual(payload["attachments"], [self.file, up], "the caller's payload is not rewritten")

    def test_refusals_post_nothing(self):
        import omni_propose
        base = {"to": ["dana@example.org"], "subject": "Invoice", "body": "Attached."}
        secret = os.path.join(self.ws, ".env")
        Path(secret).write_text("TOKEN=1\n")
        for bad in ([secret], ["/etc/passwd"], [self.ws], [self.file] * 2, [self.file] * 6, [str(ROOT / ".env")]):
            with self.assertRaises(omni_propose.ProposeError) as cm:
                omni_propose.propose("email", dict(base, attachments=bad), transport=self.transport)
            self.assertIn("Nothing was sent", str(cm.exception))
        with self.assertRaises(omni_propose.ProposeError):
            omni_propose.propose("tweet", {"text": "x", "attachments": [self.file]}, transport=self.transport)
        with self.assertRaises(omni_propose.ProposeError) as cm:
            omni_propose.propose("message", {"roomId": "iMessage;-;+15550100", "body": "hi", "attachments": [self.file]}, transport=self.transport)
        self.assertIn("only an email or an email reply can carry attachments", str(cm.exception))
        self.assertEqual(self.calls, [], "nothing reached the gateway")

    def test_gateway_that_drops_attachments_is_reported(self):
        import omni_propose

        def old_prism(url, data, headers):
            return 201, b'{"id":"apr_1","digest":"x","status":"pending"}'
        res = omni_propose.propose("email", {"to": ["a@b.co"], "subject": "S", "body": "b", "attachments": ["u_" + "a" * 22]},
                                   transport=old_prism)
        self.assertIn("may have been stored without them", res["warning"])
        self.assertNotIn("attachments", res)

    def test_cli_attach_flag(self):
        import omni_propose
        with mock.patch.object(omni_propose, "propose", return_value={"ok": True}) as p, \
                mock.patch("builtins.print"):
            self.assertEqual(omni_propose.main(["email", "--to", "a@b.co", "--subject", "S", "--body", "b",
                                                "--attach", self.file, "--attach", "u_" + "a" * 22]), 0)
        self.assertEqual(p.call_args[0][1]["attachments"], [self.file, "u_" + "a" * 22])


if __name__ == "__main__":
    unittest.main()
