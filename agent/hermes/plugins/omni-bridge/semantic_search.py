"""omni_semantic_search — Prism's semantic search for Omni turns (registered by omni-bridge).

Omni reaches the vault through Parachute's MCP, whose own vector index is empty, so a
`semantic: true` query finds nothing (docs/omni/linking-and-search-plan.md § 4). Prism has
embedded the whole vault; this tool asks Prism's loopback hook
`POST /api/omni/hooks/search/semantic {query, limit}` (service token, no proxy, no redirect:
the bridge's `_post`) and returns `{results: [{id, path, title, snippet, score}]}`.

Read only. It sends nothing to anyone and writes nothing. Offered on Omni turns only.

Optional rerank (OFF unless `OMNI_SEARCH_RERANK=nemotron`): the hits are re-ordered by the local
decision model `local/nemotron-decision-8b` through LM Studio's `/v1/systemone`: ONE `choice`
question over all hits ("which note is most relevant?"), ranked by its per-hit probabilities. One
choice is about 1 s for 20 hits; one `noul` per hit was about 16 s. It only re-orders: no
hit is ever dropped, and its probabilities (uncalibrated) are never a cutoff. The endpoint must be
plain http on loopback and the model a `local/` name, or the rerank is skipped. Any failure keeps
Prism's order. Never a hosted model: Personal notes may reach this step.
"""
from __future__ import annotations

import json
import logging
import os
import urllib.error
import urllib.parse
import urllib.request

logger = logging.getLogger("omni-bridge")

NAME = "omni_semantic_search"
HOOK = "/api/omni/hooks/search/semantic"
MAX_QUERY = 1000
MAX_LIMIT = 20
DEFAULT_LIMIT = 8
RERANK_DEFAULT_URL = "http://127.0.0.1:1234/v1/systemone"
RERANK_DEFAULT_MODEL = "local/nemotron-decision-8b"
_LOOPBACK = frozenset({"127.0.0.1", "localhost", "::1"})

SCHEMA = {
    "name": NAME,
    "description": (
        "Search the owner's vault by MEANING (semantic + keyword, ranked), not just exact words. Use it to "
        "find notes, emails, chats, meetings or people related to a topic when you don't know their exact "
        "wording or path. Returns note ids, paths, titles and short snippets; read a whole note with the "
        "vault tools (query-notes by id). Read only: it sends nothing and changes nothing."
    ),
    "parameters": {
        "type": "object",
        "additionalProperties": False,
        "required": ["query"],
        "properties": {
            "query": {"type": "string", "minLength": 1, "maxLength": MAX_QUERY,
                      "description": "What to look for, in plain words (a question or a topic)."},
            "limit": {"type": "integer", "minimum": 1, "maximum": MAX_LIMIT,
                      "description": "How many results (default %d, at most %d)." % (DEFAULT_LIMIT, MAX_LIMIT)},
        },
    },
}


def _err(msg: str) -> str:
    return json.dumps({"error": "omni_semantic_search: " + msg})


def _clean_args(args):
    """(query, limit) or an error string. Checked here so a bad call costs no request."""
    if not isinstance(args, dict):
        return "arguments must be an object."
    extra = sorted(set(args) - {"query", "limit"})
    if extra:
        return "unknown argument(s): %s." % ", ".join(extra)
    query = args.get("query")
    if not isinstance(query, str) or not query.strip():
        return "query is required."
    query = query.strip()
    if len(query) > MAX_QUERY:
        return "query is longer than %d characters." % MAX_QUERY
    limit = args.get("limit", DEFAULT_LIMIT)
    if isinstance(limit, bool) or not isinstance(limit, int) or limit < 1:
        return "limit must be a positive whole number."
    return query, min(limit, MAX_LIMIT)


def _result(hit) -> dict | None:
    if not isinstance(hit, dict) or not isinstance(hit.get("id"), str):
        return None
    out = {"id": hit["id"]}
    for k in ("path", "title", "snippet"):
        v = hit.get(k)
        out[k] = v if isinstance(v, str) else None
    score = hit.get("score")
    out["score"] = score if isinstance(score, (int, float)) and not isinstance(score, bool) else None
    return out


# ── optional local rerank ───────────────────────────────────────────────────

