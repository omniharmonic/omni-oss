"""omni-core-patches must load fast and must not import `gateway.run` (incident 2026-12-07).

Hermes discovers plugins WHILE its main thread is importing `gateway.run`, and runs each plugin's
`register()` in a worker thread with a 10 s limit. PR 110's route patch did `from gateway import
run` inside `register()`: the worker waited on the main thread's import lock until the limit,
Hermes counted the plugin as failed, and the stall made omni-bridge define `omni-full` before
omni-meet had registered (Omni lost the seven `omni_meet_*` tools).

Here: a stand-in Hermes on disk whose `gateway/run.py` blocks while it is imported, a thread that
is in the middle of importing it (the main thread's part), and `register()` in a second thread
(the worker's part). It must return in well under a second, apply both patches, and leave
`gateway.run` alone. Then: what the route does at REQUEST time when `gateway.run` is not what it
expects (503, nothing written, CANNOT-APPLY logged once).

    python3 -m unittest tests.test_core_patches_load -v
"""

from __future__ import annotations

import ast
import importlib
import importlib.util
import logging
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

try:
    import aiohttp  # noqa: F401
    from aiohttp.test_utils import TestClient, TestServer
except ImportError:  # pragma: no cover
    aiohttp = None

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / "hermes/plugins/omni-core-patches/__init__.py"
KEY = "api-server-test-key-0123456789"


def load_plugin(name: str):
    spec = importlib.util.spec_from_file_location(name, PLUGIN)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


FILES = {
    "gateway/__init__.py": "",
    # The module Hermes' main thread is still importing during plugin discovery.
    "gateway/run.py": (
        "import omni_test_gate\n"
        "omni_test_gate.started.set()\n"
        "omni_test_gate.release.wait(30)\n"
        "def _load_gateway_config(config_path=None):\n"
        "    return omni_test_gate.config\n"
    ),
    "gateway/wake.py": (
        "async def _self_post_chat_completion(adapter, *, text, session_id):\n"
        "    import aiohttp\n"
        "    async with aiohttp.ClientSession() as http:\n"
        "        async with http.post('http://127.0.0.1:1/v1/chat/completions', json={}, headers={}) as resp:\n"
        "            await resp.read()\n"
    ),
    "gateway/platforms/__init__.py": "",
    "gateway/platforms/api_server.py": (
        "from aiohttp import web\n"
        "class APIServerAdapter:\n"
        "    def __init__(self, key):\n"
        "        self._api_key = key\n"
        "    def _expected_api_key(self):\n"
        "        return self._api_key\n"
        "    def _check_auth(self, request):\n"
        "        if request.headers.get('Authorization', '') == 'Bearer ' + self._api_key:\n"
        "            return None\n"
        "        return web.json_response({'error': {'code': 'invalid_api_key'}}, status=401)\n"
        "    async def _handle_model_options(self, request):\n"
        "        return web.json_response({})\n"
        "    def _http_route_table(self):\n"
        "        return [(\"GET\", \"/api/model/options\", self._handle_model_options)]\n"
        "    def app(self):\n"
        "        app = web.Application()\n"
        "        for method, path, handler in self._http_route_table():\n"
        "            app.router.add_route(method, path, handler)\n"
        "        return app\n"
    ),
    "hermes_cli/__init__.py": "",
    "hermes_cli/model_switch.py": (
        "import dataclasses\n"
        "import omni_test_gate\n"
        "@dataclasses.dataclass\n"
        "class ModelSwitchResult:\n"
        "    success: bool\n"
        "    new_model: str = ''\n"
        "    target_provider: str = ''\n"
        "    error_message: str = ''\n"
        "def switch_model(raw_input, current_provider, current_model, current_base_url='', current_api_key='',\n"
        "                 is_global=False, explicit_provider='', user_providers=None, custom_providers=None):\n"
        "    return ModelSwitchResult(True, new_model=raw_input, target_provider=explicit_provider)\n"
        "def persist_model_selection(result, config_path=None):\n"
        "    omni_test_gate.writes.append((result.target_provider, result.new_model))\n"
        "    omni_test_gate.config = {'model': {'provider': result.target_provider, 'default': result.new_model}}\n"
    ),
}


