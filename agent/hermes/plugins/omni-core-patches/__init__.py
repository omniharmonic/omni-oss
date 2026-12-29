"""omni-core-patches — Omni's fixes to Hermes core that must survive `hermes update`.

Why a plugin and not a patch file: `hermes update` resets the Hermes checkout, and
upstream moves fast enough that a saved `git diff` stops applying within weeks
(the wake fix below did: upstream reflowed `gateway/wake.py` between 2026-08-27 and
2026-11-12, and `git apply --check` of the saved patch fails on origin/main). A
plugin lives in ~/.hermes/plugins (a symlink into this repo), loads on every start,
and wraps behaviour instead of replacing source lines, so it keeps working across
cosmetic upstream rewrites.

Every patch reports one of these states in agent.log, so `grep omni-core-patches`
after an update tells you where you stand:

    APPLIED        — wrapped and active
    UPSTREAM-FIXED — upstream now does this itself; the patch stepped aside
                     (delete it from this file)
    CANNOT-APPLY   — the code it wraps changed shape; Hermes runs UNPATCHED
                     (rework the patch)
    SKIPPED        — not relevant in this process (e.g. CLI without the gateway)

PATCH 1 — wake idempotency (incident 2026-11-08, deleg_bc642936)
-----------------------------------------------------------------
`gateway.wake._self_post_chat_completion` POSTs a background-delegation result back
into the session as a chat turn, with a 600 s timeout and three retries. A wake turn
that outlasts the timeout is retried as a FRESH turn each time: up to six duplicate
"[ASYNC DELEGATION ... COMPLETE]" rows and "Duplicate notification" replies per
delegation. The API server already de-duplicates on `Idempotency-Key` (joins the
in-flight run, or returns the cached result) — the wake just never sends one.

The fix sends `Idempotency-Key: wake:<session>:<sha256(text)[:32]>` on that POST.
Same session + same text = one turn, however many times it is retried.

How, without copying upstream's function: the wrapper sets a context variable for
the duration of the wake call, and a wrapper on `aiohttp.ClientSession.post` adds
the header only when (a) that variable is set — i.e. we are inside a wake — and
(b) the URL is the chat-completions endpoint. Context variables follow the awaiting
task, so no other request in the process is touched. A header the caller already
set (upstream fixing this, or the old local source patch) wins.

Upstream PR: not yet opened (NousResearch/hermes-agent). When it merges, this patch
reports UPSTREAM-FIXED; then delete it.

PATCH 2 — default-model route (owner decision 2026-12-07)
----------------------------------------------------------
The Omni app's Settings → Default Model changes Hermes' default model EVERYWHERE
(Telegram, scheduled jobs, meetings, conversations without their own model). Hermes'
API server has no route for that (`/v1/capabilities` says `admin_config_rw: false`):
the default changes only through `/model … --global` in a chat, the dashboard server
or the command line. This patch adds, to the API server Prism already talks to:

    GET  /api/model/default                      → {"provider", "model"}
    POST /api/model/default {"provider","model"} → {"changed", "before", "after"}

POST runs the code `/model <id> --provider <slug> --global` runs:
`hermes_cli.model_switch.switch_model` (route, credentials, validation: whatever it
refuses is refused here, with its reason) and then `persist_model_selection` (ONE
atomic replace of config.yaml, the complete `model:` block). Nothing else is written,
no session is touched, and no restart is needed: Hermes reads its configuration for
every turn and job.

Who may call it: a request from this machine (loopback peer, no forwarding header)
that carries the API server's own key — the check every other /api route uses — on
the default profile. A listener with no key refuses. Agent turns cannot read that
key, and the omni-bridge guard refuses a command or code that names this path
(`self.hermes-model`).

How: `APIServerAdapter._http_route_table` is wrapped to append the two rows; nothing
in the checkout is edited. (Hermes' supported hook for native handlers,
`ctx.register_platform_handler`, does not reach this platform: the API server never
calls `_wire_plugin_handlers`, so a plugin is never handed its aiohttp application.
Source caafe538, 2026-11-19. If that changes, register the routes there instead.) Fails closed: if the table, the auth check, `switch_model`
or `persist_model_selection` no longer look the way this expects, the route is not
added (CANNOT-APPLY) and Prism shows the setting read-only. If upstream grows a
default-model route of its own it reports UPSTREAM-FIXED and steps aside (then point
Prism at upstream's route and delete this).

It loads when the gateway starts: a gateway restart is needed once after deploying.

LOAD RULE (incident 2026-12-07, PR 110)
---------------------------------------
`register()` runs during plugin discovery, which Hermes runs WHILE the main thread
is still importing `gateway.run` (10 s on the Mini), in a worker thread with a 10 s
limit. An `import gateway.run` in here waits for the main thread's import lock until
that limit: Hermes counts the plugin as failed, and the stall made omni-bridge define
`omni-full` before omni-meet had registered (seven tools missing from Omni's
toolset). So nothing reachable from `register()` may import `gateway.run`, or
anything that imports it. The route patch wraps using `gateway.platforms.api_server`
and `hermes_cli.model_switch` only (0.3 s and 0.03 s, neither imports `gateway.run`:
measured on the Mini's runtime). What it needs from `gateway.run` is looked up when a
request arrives, when the gateway is long since running; if that piece changed shape
the request answers 503 `route_unavailable`, writes nothing, and agent.log says
`default-model-route CANNOT-APPLY` once. `tests/test_core_patches_load.py` holds this.
"""