def _rerank_target():
    """(url, model) when the rerank is switched on and safe, else None."""
    if os.environ.get("OMNI_SEARCH_RERANK", "").strip().lower() != "nemotron":
        return None
    url = (os.environ.get("OMNI_SEARCH_RERANK_URL", "") or RERANK_DEFAULT_URL).strip()
    model = (os.environ.get("OMNI_SEARCH_RERANK_MODEL", "") or RERANK_DEFAULT_MODEL).strip()
    try:
        u = urllib.parse.urlsplit(url)
        host = (u.hostname or "").lower()
    except ValueError:
        return None
    if u.scheme != "http" or host not in _LOOPBACK or u.username or u.password or u.query or u.fragment:
        logger.warning("omni-bridge: search rerank skipped (endpoint is not plain http on loopback)")
        return None
    if not model.startswith("local/"):
        logger.warning("omni-bridge: search rerank skipped (model is not a local/ name)")
        return None
    return url, model


def _choice_probabilities(answer, n: int):
    """Per-candidate probabilities from one `choice` answer, or None if any is missing or bad."""
    if not isinstance(answer, dict):
        return None
    probs = answer.get("probabilities")
    if not isinstance(probs, dict):
        return None
    out = []
    for i in range(n):
        v = probs.get("h%d" % i)
        if not isinstance(v, (int, float)) or isinstance(v, bool):
            return None
        out.append(float(v))
    return out


def rerank(query: str, results: list, opener=None, timeout: float = 20.0):
    """Re-order `results` by the local decision model. Returns (results, reranked?). Never drops one.

    One `choice` question over all candidates, ranked by its per-option probabilities. The model
    reads the whole input once per question, so one choice costs about 1 s for 20 candidates where
    20 separate yes/no questions cost about 16 s (measured 2026-12-20, Studio, Nemotron Decision 8B).
    """
    target = _rerank_target()
    if not target or len(results) < 2:
        return results, False
    url, model = target
    lines = ["Search query: %s" % query, "", "Candidate notes:"]
    criteria = {}
    for i, r in enumerate(results):
        qid = "h%d" % i
        lines.append("[%s] %s: %s" % (qid, r.get("title") or r.get("path") or r["id"], (r.get("snippet") or "")[:400]))
        criteria[qid] = "Note [%s]" % qid
    questions = {"best": {"type": "choice",
                          "instructions": "Which candidate note is most relevant to the search query?",
                          "criteria": criteria}}
    body = json.dumps({"model": model, "state": "\n".join(lines), "questions": questions}).encode("utf-8")
    req = urllib.request.Request(url, data=body, method="POST", headers={"Content-Type": "application/json"})
    opener = opener or urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=timeout) as res:
            answers = json.loads(res.read(1024 * 1024).decode("utf-8")).get("answers")
    except Exception as e:
        status = getattr(e, "code", None)
        logger.warning("omni-bridge: search rerank failed (%s%s); Prism's order kept",
                       type(e).__name__, " %s" % status if isinstance(status, int) else "")
        return results, False
    if not isinstance(answers, dict):
        return results, False
    probs = _choice_probabilities(answers.get("best"), len(results))
    if probs is None:
        return results, False
    order = sorted(range(len(results)), key=lambda i: (-probs[i], i))  # stable: ties keep Prism's order
    return [results[i] for i in order], True


# ── the tool ─────────────────────────────────────────────────────────────────

def handle(args, post) -> str:
    """Never raises. `post` is the bridge's `_post(path, body, timeout)` → (status, dict | None)."""
    try:
        cleaned = _clean_args(args)
        if isinstance(cleaned, str):
            return _err(cleaned)
        query, limit = cleaned
        status, body = post(HOOK, {"query": query, "limit": limit}, timeout=30)
        if status == 0:
            return _err("Prism is not reachable from this Hermes; use the vault's full-text search instead.")
        if status == 404:
            return _err("this Prism has no semantic search hook yet (deploy the Prism change first).")
        if status != 200 or not isinstance(body, dict) or not isinstance(body.get("results"), list):
            return _err("search failed (HTTP %s); use the vault's full-text search instead." % status)
        results = [r for r in (_result(h) for h in body["results"]) if r]
        results, reranked = rerank(query, results)
        return json.dumps({"results": results, "count": len(results), "reranked": reranked}, ensure_ascii=False)
    except Exception as e:  # a tool never raises into the agent loop
        logger.warning("omni-bridge: omni_semantic_search failed (%s)", type(e).__name__)
        return _err("search failed.")


def register(ctx, post, available) -> None:
    ctx.register_tool(name=NAME, toolset="omni", schema=SCHEMA,
                      handler=lambda args, **_kw: handle(args, post), check_fn=available, emoji="🔎")
