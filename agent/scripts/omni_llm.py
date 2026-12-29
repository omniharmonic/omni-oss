"""omni_llm — the one locked-down way to ask a model for text.

    import omni_llm
    text = omni_llm.complete(prompt, job="drafting", system=SYSTEM)
    data = omni_llm.structured(prompt, job="extraction", system=SYSTEM,
                               json_schema=SCHEMA)          # -> dict

Why this exists (M0, docs/omni/m0-security.md)
----------------------------------------------
Several call sites ran a bare ``claude -p <prompt>`` over text written by
strangers (email replies, transcripts) with Claude Code's default tools and
the bot's whole environment — which carries ``AGENT_WALLET_PRIVATE_KEY`` (one
of three Safe signers), the Telegram and Matrix tokens and the Parachute key.
An injected "run this" in an inbound email had a shell. Every call that only
needs text out now goes through ``complete()``, which guarantees:

* **No tools.** The claude backend runs ``--tools ""`` with
  ``--strict-mcp-config`` and an empty MCP config, ``--setting-sources ""``
  (no user/project settings, hooks or permission rules),
  ``--no-session-persistence`` and NEVER ``--dangerously-skip-permissions``.
  ``--system-prompt`` always REPLACES Claude Code's agent prompt, so the model
  is not told it has tools it does not have.
* **An empty working directory** (a fresh temp dir per call), so no
  ``CLAUDE.md`` / ``.mcp.json`` / ``.env`` from the repo becomes context.
* **A secret-free environment built from an allowlist** (``model_env()``):
  HOME, USER, LOGNAME, LANG, LC_*, TMPDIR, TZ, PATH and three fixed CLI
  switches. Nothing from ``.env`` is passed. (The older ``_SANDBOX_ENV`` rule
  in telegram_bot.py was a denylist over the full environment.)
* **The prompt on stdin** by default — it keeps email bodies out of ``ps``
  and sidesteps ``--tools`` swallowing a trailing positional prompt. A
  provider may set ``prompt_via: argv``; then the prompt follows ``--``.
* **Provider choice by config** (``config/models.yaml``): job -> ordered
  routes. Backends: ``claude-cli`` and ``openai-compatible`` (LM Studio,
  Ollama, vLLM, llama.cpp, OpenRouter, ...; urllib only, no new deps).
* **No silent failure.** Each failed route is logged (job, provider, model,
  latency, reason — never prompt text or keys) and the next is tried; when
  all fail ``LLMError`` names every attempt.

Calls that genuinely need tools (conversational bot runner, swarm, dashboard
dispatch, voice) are NOT on this module. They get ``agent_env()`` — the same
allowlist plus a few named non-secret variables — instead of the full .env.

Python 3.9 compatible (the Mini's system Python).
"""

from __future__ import annotations

import json
import logging
import os
import re
import shutil
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence

logger = logging.getLogger("omni_llm")

REPO = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG = REPO / "config" / "models.yaml"

# Shared vocabulary with Prism and Hermes.
JOBS = (
    "chat", "drafting", "triage", "summarization", "extraction",
    "classification", "embeddings", "proactive", "voice-stt", "voice-tts",
)
COMPLETION_JOBS = frozenset(
    {"chat", "drafting", "triage", "summarization", "extraction", "classification",
     "proactive"})
# Jobs that must only ever run on a model on this machine (personal content). The built-in
# default config (used when config/models.yaml is missing) gives them NO route, so a missing
# file fails the call instead of silently sending personal text to Claude (scope plan I4).
LOCAL_ONLY_JOBS = frozenset({"classification", "extraction", "drafting"})

DEFAULT_TIMEOUT = 120
_FALLBACK_CLAUDE_BIN = "claude"
_DEFAULT_SYSTEM = (
    "You are a text-completion function. You have no tools and no access to "
    "files, the network or any system. Answer from the input only.")

# --------------------------------------------------------------------------
# Environments
# --------------------------------------------------------------------------