from __future__ import annotations

import asyncio
import contextvars
import functools
import hashlib
import inspect
import ipaddress
import logging
import re
import sys
import threading
from typing import Any, Callable

logger = logging.getLogger(__name__)

PATCH_ATTR = "__omni_core_patch__"
CHAT_COMPLETIONS_SUFFIX = "/v1/chat/completions"

_WAKE_KEY: contextvars.ContextVar[str | None] = contextvars.ContextVar(
    "omni_wake_idempotency_key", default=None)


def wake_idempotency_key(session_id: str, text: str) -> str:
    """Stable per (session, wake text). Must match the key the old source patch used,
    so a run started before this plugin loaded is still joined, not duplicated."""
    digest = hashlib.sha256(text.encode("utf-8")).hexdigest()[:32]
    return f"wake:{session_id}:{digest}"


def _has_idempotency_header(headers: Any) -> bool:
    try:
        return any(str(k).lower() == "idempotency-key" for k in headers)
    except TypeError:
        return False


def with_wake_header(url: Any, headers: Any, key: str | None) -> Any:
    """Headers to send. Unchanged unless we are inside a wake POSTing to chat completions
    and nobody set an Idempotency-Key already."""
    if not key or not str(url).rstrip("/").endswith(CHAT_COMPLETIONS_SUFFIX):
        return headers
    if headers is not None and _has_idempotency_header(headers):
        return headers
    merged = dict(headers or {})
    merged["Idempotency-Key"] = key
    return merged


def wrap_self_post(orig: Callable) -> Callable:
    @functools.wraps(orig)
    async def _self_post_chat_completion(adapter: Any, *args: Any, **kwargs: Any) -> Any:
        text = kwargs.get("text")
        session_id = kwargs.get("session_id")
        if not isinstance(text, str) or not isinstance(session_id, str):
            return await orig(adapter, *args, **kwargs)  # unknown call shape: hands off
        token = _WAKE_KEY.set(wake_idempotency_key(session_id, text))
        try:
            return await orig(adapter, *args, **kwargs)
        finally:
            _WAKE_KEY.reset(token)

    setattr(_self_post_chat_completion, PATCH_ATTR, True)
    return _self_post_chat_completion


def wrap_session_post(orig_post: Callable) -> Callable:
    @functools.wraps(orig_post)
    def post(self: Any, url: Any, *args: Any, **kwargs: Any) -> Any:
        key = _WAKE_KEY.get()
        if key:
            kwargs["headers"] = with_wake_header(url, kwargs.get("headers"), key)
        return orig_post(self, url, *args, **kwargs)

    setattr(post, PATCH_ATTR, True)
    return post


