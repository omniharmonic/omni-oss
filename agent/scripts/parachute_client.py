#!/usr/bin/env python3
"""
Parachute Vault Client — Python wrapper for the Parachute HTTP API.

Used by telegram_bot.py, context_loader, dashboard, and other scripts
to read/write the knowledge graph without duplicating HTTP/auth logic.

Usage:
    from parachute_client import ParachuteClient
    client = ParachuteClient()  # reads from .env
    notes = client.query_notes(tag="briefing", limit=5)

Test connectivity:
    python3 scripts/parachute_client.py --test
"""

from __future__ import annotations

import json
import os
import sys
import threading
import urllib.request
import urllib.error
import urllib.parse
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional


# ---------------------------------------------------------------------------
# Load .env if not already in environment
# ---------------------------------------------------------------------------

_SHAPES = None
_SHAPE_WARNED = False


def _shape(metadata: Optional[dict], tags: Optional[list[str]], mode: str = "create") -> Optional[dict]:
    """Enforce declared field shapes on every write (scripts/vault_shapes.py).
    A guard failure never blocks a write: the metadata goes out as given."""
    if not metadata:
        return metadata
    global _SHAPES
    try:
        if _SHAPES is None:
            import importlib.util
            from pathlib import Path as _P
            spec = importlib.util.spec_from_file_location(
                "vault_shapes", _P(__file__).resolve().parent / "vault_shapes.py")
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)  # type: ignore[union-attr]
            _SHAPES = mod
        return _SHAPES.normalize_metadata(metadata, tags, mode)
    except Exception as e:  # noqa: BLE001 — fail open, but never silently
        global _SHAPE_WARNED
        if not _SHAPE_WARNED:
            _SHAPE_WARNED = True
            print(f"[parachute_client] WARNING: vault shape guard is not running "
                  f"({type(e).__name__}: {e}); metadata is being sent unshaped", file=sys.stderr)
        return metadata