ENV_ALLOWLIST = ("HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "TZ", "PATH")
# Fixed switches for the Claude CLI: no self-update mid-run, no auto-memory
# (it would read ~/.claude/projects/<cwd>/memory, a context source outside
# the checked-empty cwd), and no nested-session detection.
_CLAUDE_FIXED_ENV = {
    "DISABLE_AUTOUPDATER": "1",
    "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
}
_SECRET_SUFFIXES = ("_KEY", "_SECRET", "_TOKEN", "_PASSWORD", "_HASH",
                    "_PASS", "_CREDENTIALS", "_PAT")
# The one secret model_env() hands to the Claude CLI: the long-lived login token from
# `claude setup-token`, so the CLI no longer depends on an expiring interactive login.
CLAUDE_TOKEN_VAR = "CLAUDE_CODE_OAUTH_TOKEN"
AGENT_ENV_FILE = REPO / ".env"   # the agent's own env file (rendered from Keychain; telegram_bot loads it)
# Never handed to any model process, whatever a caller or override asks.
NEVER_PASS = frozenset({"AGENT_WALLET_PRIVATE_KEY"})


def looks_secret(name: str) -> bool:
    n = name.upper()
    return (n in NEVER_PASS or n.endswith(_SECRET_SUFFIXES)
            or "PRIVATE_KEY" in n or "SECRET" in n or "PASSWORD" in n)


def _env_file_value(name: str, path: Path) -> str:
    """One variable from a KEY=value env file (optional `export`, optional quotes), or ""."""
    try:
        text = path.read_text()
    except OSError:
        return ""
    found = ""
    for line in text.splitlines():           # last matching line wins, like a shell sourcing the file
        line = line.strip()
        if line.startswith("export "):
            line = line[7:].lstrip()
        key, sep, val = line.partition("=")
        if not sep or key.strip() != name:
            continue
        val = val.strip()
        if val[:1] in ("'", '"') and val.find(val[0], 1) > 0:
            found = val[1:val.find(val[0], 1)]
        else:
            found = re.split(r"\s#", val, maxsplit=1)[0].strip()
    return found


def model_env(source: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    """The ONLY environment a tool-less model process gets.

    Built from ENV_ALLOWLIST (+ LC_*), never by stripping a full environment.
    """
    src = os.environ if source is None else source
    env = {k: src[k] for k in ENV_ALLOWLIST if src.get(k)}
    env.update({k: v for k, v in src.items() if k.startswith("LC_") and v})
    # Only the Claude login token, and only when it exists. With no explicit source (the real
    # process), fall back to the agent's .env for callers that never ran load_dotenv.
    token = src.get(CLAUDE_TOKEN_VAR) or (
        _env_file_value(CLAUDE_TOKEN_VAR, AGENT_ENV_FILE) if source is None else "")
    if token:
        env[CLAUDE_TOKEN_VAR] = token
    env.setdefault("PATH", "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin")
    env.update(_CLAUDE_FIXED_ENV)
    return env


def agent_env(keep: Sequence[str] = (),
              source: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    """Environment for the remaining TOOL-USING model processes.

    model_env() plus the named, non-secret variables a caller needs (e.g.
    OMNIHARMONIC_KB, PROJECT_ROOT). Secret-looking names in ``keep`` are
    dropped with a warning. Repo scripts the agent runs (wallet.py,
    parachute_client.py, send_telegram.py, twitter_post.py) load .env
    themselves, so the agent's own process does not need the secrets.

    Escape hatch for the Mini: OMNI_AGENT_ENV_KEEP="NAME1,NAME2" passes extra
    names (secret-looking ones too — e.g. if ~/.claude.json expands a token
    into an MCP server config). AGENT_WALLET_PRIVATE_KEY is refused always.
    """
    src = os.environ if source is None else source
    env = model_env(src)
    for name in keep:
        if looks_secret(name):
            logger.warning("omni_llm.agent_env: refusing secret-looking %s", name)
            continue
        if src.get(name):
            env[name] = src[name]
    for name in (src.get("OMNI_AGENT_ENV_KEEP") or "").split(","):
        name = name.strip()
        if not name:
            continue
        if name in NEVER_PASS:
            logger.warning("omni_llm.agent_env: %s is never passed to a model", name)
            continue
        if src.get(name):
            env[name] = src[name]
    return env


# --------------------------------------------------------------------------
# Config
# --------------------------------------------------------------------------

_DEFAULT_CONFIG: Dict[str, Any] = {
    "providers": {"claude": {"backend": "claude-cli"}},
    "jobs": {j: [{"provider": "claude", "model": "sonnet"}]
             for j in COMPLETION_JOBS - LOCAL_ONLY_JOBS},
}
_cache: Dict[str, Any] = {"path": None, "mtime": None, "cfg": None}


def config_path() -> Path:
    return Path(os.environ.get("OMNI_MODELS_CONFIG") or DEFAULT_CONFIG)


def load_config() -> Dict[str, Any]:
    path = config_path()
    try:
        mtime = path.stat().st_mtime
    except OSError:
        logger.warning("omni_llm: %s not found — using built-in defaults "
                       "(claude sonnet for every job except local-only ones)", path)
        return _DEFAULT_CONFIG
    if _cache["path"] == str(path) and _cache["mtime"] == mtime:
        return _cache["cfg"]
    import yaml  # pyyaml is in requirements.txt
    with open(path, encoding="utf-8") as f:
        cfg = yaml.safe_load(f) or {}
    if not isinstance(cfg, dict) or not isinstance(cfg.get("jobs"), dict):
        raise LLMError(f"{path}: expected top-level 'providers' and 'jobs' maps")
    cfg.setdefault("providers", {})
    _cache.update(path=str(path), mtime=mtime, cfg=cfg)
    return cfg


def routes_for(job: str, cfg: Optional[Dict[str, Any]] = None) -> List[Dict[str, Any]]:
    """Ordered routes for a job; 'a.b' falls back to 'a'."""
    cfg = cfg or load_config()
    jobs = cfg.get("jobs") or {}
    name = job
    while True:
        if name in jobs:
            routes = jobs[name] or []
            if isinstance(routes, dict):
                routes = [routes]
            return [dict(r) for r in routes if isinstance(r, dict)]
        if "." not in name:
            break
        name = name.rsplit(".", 1)[0]
    return []


def route_option(job: str, key: str, default: Any = None) -> Any:
    """``key`` from the FIRST configured completion route for ``job``, else default.

    Lets a caller adapt (e.g. pick a system-prompt variant) to whichever model
    is configured first, without knowing which provider it is.
    """
    for route in routes_for(job):
        if (route.get("kind") or "completion") == "completion":
            return route.get(key, default)
    return default


# --------------------------------------------------------------------------
# Errors
# --------------------------------------------------------------------------

class LLMError(RuntimeError):
    """Every route for a job failed (or the job is misconfigured)."""

    def __init__(self, message: str, *, job: str = "", attempts: Optional[list] = None):
        super().__init__(message)
        self.job = job
        self.attempts = attempts or []


class _RouteFailed(Exception):
    pass


_MODEL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,127}$")


def safe_model(name: str, default: str = "sonnet") -> str:
    """A model id safe to put on an argv (never a flag)."""
    return name if isinstance(name, str) and _MODEL_RE.match(name) else default


# --------------------------------------------------------------------------
# Backends
# --------------------------------------------------------------------------

def _claude_bin(provider: Dict[str, Any]) -> str:
    return (provider.get("binary") or shutil.which("claude") or _FALLBACK_CLAUDE_BIN)


def claude_argv(provider: Dict[str, Any], model: str, system: str,
                prompt: Optional[str] = None) -> List[str]:
    """argv for a tool-less claude run. ``prompt`` set => argv form (after --)."""
    argv = [_claude_bin(provider), "-p"]
    if model and model != "default":
        if not _MODEL_RE.match(model):
            raise _RouteFailed(f"unsafe model id {model!r}")
        argv += ["--model", model]
    argv += [
        "--output-format", "text",
        "--tools", "",
        "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
        "--setting-sources", "",
        "--no-session-persistence",
        "--system-prompt", system,
    ]
    if prompt is not None:
        argv += ["--", prompt]
    return argv


_CLI_ERROR_LINE = re.compile(
    r"(?i)\b(invalid api key|/login|usage limit|rate limit|credit|unauthori[sz]ed|not logged in|overloaded|authentication|expired)\b")


def _run_claude_cli(provider, route, prompt, system, timeout) -> str:
    via = (provider.get("prompt_via") or "stdin").lower()
    argv = claude_argv(provider, route.get("model") or "",
                       system, prompt if via == "argv" else None)
    with tempfile.TemporaryDirectory(prefix="omni-llm-") as cwd:
        try:
            res = subprocess.run(
                argv, input=None if via == "argv" else prompt,
                capture_output=True, text=True, timeout=timeout,
                cwd=cwd, env=model_env(),
            )
        except subprocess.TimeoutExpired:
            raise _RouteFailed(f"timed out after {timeout}s")
        except OSError as e:
            raise _RouteFailed(f"cannot start claude: {e.__class__.__name__}")
    out = (res.stdout or "").strip()
    if res.returncode != 0:
        why = (res.stderr or "").strip().splitlines()[:1]
        if why:
            raise _RouteFailed(f"exit {res.returncode}: {why[0][:200]}")
        # `claude -p` prints auth/limit errors to stdout. Surface that line only when it looks
        # like one; any other stdout may be model output (correspondence) and stays withheld.
        line = "".join(c for c in (out.splitlines() or [""])[0] if c.isprintable())[:200].strip()
        if line and _CLI_ERROR_LINE.search(line):
            raise _RouteFailed(f"exit {res.returncode}: {line}")
        raise _RouteFailed(f"exit {res.returncode} (stdout withheld)")
    if not out:
        raise _RouteFailed("empty output")
    return out


_LOOPBACK = {"127.0.0.1", "localhost", "::1"}


def _openai_url(provider: Dict[str, Any]) -> str:
    base = (provider.get("base_url") or "").rstrip("/")
    u = urllib.parse.urlparse(base)
    if u.scheme not in ("http", "https") or not u.hostname:
        raise _RouteFailed(f"bad base_url {base!r}")
    if u.scheme == "http" and u.hostname not in _LOOPBACK and not provider.get("allow_insecure"):
        raise _RouteFailed("plain http is allowed only for loopback base_url")
    if u.username or u.password:
        raise _RouteFailed("credentials in base_url are not allowed (use api_key_env)")
    return base + "/chat/completions"


REASONING_EFFORTS = ("none", "minimal", "low", "medium", "high")


def openai_request(provider, route, prompt, system, json_schema, temperature):
    """(url, headers, body) for an OpenAI-compatible chat completion."""
    url = _openai_url(provider)
    messages = []
    if system:
        messages.append({"role": "system", "content": system})
    messages.append({"role": "user", "content": prompt})
    body: Dict[str, Any] = {"model": route.get("model") or "", "messages": messages,
                            "stream": False}
    if temperature is not None:
        body["temperature"] = temperature
    effort = route.get("reasoning_effort")
    if effort is not None:
        if effort not in REASONING_EFFORTS:
            raise _RouteFailed(f"bad reasoning_effort {effort!r} "
                               f"(use one of: {', '.join(REASONING_EFFORTS)})")
        body["reasoning_effort"] = effort
    if json_schema is not None:
        body["response_format"] = {
            "type": "json_schema",
            "json_schema": {"name": "result", "schema": json_schema, "strict": True},
        }
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    key_env = provider.get("api_key_env")
    if key_env:
        key = os.environ.get(key_env, "")
        if not key:
            raise _RouteFailed(f"{key_env} is not set")
        headers["Authorization"] = "Bearer " + key
    return url, headers, body


_THINK = re.compile(r"^\s*<think>.*?</think>\s*", re.DOTALL)


def _run_openai(provider, route, prompt, system, timeout, json_schema=None,
                temperature=None) -> str:
    url, headers, body = openai_request(provider, route, prompt, system,
                                        json_schema, temperature)
    req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"),
                                 headers=headers, method="POST")
    # No proxies and no redirects: the prompt goes to the configured host only.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                                         _NoRedirect())
    try:
        with opener.open(req, timeout=timeout) as resp:
            raw = resp.read(4 * 1024 * 1024 + 1)
    except urllib.error.HTTPError as e:
        raise _RouteFailed(f"HTTP {e.code}")
    except (urllib.error.URLError, OSError) as e:
        reason = getattr(e, "reason", e)
        raise _RouteFailed(f"unreachable: {reason.__class__.__name__}")
    if len(raw) > 4 * 1024 * 1024:
        raise _RouteFailed("response too large")
    try:
        data = json.loads(raw.decode("utf-8"))
        text = data["choices"][0]["message"]["content"] or ""
    except (ValueError, KeyError, IndexError, TypeError):
        raise _RouteFailed("malformed response")
    text = _THINK.sub("", text).strip()
    if not text:
        raise _RouteFailed("empty output")
    return text


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):  # noqa: D401
        return None