def wake_patch_state(func: Callable) -> str:
    """APPLIED-able, UPSTREAM-FIXED or CANNOT-APPLY, judged from the target's source."""
    try:
        src = inspect.getsource(func)
    except (OSError, TypeError):
        return "CANNOT-APPLY"
    if "Idempotency-Key" in src:
        return "UPSTREAM-FIXED"
    # We inject at the aiohttp POST; if the wake stopped using one, the shim would be
    # a silent no-op — say so rather than claim APPLIED.
    if "aiohttp" not in src or ".post(" not in src:
        return "CANNOT-APPLY"
    return "OK"


def apply_wake_patch(wake_module: Any, client_session_cls: Any) -> str:
    func = getattr(wake_module, "_self_post_chat_completion", None)
    if func is None or not inspect.iscoroutinefunction(func):
        return "CANNOT-APPLY"
    if getattr(func, PATCH_ATTR, False):
        return "APPLIED"  # already wrapped (plugin loaded twice in one process)
    state = wake_patch_state(func)
    if state != "OK":
        return state
    post = getattr(client_session_cls, "post", None)
    if post is None:
        return "CANNOT-APPLY"
    if not getattr(post, PATCH_ATTR, False):
        client_session_cls.post = wrap_session_post(post)
    wake_module._self_post_chat_completion = wrap_self_post(func)
    return "APPLIED"


def _patch_wake() -> str:
    try:
        import aiohttp
        from gateway import wake
    except Exception as exc:  # noqa: BLE001 — a CLI-only install may lack the gateway
        logger.info("omni-core-patches: wake-idempotency SKIPPED (%s)", exc)
        return "SKIPPED"
    return apply_wake_patch(wake, aiohttp.ClientSession)


# ── PATCH 2: default-model route ─────────────────────────────────────────────

DEFAULT_MODEL_PATH = "/api/model/default"
#: A provider slug / model id: one token, no whitespace, quotes or control characters.
MODEL_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,199}$")
_FORWARDED = ("Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Real-IP", "CF-Connecting-IP")
#: The keyword arguments this calls `switch_model` with. A signature without one = CANNOT-APPLY.
SWITCH_PARAMS = ("raw_input", "current_provider", "current_model", "current_base_url", "current_api_key",
                 "is_global", "explicit_provider", "user_providers", "custom_providers")
_default_model_lock = threading.Lock()


class RouteUnavailable(Exception):
    """A piece of Hermes this route needs at request time is not there or changed shape."""


_unavailable_logged = False


def _route_unavailable(exc: Exception) -> tuple[int, dict]:
    """503 for a request that cannot be served, and CANNOT-APPLY in the log, once."""
    global _unavailable_logged
    if not _unavailable_logged:
        _unavailable_logged = True
        logger.warning("omni-core-patches: default-model-route CANNOT-APPLY (%s); requests answer 503, nothing is written", exc)
    return _problem(503, "route_unavailable", "Hermes changed and this route no longer fits it (%s). Nothing was written." % exc)


def model_block(cfg: Any) -> dict | None:
    """`{"provider", "model"}` from a loaded config, or None when it names no default."""
    block = cfg.get("model") if isinstance(cfg, dict) else None
    if isinstance(block, str):
        block = {"default": block}
    if not isinstance(block, dict):
        return None
    model = block.get("default") or block.get("model")
    provider = block.get("provider")
    if not isinstance(model, str) or not model.strip():
        return None
    return {"provider": provider.strip() if isinstance(provider, str) else "", "model": model.strip()}


def _problem(status: int, code: str, message: str, **extra: Any) -> tuple[int, dict]:
    return status, {"error": {"message": message[:400], "type": "invalid_request_error", "code": code}, **extra}