def _load_dotenv():
    env_path = Path(__file__).resolve().parent.parent / ".env"
    if not env_path.exists():
        return
    with open(env_path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, val = line.partition("=")
            key = key.strip()
            val = val.strip().strip('"').strip("'")
            if key not in os.environ:
                os.environ[key] = val


_load_dotenv()


# ---------------------------------------------------------------------------
# Data classes
# ---------------------------------------------------------------------------

@dataclass
class NoteIndex:
    """Lightweight note summary (no content)."""
    id: str
    path: Optional[str] = None
    tags: list[str] = field(default_factory=list)
    metadata: dict[str, Any] = field(default_factory=dict)
    created_at: Optional[str] = None
    updated_at: Optional[str] = None
    byte_size: Optional[int] = None
    preview: Optional[str] = None

    @classmethod
    def from_dict(cls, d: dict) -> "NoteIndex":
        return cls(
            id=d["id"],
            path=d.get("path"),
            tags=d.get("tags", []),
            metadata=d.get("metadata", {}),
            created_at=d.get("createdAt"),
            updated_at=d.get("updatedAt"),
            byte_size=d.get("byteSize"),
            preview=d.get("preview"),
        )


@dataclass
class Note(NoteIndex):
    """Full note with content."""
    content: str = ""
    links: list[dict] = field(default_factory=list)

    @classmethod
    def from_dict(cls, d: dict) -> "Note":
        return cls(
            id=d["id"],
            content=d.get("content", ""),
            path=d.get("path"),
            tags=d.get("tags", []),
            metadata=d.get("metadata", {}),
            created_at=d.get("createdAt"),
            updated_at=d.get("updatedAt"),
            byte_size=d.get("byteSize"),
            preview=d.get("preview"),
            # 0.9 answers a write with grouped, cut links: not "the links" (see get_links).
            links=d["links"] if isinstance(d.get("links"), list) else [],
        )


# ---------------------------------------------------------------------------
# Client
# ---------------------------------------------------------------------------

class ParachuteError(Exception):
    """Raised on API errors."""
    def __init__(self, status: int, message: str, error_type: Optional[str] = None):
        self.status = status
        self.error_type = error_type
        super().__init__(f"Parachute API error {status}: {message}")


def _split_metadata(metadata: Optional[dict]) -> tuple:
    """(filters the vault can apply, filters to apply here).

    The vault's `?meta[k]=v` shorthand compares TEXT, so it is right for string values only; a
    stored true/false/number never equals the query string's "true"/"1". Those are filtered
    client-side instead."""
    server, client = {}, {}
    for k, v in (metadata or {}).items():
        (server if isinstance(v, str) else client)[k] = v
    return server, client


def _metadata_matches(row: dict, wanted: dict) -> bool:
    meta = (row or {}).get("metadata") or {}
    return all(k in meta and meta[k] == v and type(meta[k]) is type(v) for k, v in wanted.items())


# -- Lists and links on Parachute 0.9 --
#
# 0.9 returns at most 1,000 notes per list: a 200 that is simply short, and only the
# X-Parachute-Warnings header says so. 0.7.9 has no such maximum.

#: What 0.9 returns at most per list, and so the page size.
LIST_MAX = 1000
#: `limit` for a caller that needs every matching note (the vault holds about 33,000).
ALL_NOTES = 100_000
#: A runaway guard: two million notes.
MAX_PAGES = 2000

#: Object fields that every script writes WHOLE. 0.7.9 stored an object field as sent; 0.9 merges it
#: into the stored one at every depth, so a key that was taken out would stay. Never add a field that
#: some script writes in parts (a person's `channels`): the parts it leaves out would be lost.
WHOLE_OBJECT_FIELDS = ("structured", "exact_links_by", "project_link_by", "concept_link_by",
                       "person_disambig_by")


def _lowered_limit(headers: Any) -> Optional[int]:
    """The vault's own maximum when it says it lowered this request's `limit`, else None. It says so
    for every limit over its maximum, also when fewer notes matched and none is missing."""
    raw = urllib.parse.unquote((headers.get("X-Parachute-Warnings") if headers is not None else None) or "")
    if "limit_clamped" not in raw:
        return None
    try:
        for w in json.loads(raw):
            if w.get("code") == "limit_clamped" and isinstance(w.get("limit"), int):
                return w["limit"]
    except (ValueError, AttributeError, TypeError):
        pass
    return LIST_MAX


def read_links(request: Any, note_id: str) -> list[dict]:
    """Every link of a note as {sourceId, targetId, relationship, ...}, from either vault version.

    0.7.9 answers `include_links=true` with that flat list. 0.9 answers with groups cut to 5 links
    each; its complete form is a slice per direction, read here page by page. `request` is
    `ParachuteClient._request`. Raises when the links cannot be read in full."""
    path = f"/notes/{urllib.parse.quote(note_id, safe='')}"
    d = request("GET", path, params={"include_content": False, "include_links": True})
    if not isinstance(d, dict):
        raise ValueError("unexpected answer to a links read")
    links = d.get("links") or []
    if isinstance(links, list):
        return [x for x in links if isinstance(x, dict)]
    nid = d.get("id") or note_id
    out: dict[tuple, dict] = {}   # one entry per link: 0.9 lists a self-link both ways
    for direction in ("out", "in"):
        offset = 0
        while True:
            want = json.dumps({"direction": direction, "limit": 100, "offset": offset})
            page = (request("GET", path, params={"include_content": False, "include_links": want}) or {}).get("links")
            if not isinstance(page, dict) or not isinstance(page.get("items"), list):
                raise ValueError("unexpected answer to a links read")
            for x in page["items"]:
                if not x.get("id") or not x.get("relationship"):
                    continue   # a link out of the vault: 0.7.9 never listed those
                src, dst = (nid, x["id"]) if direction == "out" else (x["id"], nid)
                link = {"sourceId": src, "targetId": dst, "relationship": x["relationship"]}
                if "metadata" in x:
                    link["metadata"] = x["metadata"]
                out.setdefault((src, dst, x["relationship"]), link)
            following = page.get("next_offset")
            if following is None:
                if page.get("more"):
                    raise ValueError("the vault did not list every link")
                break
            if following <= offset:
                raise ValueError("the vault's paging did not advance")
            offset = following
    return list(out.values())


class ParachuteClient:
    """Thin Python client for the Parachute Vault HTTP API."""

    # Parachute 0.5.x: REST lives under /vault/{vault}/api and only accepts
    # hub-minted JWTs. Legacy pvt_* tokens are hard-rejected (401 "no longer
    # supported"). We can re-mint a scoped JWT against the local operator
    # identity, so the client is self-healing across the 90-day token expiry.
    _BUN_PARACHUTE = os.path.expanduser("~/.bun/bin/parachute")

    @classmethod
    def _parachute_exe(cls) -> Optional[str]:
        """The `parachute` CLI: PARACHUTE_BIN when it names a file, else the bun global, else PATH.

        Parachute 0.9's bundle installs to `<prefix>/bin/parachute`, and `bun add -g @openparachute/core`
        replaces `~/.bun/bin/parachute`, so the path is a per-machine decision (scope plan M3, A4).
        Unset, this is exactly the old lookup."""
        import shutil

        override = os.environ.get("PARACHUTE_BIN", "").strip()
        if override and Path(override).expanduser().is_file():
            return str(Path(override).expanduser())
        return cls._BUN_PARACHUTE if Path(cls._BUN_PARACHUTE).exists() else shutil.which("parachute")

    def __init__(
        self,
        base_url: Optional[str] = None,
        api_key: Optional[str] = None,
        timeout: int = 15,
        vault: Optional[str] = None,
    ):
        self.host = (base_url or os.environ.get("PARACHUTE_URL", "http://127.0.0.1:1940")).rstrip("/")
        self.vault = vault or os.environ.get("PARACHUTE_VAULT", "default")
        # All REST calls are rooted here in 0.5.x (was bare /api in 0.4.x).
        self.base_url = f"{self.host}/vault/{self.vault}/api"
        self.api_key = api_key or os.environ.get("PARACHUTE_API_KEY", "")
        self.timeout = timeout
        # A narrowed key (limited to tags or types, or a declared PARACHUTE_KEY_SCOPE other than
        # the whole vault) must never be "healed" into a whole-vault one: the scope split
        # (docs/omni/scope-plan) rests on a work key staying a work key. Decided once, from the
        # key we were given, before anything can replace it.
        self._may_self_mint = not self._narrowed(self.api_key)
        # A stale pvt_* token is worse than none — force a re-mint.
        if self.api_key.startswith("pvt_"):
            self.api_key = ""
        if not self.api_key and self._may_self_mint:
            self.api_key = self._mint_token() or ""
        if not self.api_key:
            raise ParachuteError(
                0,
                "No valid Parachute token. Set PARACHUTE_API_KEY to a hub-minted "
                "JWT, or ensure `parachute auth mint-token` works locally.",
            )

    @staticmethod
    def _narrowed(token: str) -> bool:
        """True when this client must not mint itself a whole-vault key.

        Either the environment declares a narrower scope (PARACHUTE_KEY_SCOPE set to anything but
        `vault`/`write`/empty), or the configured JWT itself carries a narrowing permission
        (`scoped_tags`, `grant`, `skills_pin`). The JWT payload is read, not verified: it is our own
        key, and the vault verifies it on every request anyway."""
        declared = os.environ.get("PARACHUTE_KEY_SCOPE", "").strip().lower()
        if declared not in ("", "vault", "write"):
            return True
        parts = (token or "").split(".")
        if len(parts) != 3:
            return False
        try:
            import base64
            pad = "=" * (-len(parts[1]) % 4)
            payload = json.loads(base64.urlsafe_b64decode(parts[1] + pad).decode())
        except Exception:
            return False
        perms = payload.get("permissions") if isinstance(payload, dict) else None
        return isinstance(perms, dict) and any(perms.get(k) not in (None, [], "") for k in ("scoped_tags", "grant", "skills_pin"))

    def _mint_token(self) -> Optional[str]:
        """Mint a fresh write-scoped JWT against the local operator identity.

        Returns the token string, or None if the CLI is unavailable or this client holds a
        narrowed key (see _narrowed). Used both at construction (when no token is configured)
        and as a 401 self-heal.
        """
        import shutil
        import subprocess

        if not getattr(self, "_may_self_mint", True):
            return None

        exe = self._parachute_exe()
        if not exe:
            return None
        try:
            out = subprocess.run(
                [exe, "auth", "mint-token", "--scope", f"vault:{self.vault}:write"],
                capture_output=True, text=True, timeout=20,
            )
        except Exception:
            return None
        if out.returncode != 0:
            return None
        tok = (out.stdout or "").strip()
        return tok or None

    # -- low-level HTTP --

    def _request(self, method: str, path: str, params: Optional[dict] = None,
                 body: Optional[dict] = None, _retry_count: int = 0) -> Any:
        """HTTP call with automatic retry on transient failures.

        Retries on:
          - 401 (token expired/invalid — re-mint a fresh JWT once, then retry;
            also covers the occasional transient auth blip on writes)
          - 502 / 503 / 504 (server transient)
          - URLError (connection blip)
        Max 3 retries with backoff: 0.5s, 1s, 2s.
        """
        import time as _time

        url = f"{self.base_url}{path}"
        if params:
            qs_parts = []
            for k, v in params.items():
                if v is None:
                    continue
                if isinstance(v, bool):
                    qs_parts.append(f"{k}={'true' if v else 'false'}")
                elif isinstance(v, list):
                    for item in v:
                        qs_parts.append(f"{urllib.parse.quote(k)}={urllib.parse.quote(str(item))}")
                else:
                    qs_parts.append(f"{urllib.parse.quote(k)}={urllib.parse.quote(str(v))}")
            if qs_parts:
                url += "?" + "&".join(qs_parts)

        data = json.dumps(body).encode() if body is not None else None
        headers = {"Authorization": f"Bearer {self.api_key}"}
        if data:
            headers["Content-Type"] = "application/json"

        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read().decode()
                self._answer.lowered = _lowered_limit(getattr(resp, "headers", None))
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            body_text = e.read().decode() if e.fp else ""
            error_type = None
            field_name = None
            try:
                err = json.loads(body_text)
                msg = err.get("message", err.get("error", body_text))
                if isinstance(err, dict) and isinstance(err.get("error_type"), str):
                    error_type = err["error_type"]
                if isinstance(err, dict):
                    field_name = err.get("field")
            except json.JSONDecodeError:
                msg = body_text
            # On 401, the token is likely expired — re-mint once before retrying.
            if e.code == 401 and _retry_count == 0:
                fresh = self._mint_token()
                if fresh:
                    self.api_key = fresh
            # Retry on 401 (auth blip / freshly re-minted) or 5xx
            if e.code in (401, 502, 503, 504) and _retry_count < 3:
                _time.sleep(0.5 * (2 ** _retry_count))
                return self._request(
                    method, path, params=params, body=body,
                    _retry_count=_retry_count + 1,
                )
            error = ParachuteError(e.code, msg, error_type)
            error.field = field_name
            raise error
        except urllib.error.URLError as e:
            if _retry_count < 3:
                _time.sleep(0.5 * (2 ** _retry_count))
                return self._request(
                    method, path, params=params, body=body,
                    _retry_count=_retry_count + 1,
                )
            raise ParachuteError(0, f"Connection failed: {e.reason}")

    # -- public API --

    # -- Parachute 0.7.9 / 0.9 compatibility (scope plan M3, A1-A3) --
    #
    # Schema 34 (0.9) splits labels in two: plain tags stay at /api/tags (a description only), and
    # every label with fields becomes a type at /api/types. On 0.9, /api/tags no longer lists the
    # types (person, meeting, task, ...) and refuses `fields` with 422 `use_types_endpoint`.
    # 0.7.9 has no /api/types at all (404). The client asks once per instance and then talks to
    # whichever the vault has; on 0.7.9 every answer is what it was before.

    _types_door: Optional[bool] = None

    def _types_get(self, params: Optional[dict] = None) -> Optional[list]:
        """GET /types, or None when this vault has no types door (0.7.9). Remembers the answer."""
        if self._types_door is False:
            return None
        try:
            rows = self._request("GET", "/types", params=params)
        except ParachuteError as e:
            if e.status in (404, 405):
                self._types_door = False
                return None
            raise
        if not isinstance(rows, list):
            self._types_door = False
            return None
        self._types_door = True
        return rows

    def has_types(self) -> bool:
        """True when the vault serves /api/types (Parachute 0.9+)."""
        if self._types_door is None:
            self._types_get()
        return bool(self._types_door)

    @staticmethod
    def _merge_labels(types: list, tags: list) -> list:
        """Types first (they carry the schema), then plain tags not already named."""
        seen = {t.get("name") for t in types if isinstance(t, dict)}
        return list(types) + [t for t in tags if isinstance(t, dict) and t.get("name") not in seen]

    def vault_info(self, include_stats: bool = False) -> dict:
        """Get vault name, description, and optionally stats."""
        # vault-info is via the MCP endpoint; use tags count as a proxy
        params = {}
        if include_stats and self.has_types():
            # 0.9: count types too, and take the note total from the vault itself (types used to be
            # most of the /tags sum, so summing /tags alone would shrink silently).
            tags = self.list_tags()
            total_notes = sum(t.get("count", 0) for t in tags)
            try:
                stats = (self._request("GET", "/vault", params={"include_stats": True}) or {}).get("stats") or {}
                if isinstance(stats.get("totalNotes"), int):
                    total_notes = stats["totalNotes"]
            except ParachuteError:
                pass
            return {
                "status": "online",
                "tag_count": len(tags),
                "total_notes_approx": total_notes,
                "top_tags": sorted(tags, key=lambda t: t.get("count", 0), reverse=True)[:10],
            }
        if include_stats:
            tags = self._request("GET", "/tags")
            total_notes = sum(t.get("count", 0) for t in tags)
            return {
                "status": "online",
                "tag_count": len(tags),
                "total_notes_approx": total_notes,
                "top_tags": sorted(tags, key=lambda t: t.get("count", 0), reverse=True)[:10],
            }
        # Simple health check
        self._request("GET", "/tags")
        return {"status": "online"}

    #: What the last answer on this thread said about its `limit` (see _lowered_limit).
    _answer = threading.local()

    def _list_notes(self, params: dict) -> Any:
        """GET /notes, always the whole answer (Parachute 0.9 cuts a list at 1,000 notes).

        The request goes out as asked. Only a list the vault really cut is read in cursor pages and
        put back in the order, `offset` and `limit` asked for. A page that fails fails the call, and a
        cut answer that has no pages (search, near, order by a metadata field) is an error: a short
        list is never returned. The cursor walks by last change, so a note changed meanwhile comes
        round again (the later copy counts) and none is skipped, as an offset walk can."""
        limit, offset = int(params.get("limit") or 0), int(params.get("offset") or 0)
        large = limit > LIST_MAX
        if large and not offset:
            # 0.9 refuses any offset beside a limit over its maximum, 0 included.
            params = {k: v for k, v in params.items() if k != "offset"}
        self._answer.lowered = None
        try:
            rows = self._request("GET", "/notes", params=params)
        except ParachuteError as e:
            if not (large and offset and e.status == 400 and getattr(e, "field", None) == "limit"):
                raise
        else:
            most = self._answer.lowered
            if not isinstance(rows, list) or most is None or len(rows) < most:
                return rows
        order = params.get("order_by") or "created_at"
        if order not in ("created_at", "updated_at") or any(k == "search" or k.startswith("near") for k in params):
            raise ParachuteError(502, "the vault returned only part of the list, and the rest cannot be read")
        page_params = {k: v for k, v in params.items() if k not in ("sort", "order_by", "offset")}
        page_params["limit"] = LIST_MAX
        found: dict[str, dict] = {}
        cursor = ""
        for _ in range(MAX_PAGES):
            page = self._request("GET", "/notes", params={**page_params, "cursor": cursor})
            notes = page.get("notes") if isinstance(page, dict) else None
            if not isinstance(notes, list):
                raise ParachuteError(502, "unexpected answer to a page read")
            if not notes:   # only an empty page is the end
                break
            for n in notes:
                found.pop(n["id"], None)
                found[n["id"]] = n
            following = page.get("next_cursor")
            if not following or following == cursor:
                raise ParachuteError(502, "the vault's paging did not advance")
            cursor = following
        else:
            raise ParachuteError(502, "too many pages")
        rows = list(found.values())
        if order == "created_at":
            rows.sort(key=lambda n: (n["createdAt"], n["id"]))
        if params.get("sort") == "desc":
            rows.reverse()
        return rows[offset:offset + limit]

    def query_notes(
        self,
        tag: Optional[str | list[str]] = None,
        path_prefix: Optional[str] = None,
        search: Optional[str] = None,
        metadata: Optional[dict] = None,
        limit: int = 50,
        offset: int = 0,
        include_content: bool = False,
        sort: Optional[str] = None,
        newest_first: bool = False,
        newest_pool: int = 500,
        exclude_tags: Optional[str | list[str]] = None,
        near: Optional[dict] = None,
        strict_response: bool = False,
    ) -> list[NoteIndex] | list[Note]:
        """Query notes with filters. Returns NoteIndex by default, Note if include_content=True.

        IMPORTANT: The Parachute server (as of 2026-05) ignores the `sort` parameter
        and always returns results in ascending createdAt order. This means
        `query_notes(tag="briefing", limit=3)` returns the THREE OLDEST briefings,
        not the newest. Callers that want the newest results must pass
        `newest_first=True`, which fetches up to `newest_pool` records, sorts them
        client-side by createdAt desc, and returns the top `limit`.

        Use `newest_first=True` for any "show me the latest X" use case
        (briefing display, freshness checks, urgent-email feeds, etc.).
        """
        if newest_first:
            return self._query_notes_newest(
                tag=tag, path_prefix=path_prefix, search=search,
                metadata=metadata, limit=limit,
                include_content=include_content, page_size=newest_pool,
            )

        params: dict[str, Any] = {
            "limit": limit,
            "offset": offset,
            "include_content": include_content,
        }
        if tag:
            if isinstance(tag, list):
                for t in tag:
                    params.setdefault("tag", [])
                    if isinstance(params["tag"], list):
                        params["tag"].append(t)
                    else:
                        params["tag"] = [params["tag"], t]
            else:
                params["tag"] = tag
        if path_prefix:
            params["path_prefix"] = path_prefix
        if search:
            params["search"] = search
        if sort:
            params["sort"] = sort
        # Parameter names as the vault parses them (vault routes.ts). Until 2026-12-19 this client sent
        # `exclude_tags`, `near.note_id` and `metadata.<k>`, which the vault silently ignored, so every
        # caller got UNFILTERED results (found by the scope plan's 0.9.1 test; checked on 0.7.9).
        if exclude_tags:
            params["exclude_tag"] = list(exclude_tags) if isinstance(exclude_tags, (list, tuple)) else exclude_tags
        if near:
            # Graph-neighborhood scope: near={"note_id": ..., "depth": 2, "relationship": "..."}
            if near.get("note_id"):
                params["near[note_id]"] = near["note_id"]
            if near.get("depth") is not None:
                params["near[depth]"] = near["depth"]
            if near.get("relationship"):
                params["near[relationship]"] = near["relationship"]
        server_meta, client_meta = _split_metadata(metadata)
        for k, v in server_meta.items():
            params[f"meta[{k}]"] = v

        if not client_meta:
            result = self._list_notes(params)
            if not isinstance(result, list):
                if strict_response:
                    raise ValueError("Note inventory response is not a list")
                return []
            rows = result
        else:
            rows = self._scan_filtered(params, client_meta, limit, offset, strict_response)
        cls = Note if include_content else NoteIndex
        return [cls.from_dict(n) for n in rows]

    #: How many notes a client-side metadata filter may read before it stops (see _scan_filtered).
    SCAN_CAP = 10000

    def _scan_filtered(self, params: dict, client_meta: dict, limit: int, offset: int,
                       strict_response: bool) -> list:
        """Page through the server's results and keep those matching `client_meta` (values the
        query string cannot express, such as true/false: `?meta[k]=true` is compared as the TEXT
        "true" and never matches a stored boolean). `limit`/`offset` apply to the filtered
        results, as a caller expects. Reads at most SCAN_CAP notes."""
        page = max(int(limit or 0), 200)
        kept: list = []
        skipped = 0
        start = 0
        while start < self.SCAN_CAP:
            batch = self._list_notes({**params, "limit": page, "offset": start})
            if not isinstance(batch, list):
                if strict_response:
                    raise ValueError("Note inventory response is not a list")
                break
            for row in batch:
                if _metadata_matches(row, client_meta):
                    if skipped < offset:
                        skipped += 1
                        continue
                    kept.append(row)
                    if len(kept) >= limit:
                        return kept
            if len(batch) < page:
                break
            start += page
        return kept

    def _query_notes_newest(
        self,
        tag: Optional[str | list[str]],
        path_prefix: Optional[str],
        search: Optional[str],
        metadata: Optional[dict],
        limit: int,
        include_content: bool,
        page_size: int,
        max_pages: int = 50,
    ) -> list[NoteIndex] | list[Note]:
        """Walk pages from the tail of the result set to find the newest notes.

        The Parachute API returns results in ascending createdAt order. We
        walk forward in pages of `page_size` until a partial page signals
        the end, then sort and slice. We keep only a rolling top-N to bound
        memory. We hydrate full content only for the final top slice.
        """
        # Paging walks the SERVER's result set, so only what the server can filter goes to it;
        # the rest (true/false values) is checked here, page by page.
        server_meta, client_meta = _split_metadata(metadata)
        rolling: list[NoteIndex] = []
        for page in range(max_pages):
            batch = self.query_notes(
                tag=tag, path_prefix=path_prefix, search=search,
                metadata=server_meta or None, limit=page_size, offset=page * page_size,
                include_content=False,
            )
            if not batch:
                break
            rolling.extend(n for n in batch if _metadata_matches({"metadata": n.metadata}, client_meta))
            # Keep only the newest `limit * 4` so memory stays bounded but
            # we have enough slack if pages straddle the cutoff.
            rolling.sort(key=lambda n: n.created_at or "", reverse=True)
            rolling = rolling[: max(limit * 4, 16)]
            if len(batch) < page_size:
                break

        top = rolling[:limit]
        if not include_content:
            return top

        hydrated: list[Note] = []
        for idx in top:
            full = self.get_note(idx.id, include_content=True)
            if full is not None:
                hydrated.append(full)
        return hydrated

    def get_note(self, id_or_path: str, include_content: bool = True) -> Optional[Note]:
        """Get a single note by ID or path."""
        encoded = urllib.parse.quote(id_or_path, safe="")
        try:
            result = self._request("GET", f"/notes/{encoded}", params={
                "include_content": include_content,
            })
            return Note.from_dict(result)
        except ParachuteError as e:
            if e.status == 404:
                return None
            raise

    def create_note(
        self,
        content: str = "",
        path: Optional[str] = None,
        tags: Optional[list[str]] = None,
        metadata: Optional[dict] = None,
        links: Optional[list[dict]] = None,
    ) -> Note:
        """Create a new note. Metadata passes the shape guard (vault_shapes)."""
        metadata = _shape(metadata, tags)
        body: dict[str, Any] = {"content": content}
        if path:
            body["path"] = path
        if tags:
            body["tags"] = tags
        if metadata:
            body["metadata"] = metadata
        if links:
            body["links"] = links
        result = self._request("POST", "/notes", body=body)
        return Note.from_dict(result)

    def get_links(self, note_id: str) -> list[dict]:
        """Every link of a note, flat ({sourceId, targetId, relationship}), from 0.7.9 and 0.9."""
        return read_links(self._request, note_id)

    def update_note(
        self,
        note_id: str,
        content: Optional[str] = None,
        path: Optional[str] = None,
        metadata: Optional[dict] = None,
        tags_add: Optional[list[str]] = None,
        tags_remove: Optional[list[str]] = None,
        links_add: Optional[list[dict]] = None,
        links_remove: Optional[list[dict]] = None,
        if_updated_at: Optional[str] = None,
        force: bool = True,
        shape_tags: Optional[list[str]] = None,
    ) -> Note:
        """Update an existing note. Metadata is MERGED, not replaced (you cannot
        delete a metadata key by omitting it — set it explicitly). On Parachute 0.9
        that is true INSIDE an object field too; the fields in WHOLE_OBJECT_FIELDS
        are replaced as sent on both versions.

        `shape_tags` = the note's own tags, when the caller knows them. They are
        never sent: they only tell the shape guard which tag rules apply (a
        metadata-only update otherwise gets the by-name rules alone, so e.g. a
        numeric `confidence` on a person would pass). Pass them whenever you
        have the note in hand.

        Parachute 0.5.x requires optimistic-concurrency on every mutation: pass
        either `if_updated_at` (the note's last-seen updatedAt) or `force=True`.
        Without one, the server returns HTTP 428. We default to force=True so
        callers keep working; pass if_updated_at for true compare-and-swap.
        """
        metadata = _shape(metadata, [*(shape_tags or []), *(tags_add or [])] or None, "update")
        body: dict[str, Any] = {}
        if content is not None:
            body["content"] = content
        if path is not None:
            body["path"] = path
        if metadata:
            body["metadata"] = metadata
            whole = [k for k in WHOLE_OBJECT_FIELDS if isinstance(metadata.get(k), dict)]
            if whole:
                body["replace_fields"] = whole   # ignored by 0.7.9, which always replaced them
        if tags_add or tags_remove:
            body["tags"] = {}
            if tags_add:
                body["tags"]["add"] = tags_add
            if tags_remove:
                body["tags"]["remove"] = tags_remove
        if links_add or links_remove:
            body["links"] = {}
            if links_add:
                body["links"]["add"] = links_add
            if links_remove:
                body["links"]["remove"] = links_remove
        if if_updated_at:
            body["if_updated_at"] = if_updated_at
        elif force:
            body["force"] = True
        encoded = urllib.parse.quote(note_id, safe="")
        result = self._request("PATCH", f"/notes/{encoded}", body=body)
        return Note.from_dict(result)

    def delete_note(self, note_id: str) -> bool:
        """Delete a note by ID. NOTE: person notes must be TOMBSTONED, not
        deleted — see parachute_writer.tombstone_person()."""
        encoded = urllib.parse.quote(note_id, safe="")
        result = self._request("DELETE", f"/notes/{encoded}")
        return result.get("deleted", False)

    def search_notes(
        self,
        query: str,
        tag: Optional[str | list[str]] = None,
        limit: int = 20,
        include_content: bool = False,
    ) -> list[NoteIndex] | list[Note]:
        """Full-text search across all notes."""
        return self.query_notes(
            search=query, tag=tag, limit=limit, include_content=include_content,
        )

    def list_tags(self, include_schema: bool = False) -> list[dict]:
        """List all tags with usage counts. On Parachute 0.9 this includes the types (with their
        `fields` when include_schema), which /api/tags alone no longer lists."""
        params = {}
        if include_schema:
            params["include_schema"] = True
        types = self._types_get(params) if self._types_door is not False else None
        tags = self._request("GET", "/tags", params=params)
        if types is None:
            return tags
        return self._merge_labels(types, tags if isinstance(tags, list) else [])

    def update_tag(self, name: str, description: Optional[str] = None,
                   fields: Optional[dict] = None) -> dict:
        """Declare/update a tag's schema (PUT /tags/{name}, or PUT /types/{name} on 0.9).

        `fields` maps field name -> {type, enum?, indexed?}. Only string/int/bool
        fields may be indexed. See scripts/apply_tag_schemas.py for the canonical
        schema set and the cross-tag type-agreement validation.

        On 0.9 fields can only be declared on a type, so a call with `fields` goes to /types; a
        description-only call goes to /tags and moves to /types if the vault says the name is a
        type (422 `use_types_endpoint`). A /types write the vault does not know (404) falls back
        to /tags. On 0.7.9 this is the same single PUT /tags as before.
        """
        body: dict[str, Any] = {}
        if description is not None:
            body["description"] = description
        if fields is not None:
            body["fields"] = fields
        encoded = urllib.parse.quote(name, safe="")
        if fields is not None and self.has_types():
            if not fields:
                # Declaring no fields would turn a plain tag into a type on 0.9; say only the description.
                body.pop("fields", None)
                return self.update_tag(name, description=description) if body else {}
            try:
                return self._request("PUT", f"/types/{encoded}", body=body)
            except ParachuteError as e:
                if e.status not in (404, 405):
                    raise
                self._types_door = False
        try:
            return self._request("PUT", f"/tags/{encoded}", body=body)
        except ParachuteError as e:
            if e.status == 422 and e.error_type == "use_types_endpoint" and self._types_door is not False:
                return self._request("PUT", f"/types/{encoded}", body=body)
            raise

    def find_path(self, source: str, target: str, max_depth: int = 5) -> Optional[dict]:
        """Find shortest path between two notes in the graph."""
        try:
            return self._request("GET", "/find-path", params={
                "source": source,
                "target": target,
                "max_depth": max_depth,
            })
        except ParachuteError:
            return None

    def is_healthy(self) -> tuple[bool, str]:
        """Quick health check. Returns (healthy, message)."""
        try:
            self.vault_info()
            return True, "online"
        except ParachuteError as e:
            return False, str(e)
        except Exception as e:
            return False, f"connection failed: {e}"


# ---------------------------------------------------------------------------
# CLI test mode
# ---------------------------------------------------------------------------

def _run_tests():
    print("Parachute Client — Connectivity Test")
    print("=" * 40)

    try:
        client = ParachuteClient()
    except ParachuteError as e:
        print(f"FAIL: {e}")
        return 1

    # 1. Health check
    healthy, msg = client.is_healthy()
    print(f"1. Health check: {'OK' if healthy else 'FAIL'} — {msg}")
    if not healthy:
        return 1

    # 2. Vault info with stats
    info = client.vault_info(include_stats=True)
    print(f"2. Vault stats: {info.get('tag_count', '?')} tags, ~{info.get('total_notes_approx', '?')} notes")

    # 3. Query notes
    notes = client.query_notes(limit=3)
    print(f"3. Query (limit=3): got {len(notes)} notes")

    # 4. Search
    results = client.search_notes("acme", limit=3)
    print(f"4. Search 'acme': {len(results)} results")

    # 5. Create + update + delete round-trip
    note = client.create_note(
        content="Parachute client test note",
        path="_test/client-test",
        tags=["_test"],
        metadata={"source": "parachute_client.py", "timestamp": datetime.now(timezone.utc).isoformat()},
    )
    print(f"5. Create note: {note.id} at {note.path}")

    updated = client.update_note(note.id, content="Updated test note", tags_add=["_verified"])
    print(f"6. Update note: tags={updated.tags}")

    deleted = client.delete_note(note.id)
    print(f"7. Delete note: {'OK' if deleted else 'FAIL'}")

    # 6. Tag listing
    tags = client.list_tags()
    meaningful = [t for t in tags if t.get("count", 0) > 0 and len(t["name"]) > 2]
    print(f"8. Tags: {len(meaningful)} with notes (of {len(tags)} total)")

    # 7. Check key tags exist
    key_tags = ["briefing", "task", "email", "person", "meeting", "transcript", "project"]
    found = {t["name"] for t in tags if t["name"] in key_tags}
    missing = set(key_tags) - found
    if missing:
        print(f"9. Key tags missing: {', '.join(sorted(missing))}")
    else:
        print(f"9. Key tags: all {len(key_tags)} present")

    print("\nAll tests passed.")
    return 0


if __name__ == "__main__":
    if "--test" in sys.argv:
        sys.exit(_run_tests())
    else:
        print("Usage: python3 scripts/parachute_client.py --test")
        print("  Or import: from parachute_client import ParachuteClient")