class StandInHermes(unittest.TestCase):
    """A Hermes tree on disk, first on sys.path, with this process's own `gateway*` / `hermes_cli*`
    modules set aside for the test."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        for rel, src in FILES.items():
            path = self.tmp / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(src)
        self.gate = types.ModuleType("omni_test_gate")
        self.gate.started = threading.Event()
        self.gate.release = threading.Event()
        self.gate.writes = []
        self.gate.config = {"model": {"provider": "openai-codex", "default": "gpt-6.2-sol"}}
        saved = {k: v for k, v in sys.modules.items()
                 if k == "gateway" or k.startswith("gateway.") or k == "hermes_cli" or k.startswith("hermes_cli.")}
        for k in saved:
            del sys.modules[k]
        sys.modules["omni_test_gate"] = self.gate
        sys.path.insert(0, str(self.tmp))
        importlib.invalidate_caches()

        def restore():
            self.gate.release.set()
            sys.path.remove(str(self.tmp))
            for k in [k for k in sys.modules if k == "gateway" or k.startswith("gateway.")
                      or k == "hermes_cli" or k.startswith("hermes_cli.") or k == "omni_test_gate"]:
                del sys.modules[k]
            sys.modules.update(saved)
        self.addCleanup(restore)
        self.cp = load_plugin("omni_core_patches_load_%d" % id(self))


@unittest.skipIf(aiohttp is None, "aiohttp not installed")
class RegisterDuringGatewayImport(StandInHermes):
    def test_register_returns_at_once_while_gateway_run_is_mid_import_and_never_imports_it(self):
        import aiohttp as real_aiohttp
        # The wake patch wraps aiohttp.ClientSession.post: put the real one back afterwards.
        self.addCleanup(setattr, real_aiohttp.ClientSession, "post", real_aiohttp.ClientSession.post)

        # Hermes' main thread: in the middle of `import gateway.run`, holding that module's import lock.
        main = threading.Thread(target=lambda: importlib.import_module("gateway.run"), daemon=True)
        main.start()
        self.assertTrue(self.gate.started.wait(5), "the stand-in gateway.run never started importing")
        self.assertIn("gateway.run", sys.modules)  # present but NOT finished: an import of it now blocks
        self.assertFalse(hasattr(sys.modules["gateway.run"], "_load_gateway_config"))

        # Hermes' plugin loader: register() in a worker thread, with a time limit.
        records: list[logging.LogRecord] = []
        handler = logging.Handler()
        handler.emit = records.append
        self.cp.logger.addHandler(handler)
        self.cp.logger.setLevel(logging.INFO)
        self.addCleanup(self.cp.logger.removeHandler, handler)
        done = threading.Event()
        errors: list[BaseException] = []

        def worker():
            try:
                self.cp.register(None)
            except BaseException as exc:  # noqa: BLE001
                errors.append(exc)
            done.set()

        start = time.monotonic()
        threading.Thread(target=worker, daemon=True).start()
        finished = done.wait(1.0)
        took = time.monotonic() - start
        self.assertTrue(finished, "register() did not return within 1 s while gateway.run was being imported: "
                                  "it waits on that import (Hermes gives a plugin 10 s, then counts it as failed)")
        self.assertLess(took, 1.0)
        self.assertEqual(errors, [])
        self.assertFalse(self.gate.release.is_set(), "the test released gateway.run before register() returned")

        said = [r.getMessage() for r in records]
        self.assertIn("omni-core-patches: wake-idempotency APPLIED", said)
        self.assertIn("omni-core-patches: default-model-route APPLIED", said)
        wake = sys.modules["gateway.wake"]
        self.assertTrue(getattr(wake._self_post_chat_completion, self.cp.PATCH_ATTR, False))
        api = sys.modules["gateway.platforms.api_server"]
        rows = [(m, p) for m, p, _ in api.APIServerAdapter(KEY)._http_route_table()]
        self.assertIn(("POST", "/api/model/default"), rows)

        # gateway.run is still exactly as the main thread left it: half imported, untouched.
        self.assertFalse(hasattr(sys.modules["gateway.run"], "_load_gateway_config"))
        self.gate.release.set()
        main.join(5)
        self.assertTrue(callable(sys.modules["gateway.run"]._load_gateway_config))

    def test_register_does_not_import_gateway_run_when_nobody_has(self):
        import aiohttp as real_aiohttp
        self.addCleanup(setattr, real_aiohttp.ClientSession, "post", real_aiohttp.ClientSession.post)
        # An import of gateway.run from here would sit in the stand-in's wait: the limit catches it.
        done = threading.Event()
        threading.Thread(target=lambda: (self.cp.register(None), done.set()), daemon=True).start()
        self.assertTrue(done.wait(1.0), "register() imported gateway.run")
        self.assertNotIn("gateway.run", sys.modules)

    def test_register_survives_a_gateway_run_that_cannot_be_imported(self):
        import aiohttp as real_aiohttp
        self.addCleanup(setattr, real_aiohttp.ClientSession, "post", real_aiohttp.ClientSession.post)
        (self.tmp / "gateway/run.py").write_text("raise RuntimeError('gateway.run must not be imported at load')\n")
        with self.assertLogs(self.cp.logger, level="INFO") as logs:
            self.cp.register(None)
        self.assertIn("default-model-route APPLIED", "\n".join(logs.output))
        self.assertNotIn("gateway.run", sys.modules)


class SourceRule(unittest.TestCase):
    """The rule, read from the source: `gateway.run` is named in ONE function, the request-time one."""

    def test_only_the_request_time_function_reaches_for_gateway_run(self):
        tree = ast.parse(PLUGIN.read_text())
        where: set[str] = set()

        def visit(node, func):
            for child in ast.iter_child_nodes(node):
                name = child.name if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)) else func
                if isinstance(child, ast.ImportFrom) and ((child.module == "gateway" and any(a.name == "run" for a in child.names))
                                                          or (child.module or "").startswith("gateway.run")):
                    where.add(func or "<module>")
                if isinstance(child, ast.Import) and any(a.name.startswith("gateway.run") for a in child.names):
                    where.add(func or "<module>")
                if isinstance(child, ast.Constant) and child.value == "gateway.run":
                    where.add(func or "<module>")
                visit(child, name)

        visit(tree, None)
        self.assertEqual(where, {"_hermes_default_model_deps"})
        # … and register()'s patches do not call it: it is only handed over, to be called per request.
        src = PLUGIN.read_text()
        self.assertEqual(src.count("_hermes_default_model_deps()"), 1, "called somewhere besides its own definition")


@unittest.skipIf(aiohttp is None, "aiohttp not installed")
class AtRequestTime(StandInHermes, unittest.IsolatedAsyncioTestCase):
    """The piece of `gateway.run` the route needs is checked when a request arrives."""

    AUTH = {"Authorization": "Bearer " + KEY}

    async def serve(self):
        import aiohttp as real_aiohttp
        self.addCleanup(setattr, real_aiohttp.ClientSession, "post", real_aiohttp.ClientSession.post)
        self.cp.register(None)
        api = sys.modules["gateway.platforms.api_server"]
        client = TestClient(TestServer(api.APIServerAdapter(KEY).app()))
        await client.start_server()
        self.addAsyncCleanup(client.close)
        return client

    async def test_with_the_gateway_running_the_route_reads_and_writes_through_gateway_run(self):
        self.gate.release.set()  # the gateway finished starting long ago
        client = await self.serve()
        self.assertNotIn("gateway.run", sys.modules)
        r = await client.get("/api/model/default", headers=self.AUTH)
        self.assertEqual((r.status, await r.json()), (200, {"provider": "openai-codex", "model": "gpt-6.2-sol"}))
        r = await client.post("/api/model/default", headers=self.AUTH, json={"provider": "anthropic", "model": "claude-opus-4-8"})
        body = await r.json()
        self.assertEqual((r.status, body["changed"], body["after"]), (200, True, {"provider": "anthropic", "model": "claude-opus-4-8"}))
        self.assertEqual(self.gate.writes, [("anthropic", "claude-opus-4-8")])

    async def test_a_gateway_run_that_changed_shape_answers_503_writes_nothing_and_says_so_once(self):
        client = await self.serve()
        sys.modules["gateway.run"] = types.ModuleType("gateway.run")  # no _load_gateway_config any more
        with self.assertLogs(self.cp.logger, level="WARNING") as logs:
            r = await client.post("/api/model/default", headers=self.AUTH, json={"provider": "anthropic", "model": "claude-opus-4-8"})
            body = await r.json()
            self.assertEqual((r.status, body["error"]["code"]), (503, "route_unavailable"))
            self.assertIn("Nothing was written", body["error"]["message"])
            r = await client.get("/api/model/default", headers=self.AUTH)
            self.assertEqual(r.status, 503)
            r = await client.post("/api/model/default", headers=self.AUTH, json={"provider": "anthropic", "model": "claude-opus-4-8"})
            self.assertEqual(r.status, 503)
        self.assertEqual(self.gate.writes, [])
        self.assertEqual(sum("default-model-route CANNOT-APPLY" in line for line in logs.output), 1)
        # The key is still checked first: an unauthenticated caller learns nothing about the state.
        self.assertEqual((await client.get("/api/model/default")).status, 401)

    async def test_a_gateway_run_that_cannot_be_imported_answers_503(self):
        (self.tmp / "gateway/run.py").write_text("raise RuntimeError('boom')\n")
        client = await self.serve()
        with patch.object(self.cp.logger, "warning"):
            r = await client.post("/api/model/default", headers=self.AUTH, json={"provider": "anthropic", "model": "claude-opus-4-8"})
        self.assertEqual((r.status, (await r.json())["error"]["code"]), (503, "route_unavailable"))
        self.assertEqual(self.gate.writes, [])


if __name__ == "__main__":
    unittest.main()