def parse_default_model_body(body: Any) -> tuple[str, str] | None:
    """`(provider, model)` from exactly `{"provider": str, "model": str}`, else None."""
    if not isinstance(body, dict) or set(body) != {"provider", "model"}:
        return None
    provider, model = body["provider"], body["model"]
    if not isinstance(provider, str) or not isinstance(model, str):
        return None
    if not MODEL_ID.fullmatch(provider) or not MODEL_ID.fullmatch(model):
        return None
    return provider, model


def set_default_model(provider: str, model: str, *, load_config: Callable[[], Any], switch_model: Callable[..., Any],
                      persist: Callable[[Any], None], custom_providers: Callable[[dict], Any] = lambda cfg: None,
                      skew: Callable[[], Any] = lambda: None) -> tuple[int, dict]:
    """Make provider:model Hermes' default. Blocking (catalog lookups, a file write): call off the loop.

    One change at a time. Hermes' own pipeline decides: `switch_model` refusing = 409 with its
    reason, nothing written. Then one `persist` (Hermes' atomic write), and the configuration is
    read again: only a default it now names is reported as changed."""
    if not _default_model_lock.acquire(blocking=False):
        return _problem(409, "default_model_busy", "Another change of the default model is running.")
    try:
        cfg = load_config()
        if not isinstance(cfg, dict) or not cfg:
            return _problem(503, "config_unreadable", "Hermes' configuration could not be read.")
        before = model_block(cfg)
        target = {"provider": provider, "model": model}
        if before == target:
            return 200, {"changed": False, "before": before, "after": before}
        if skew():
            return _problem(503, "restart_required",
                            "Hermes was updated and its gateway has not been restarted; it refuses model switches until then.")
        block = cfg.get("model") if isinstance(cfg.get("model"), dict) else {}
        result = switch_model(
            raw_input=model, current_provider=str(block.get("provider") or "openrouter"),
            current_model=(before or {}).get("model", ""), current_base_url=str(block.get("base_url") or ""),
            current_api_key="", is_global=True, explicit_provider=provider,
            user_providers=cfg.get("providers"), custom_providers=custom_providers(cfg))
        if not getattr(result, "success", False):
            return _problem(409, "model_switch_refused", str(getattr(result, "error_message", "") or "Hermes refused this model."),
                            before=before)
        got = {"provider": str(getattr(result, "target_provider", "") or ""), "model": str(getattr(result, "new_model", "") or "")}
        if got != target:
            # An alias or a normalised id: the caller asked for one thing and would get another.
            return _problem(409, "model_resolved_differently",
                            "Hermes resolves this to %s:%s; ask for that instead." % (got["provider"], got["model"]), before=before)
        try:
            persist(result)
        except Exception as exc:  # noqa: BLE001 — Hermes' writer raises many types; the file is unchanged
            logger.warning("omni-core-patches: default model write failed (%s)", type(exc).__name__)
            return _problem(500, "config_not_updated", "Hermes could not write its configuration (%s)." % type(exc).__name__,
                            before=before)
        after = model_block(load_config())
        if after != target:
            logger.error("omni-core-patches: default model written as %s but Hermes reads %s", target, after)
            return _problem(500, "default_model_not_applied", "Hermes wrote the change but does not read it back.",
                            before=before, after=after)
        logger.warning("omni-core-patches: default model %s:%s → %s:%s",
                       (before or {}).get("provider", "?"), (before or {}).get("model", "none"), provider, model)
        out: dict = {"changed": True, "before": before, "after": after}
        warning = getattr(result, "warning_message", "")
        if isinstance(warning, str) and warning.strip():
            out["warning"] = warning.strip()[:400]
        return 200, out
    except Exception as exc:  # noqa: BLE001 — never a traceback to the caller
        logger.exception("omni-core-patches: default model change failed")
        return _problem(500, "default_model_failed", "The change failed inside Hermes (%s)." % type(exc).__name__)
    finally:
        _default_model_lock.release()