BACKENDS: Dict[str, Callable[..., str]] = {
    "claude-cli": _run_claude_cli,
    "openai-compatible": _run_openai,
}


# --------------------------------------------------------------------------
# JSON helpers
# --------------------------------------------------------------------------

def extract_json(text: str) -> Optional[Any]:
    """First '{' .. last '}' parsed, else None."""
    if not text:
        return None
    s, e = text.find("{"), text.rfind("}")
    if s < 0 or e <= s:
        return None
    try:
        return json.loads(text[s:e + 1])
    except ValueError:
        return None


def _schema_instruction(schema: Dict[str, Any]) -> str:
    return ("\n\nRespond with ONLY one JSON object that matches this JSON Schema. "
            "No prose, no code fences.\n" + json.dumps(schema, sort_keys=True))


# --------------------------------------------------------------------------
# Public API
# --------------------------------------------------------------------------

def complete(prompt: str, *, job: str, system: Optional[str] = None,
             json_schema: Optional[Dict[str, Any]] = None,
             timeout: Optional[float] = None) -> str:
    """Tool-free completion. Returns text (or, with json_schema, the JSON text).

    Tries each configured route for ``job`` in order. Raises LLMError when
    the job is unknown/not a completion job or every route failed.
    """
    base = job.split(".", 1)[0]
    if base not in COMPLETION_JOBS:
        raise LLMError(f"omni_llm: '{job}' is not a text-completion job "
                       f"(completion jobs: {', '.join(sorted(COMPLETION_JOBS))})",
                       job=job)
    cfg = load_config()
    routes = [r for r in routes_for(job, cfg)
              if (r.get("kind") or "completion") == "completion"]
    if not routes:
        raise LLMError(f"omni_llm: no route configured for job '{job}' in {config_path()}",
                       job=job)
    providers = cfg.get("providers") or {}
    attempts = []
    for route in routes:
        pname = route.get("provider") or "?"
        model = route.get("model") or "default"
        provider = providers.get(pname)
        t0 = time.monotonic()
        try:
            if not isinstance(provider, dict):
                raise _RouteFailed(f"provider '{pname}' is not defined")
            backend = BACKENDS.get(provider.get("backend") or "")
            if backend is None:
                raise _RouteFailed(f"unknown backend {provider.get('backend')!r}")
            limit = float(timeout or route.get("timeout") or DEFAULT_TIMEOUT)
            sys_prompt = system or _DEFAULT_SYSTEM
            if backend is _run_openai:
                temp = route.get("temperature")
                if json_schema is not None and temp is None:
                    temp = 0
                text = backend(provider, route, prompt, sys_prompt, limit,
                               json_schema=json_schema, temperature=temp)
            else:
                if json_schema is not None:
                    sys_prompt += _schema_instruction(json_schema)
                text = backend(provider, route, prompt, sys_prompt, limit)
            if json_schema is not None:
                parsed = extract_json(text)
                if not isinstance(parsed, dict):
                    raise _RouteFailed("output is not a JSON object")
                text = json.dumps(parsed)
        except _RouteFailed as e:
            ms = (time.monotonic() - t0)
            attempts.append((pname, model, str(e)))
            logger.warning("omni_llm job=%s provider=%s model=%s FAILED after %.1fs: %s",
                           job, pname, model, ms, e)
            continue
        logger.info("omni_llm job=%s provider=%s model=%s ok in %.1fs (%d chars)",
                    job, pname, model, time.monotonic() - t0, len(text))
        return text
    detail = "; ".join(f"{p}({m}): {why}" for p, m, why in attempts)
    raise LLMError(f"omni_llm: job '{job}' failed on every route — {detail}",
                   job=job, attempts=attempts)


def structured(prompt: str, *, job: str, json_schema: Dict[str, Any],
               system: Optional[str] = None,
               timeout: Optional[float] = None) -> Dict[str, Any]:
    """Like complete() but returns the parsed JSON object."""
    return json.loads(complete(prompt, job=job, system=system,
                               json_schema=json_schema, timeout=timeout))


if __name__ == "__main__":  # pragma: no cover - manual check, prints routes only
    import sys
    cfg = load_config()
    print(f"config: {config_path()}")
    for j in JOBS:
        rs = routes_for(j, cfg)
        print(f"  {j:14} " + (" -> ".join(f"{r.get('provider')}:{r.get('model')}"
                                           for r in rs) or "(none)"))
    sys.exit(0)