def route_refusal(adapter: Any, request: Any) -> tuple[int, dict] | Any | None:
    """None when this request may use the route. Otherwise `(status, body)`, or the API server's
    own 401 response. Order: where it comes from, which profile, that a key exists, the key."""
    try:
        local = ipaddress.ip_address(getattr(request, "remote", None) or "").is_loopback
    except ValueError:
        local = False
    if not local or any(request.headers.get(h) for h in _FORWARDED):
        return _problem(403, "loopback_only", "This route answers only requests made on this machine.")
    if request.match_info.get("profile"):
        return _problem(404, "not_found", "Not available for a named profile.")
    if not adapter._expected_api_key():
        return _problem(503, "api_key_required", "The API server has no key; this route stays off.")
    return adapter._check_auth(request)


def make_default_model_handlers(api: Any, deps: Callable[[], dict]) -> tuple[Callable, Callable]:
    """`(get, post)` coroutine functions taking `(adapter, request)`. `deps()` builds the keyword
    arguments for `set_default_model` at call time (late imports: Hermes' own functions)."""
    web = api.web

    def answer(status_body: tuple[int, dict]) -> Any:
        return web.json_response(status_body[1], status=status_body[0])

    async def get(adapter: Any, request: Any) -> Any:
        refused = route_refusal(adapter, request)
        if refused is not None:
            return answer(refused) if isinstance(refused, tuple) else refused
        try:
            # deps() inside the worker thread too: it may import, and must never hold up the loop.
            current = model_block(await asyncio.to_thread(lambda: deps()["load_config"]()))
        except RouteUnavailable as exc:
            return answer(_route_unavailable(exc))
        if current is None:
            return answer(_problem(404, "no_default_model", "Hermes names no default model."))
        return web.json_response(current)

    async def post(adapter: Any, request: Any) -> Any:
        refused = route_refusal(adapter, request)
        if refused is not None:
            return answer(refused) if isinstance(refused, tuple) else refused
        try:
            body = await request.json()
        except Exception:  # noqa: BLE001 — any unreadable body
            body = None
        choice = parse_default_model_body(body)
        if choice is None:
            return answer(_problem(400, "invalid_body", 'Send exactly {"provider": "<slug>", "model": "<id>"}.'))
        try:
            return answer(await asyncio.to_thread(lambda: set_default_model(choice[0], choice[1], **deps())))
        except RouteUnavailable as exc:
            return answer(_route_unavailable(exc))

    return get, post


def wrap_route_table(orig: Callable, get: Callable, post: Callable) -> Callable:
    @functools.wraps(orig)
    def _http_route_table(self: Any) -> list:
        routes = list(orig(self))
        if any(len(r) > 1 and r[1] == DEFAULT_MODEL_PATH for r in routes):
            return routes  # upstream has one now: theirs wins

        async def default_model_get(request: Any) -> Any:
            return await get(self, request)

        async def default_model_post(request: Any) -> Any:
            return await post(self, request)

        routes.append(("GET", DEFAULT_MODEL_PATH, default_model_get))
        routes.append(("POST", DEFAULT_MODEL_PATH, default_model_post))
        return routes

    setattr(_http_route_table, PATCH_ATTR, True)
    return _http_route_table


def _has_params(func: Any, names: tuple[str, ...]) -> bool:
    try:
        params = inspect.signature(func).parameters
    except (TypeError, ValueError):
        return False
    return all(n in params for n in names)


def default_model_route_state(api: Any, model_switch: Any) -> str:
    """OK, APPLIED, UPSTREAM-FIXED or CANNOT-APPLY, judged from the code this builds on that can be
    looked at during plugin discovery. `gateway.run` cannot (see LOAD RULE): its piece is checked
    by `_hermes_default_model_deps` on each request."""
    cls = getattr(api, "APIServerAdapter", None)
    table = getattr(cls, "_http_route_table", None)
    if cls is None or not callable(table) or getattr(api, "web", None) is None:
        return "CANNOT-APPLY"
    if getattr(table, PATCH_ATTR, False):
        return "APPLIED"
    try:
        src = inspect.getsource(table)
    except (OSError, TypeError):
        return "CANNOT-APPLY"
    if DEFAULT_MODEL_PATH in src or '"/api/model/set"' in src:
        return "UPSTREAM-FIXED"
    # The table this appends to: rows of (method, path, handler), with the model inventory in it.
    if '"/api/model/options"' not in src:
        return "CANNOT-APPLY"
    if not all(callable(getattr(cls, name, None)) for name in ("_check_auth", "_expected_api_key")):
        return "CANNOT-APPLY"
    if not _has_params(getattr(model_switch, "switch_model", None), SWITCH_PARAMS):
        return "CANNOT-APPLY"
    if not _has_params(getattr(model_switch, "persist_model_selection", None), ("result", "config_path")):
        return "CANNOT-APPLY"
    fields = getattr(getattr(model_switch, "ModelSwitchResult", None), "__dataclass_fields__", {})
    if not all(f in fields for f in ("success", "new_model", "target_provider", "error_message")):
        return "CANNOT-APPLY"
    return "OK"


def apply_default_model_route(api: Any, model_switch: Any, deps: Callable[[], dict]) -> str:
    state = default_model_route_state(api, model_switch)
    if state != "OK":
        return state
    get, post = make_default_model_handlers(api, deps)
    api.APIServerAdapter._http_route_table = wrap_route_table(api.APIServerAdapter._http_route_table, get, post)
    return "APPLIED"


def _hermes_default_model_deps() -> dict:
    """Hermes' own functions, bound for one request (the gateway's home at call time). Called at
    REQUEST time only, off the event loop: the gateway is running, so `gateway.run` is loaded (the
    import below is then a dictionary lookup). Raises RouteUnavailable when it is not what this expects."""
    gateway_run = sys.modules.get("gateway.run")
    if gateway_run is None:
        try:
            import importlib
            gateway_run = importlib.import_module("gateway.run")
        except Exception as exc:  # noqa: BLE001
            raise RouteUnavailable("gateway.run cannot be imported: %s" % type(exc).__name__) from None
    if not callable(getattr(gateway_run, "_load_gateway_config", None)):
        raise RouteUnavailable("gateway.run has no _load_gateway_config")
    from hermes_cli import model_switch

    home = getattr(gateway_run, "_gateway_config_home", None)
    config_path = (home() / "config.yaml") if callable(home) else None

    def custom_providers(cfg: dict) -> Any:
        try:
            from hermes_cli.config import get_compatible_custom_providers
            return get_compatible_custom_providers(cfg)
        except Exception:  # noqa: BLE001 — as the gateway's /model does
            return cfg.get("custom_providers")

    def skew() -> Any:
        try:
            from gateway.code_skew import detect_code_skew
        except Exception:  # noqa: BLE001 — a Hermes without the check
            return None
        return detect_code_skew()

    return {
        "load_config": lambda: gateway_run._load_gateway_config(config_path) if config_path else gateway_run._load_gateway_config(),
        "switch_model": model_switch.switch_model,
        "persist": lambda result: model_switch.persist_model_selection(result, config_path),
        "custom_providers": custom_providers,
        "skew": skew,
    }


def _patch_default_model_route() -> str:
    # NEVER `gateway.run` here, nor a module that imports it (LOAD RULE in the module docstring).
    try:
        from gateway.platforms import api_server
        from hermes_cli import model_switch
    except Exception as exc:  # noqa: BLE001 — a CLI-only install may lack the gateway
        logger.info("omni-core-patches: default-model-route SKIPPED (%s)", exc)
        return "SKIPPED"
    return apply_default_model_route(api_server, model_switch, _hermes_default_model_deps)


PATCHES: dict[str, Callable[[], str]] = {
    "wake-idempotency": _patch_wake,
    "default-model-route": _patch_default_model_route,
}


def register(ctx):  # noqa: ARG001 — patches need no ctx surface
    for name, apply in PATCHES.items():
        try:
            state = apply()
        except Exception:  # noqa: BLE001 — fail open, loudly
            logger.exception("omni-core-patches: %s CANNOT-APPLY (error)", name)
            continue
        log = logger.warning if state in ("CANNOT-APPLY", "UPSTREAM-FIXED") else logger.info
        log("omni-core-patches: %s %s", name, state)
