"""A refused skill_manage change to a REPO skill, turned into a self-ship (scripts/omni_ship.py).

The skills in the agent repo (`hermes/skills/`, loaded by Hermes through `skills.external_dirs`) are code: the
production checkout they live in is a clean, tagged checkout that only deploys and the ship job move. A turn that
changes one — mostly Hermes' own background review after a run — is refused by the guard (self.skill-repo).
Instead of only keeping the wish as a proposal, the guard makes the exact edit into a commit on top of main and
leaves the ordinary ship request the omni-self-improve skill would leave:

    ~/omni-workspace/.ship/<id>.bundle    the commit (origin/main..skill-ship)
    ~/omni-workspace/.ship/<id>.json      {"title", "why", "skill_change": the exact call}

The ship job then runs the whole suite, pushes to main, tags it, moves the production checkout and tells the owner
on Telegram with the undo. Skill text is not in omni_ship.CORE, so it ships without a pull request.

What this never does: write the production checkout. Its objects are only READ (a throwaway bare repository in the
ship folder borrows them through `objects/info/alternates`); the new blobs, tree and commit live in that throwaway
repository until the bundle is written, then it is deleted.

What is not shipped (NotShippable → the caller keeps the change as a proposal in .skill-proposals instead):
- `delete` of a repo skill: removing a skill from every surface (Telegram, Buzz, Claude) is the owner's call, and
  Hermes' curator only deletes to consolidate, expecting its own recoverable archive — the repo has none;
- a file under `scripts/` (code: it ships from Omni's clone, with a test) or any path outside the skill's folder;
- a patch whose `old_string` is not found exactly once in main's copy (Hermes matches fuzzily; this does not
  guess), an ambiguous or unknown skill, a skill outside `hermes/skills/`, or a result that is not a skill.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import time
from typing import Dict, List, Optional, Tuple

from . import paths

SHIP = ".ship"
SKILLS_REL = "hermes/skills"
#: Actions shipped as they are. `delete` is deliberately absent (see the module docstring).
SHIPPABLE = ("create", "patch", "edit", "write_file", "remove_file")
#: Supporting-file folders a skill change may touch (Hermes' own rule, minus scripts/: code is not shipped from here).
SUPPORT_DIRS = ("references", "templates", "assets")
MAX_FILE = 256 * 1024
GIT_TIMEOUT = 20
IDENT = {"GIT_AUTHOR_NAME": "Omni", "GIT_AUTHOR_EMAIL": os.environ.get("OMNI_AGENT_EMAIL") or "omni@localhost",
         "GIT_COMMITTER_NAME": "Omni", "GIT_COMMITTER_EMAIL": os.environ.get("OMNI_AGENT_EMAIL") or "omni@localhost"}
_ID = re.compile(r"^[a-z0-9][a-z0-9-]{2,60}$")


class NotShippable(Exception):
    """The change cannot be prepared as a ship; the message says why (it is shown to the turn)."""


def ship_dir() -> str:
    return os.path.join(paths.default_workspace(), SHIP)


def _git_bin() -> str:
    # The Command Line Tools git first: the /usr/bin shim can be gated by a newly updated Xcode licence.
    for cand in ("/Library/Developer/CommandLineTools/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"):
        if os.access(cand, os.X_OK):
            return cand
    return shutil.which("git") or "/usr/bin/git"


def _git(gitdir: str, *args: str, stdin: Optional[bytes] = None, env: Optional[Dict[str, str]] = None) -> bytes:
    base = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": paths.HOME(), "LANG": "C", "GIT_TERMINAL_PROMPT": "0",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_DIR": gitdir}
    run = subprocess.run([_git_bin(), *args], input=stdin, capture_output=True, timeout=GIT_TIMEOUT,
                         env=dict(base, **(env or {})))
    if run.returncode:
        raise NotShippable("git %s failed: %s" % (args[0], run.stderr.decode("utf-8", "replace").strip()[-300:]))
    return run.stdout


def _common_dir(repo: str) -> str:
    """The production checkout's git directory (read only), also when `.git` is a worktree file."""
    run = subprocess.run([_git_bin(), "-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                         capture_output=True, text=True, timeout=GIT_TIMEOUT,
                         env={"PATH": "/usr/bin:/bin", "HOME": paths.HOME(), "GIT_CONFIG_NOSYSTEM": "1",
                              "GIT_CONFIG_GLOBAL": os.devnull})
    if run.returncode or not run.stdout.strip():
        raise NotShippable("the agent repo's git directory could not be read")
    return run.stdout.strip()


def _support_path(fp) -> str:
    """A supporting file named by an op, as a clean relative path inside the skill folder."""
    if fp is None or (isinstance(fp, str) and not fp.strip()):
        return "SKILL.md"
    if not isinstance(fp, str) or fp.startswith(("/", "~")) or "\\" in fp or "\x00" in fp:
        raise NotShippable("file_path %r is not a path inside the skill" % (fp,))
    norm = os.path.normpath(fp).replace(os.sep, "/")
    parts = norm.split("/")
    if norm == "SKILL.md":
        return norm
    if ".." in parts or norm.startswith(".") or len(parts) < 2:
        raise NotShippable("file_path %r is not a path inside the skill" % fp)
    if parts[0] == "scripts":
        raise NotShippable("%s is code: change it in your clone with a test and give it to the owner to apply" % fp)
    if parts[0] not in SUPPORT_DIRS:
        raise NotShippable("file_path %r must start with %s/" % (fp, "/, ".join(SUPPORT_DIRS)))
    return norm


def _skill_rel(op: dict, repo: str, created: Dict[str, str]) -> str:
    """`hermes/skills/<…>/<name>`: the one repo skill folder this op changes."""
    name = op.get("name")
    if not isinstance(name, str) or not name.strip():
        raise NotShippable("an operation names no skill")
    name = name.strip()
    action = str(op.get("action") or "").strip().lower()
    if action != "create" and name in created:
        return created[name]
    dirs, complete = paths.skill_dirs()
    targets, known = paths._op_targets(dict(op, file_path=None), dirs, complete)
    if not known:
        raise NotShippable("the skill %s could not be located" % name)
    roots = sorted({t for t in targets})
    skills_root = paths.real(os.path.join(repo, SKILLS_REL))
    if len(roots) != 1:
        raise NotShippable("the skill %s is %s" % (name, "found in more than one place" if roots else "not found"))
    if not paths.in_roots(roots[0], [skills_root]) or roots[0] == skills_root:
        raise NotShippable("the skill %s is not in the agent repo's %s/" % (name, SKILLS_REL))
    rel = os.path.relpath(roots[0], paths.real(repo)).replace(os.sep, "/")
    if action == "create":
        created[name] = rel
    return rel


def _plan(ops: List[dict], repo: str) -> List[Tuple[str, str, dict]]:
    """(action, repo-relative file, op) per operation, or NotShippable."""
    out, created = [], {}
    for op in ops:
        action = str(op.get("action") or "").strip().lower()
        if action == "delete":
            raise NotShippable("deleting a repo skill is the owner's decision, not a background lesson")
        if action not in SHIPPABLE:
            raise NotShippable("unknown skill_manage action %r" % action)
        rel = _skill_rel(op, repo, created)
        if action in ("create", "edit"):
            fp = "SKILL.md"
        elif action in ("write_file", "remove_file"):
            if not (isinstance(op.get("file_path"), str) and op["file_path"].strip()):
                raise NotShippable("%s needs a file_path" % action)
            fp = _support_path(op.get("file_path"))
        else:
            fp = _support_path(op.get("file_path"))
        out.append((action, rel + "/" + fp, op))
    return out


def _text(value, what: str) -> str:
    if not isinstance(value, str):
        raise NotShippable("%s is missing" % what)
    if len(value.encode("utf-8")) > MAX_FILE:
        raise NotShippable("%s is larger than %d KB" % (what, MAX_FILE // 1024))
    return value


def _apply(plan, read) -> Dict[str, Optional[str]]:
    """The new content (None = removed) of every file the plan touches, starting from main's copy via `read`."""
    files: Dict[str, Optional[str]] = {}

    def current(path):
        if path not in files:
            files[path] = read(path)
        return files[path]

    for action, path, op in plan:
        if action == "patch" and op.get("content") and (op.get("old_string") is not None or op.get("new_string") is not None):
            raise NotShippable("a patch is either content or old_string/new_string, not both")   # Hermes refuses it too
        if action == "create":
            if current(path) is not None:
                raise NotShippable("%s already exists on main" % path)
            files[path] = _text(op.get("content"), "the new skill's content")
        elif action == "edit" or (action == "patch" and op.get("content") and op.get("old_string") is None):
            if current(path) is None:
                raise NotShippable("%s does not exist on main" % path)
            files[path] = _text(op.get("content"), "the rewritten skill")
        elif action == "patch":
            text, old, new = current(path), op.get("old_string"), op.get("new_string")
            if text is None:
                raise NotShippable("%s does not exist on main" % path)
            if not isinstance(old, str) or not old or not isinstance(new, str):
                raise NotShippable("a patch needs old_string and new_string")
            n = text.count(old)
            if n == 0:
                raise NotShippable("the text to replace is not in main's copy of %s (main may differ from what was "
                                   "read)" % path)
            if n > 1 and not op.get("replace_all"):
                raise NotShippable("the text to replace occurs %d times in %s" % (n, path))
            files[path] = _text(text.replace(old, new) if op.get("replace_all") else text.replace(old, new, 1), path)
        elif action == "write_file":
            files[path] = _text(op.get("file_content"), path)
        elif action == "remove_file":
            if current(path) is None:
                raise NotShippable("%s does not exist on main" % path)
            files[path] = None
    for path, text in files.items():
        if path.endswith("/SKILL.md") and text is not None and not paths._frontmatter_name_text(text):
            raise NotShippable("%s would no longer start with front matter naming the skill" % path)
    return files


def _ship_id(ops: List[dict]) -> str:
    names = sorted({str(op.get("name") or "").strip() for op in ops if str(op.get("name") or "").strip()})
    slug = re.sub(r"[^a-z0-9]+", "-", "-".join(names).lower()).strip("-")[:34].strip("-") or "skill"
    digest = hashlib.sha256(json.dumps(ops, sort_keys=True, ensure_ascii=False, default=str).encode("utf-8")).hexdigest()
    rid = "skill-%s-%s" % (slug, digest[:12])
    if not _ID.match(rid):
        raise NotShippable("no valid ship id for %r" % names)
    return rid


def _gist(plan, files) -> str:
    """What changed, in a few lines for the owner's Telegram note."""
    out = []
    for action, path, op in plan:
        if action == "patch" and op.get("old_string") is not None:
            out.append('%s: "%s" -> "%s"' % (path, _short(op.get("old_string"), 160), _short(op.get("new_string"), 400)))
        elif action == "remove_file":
            out.append("%s: removed" % path)
        else:
            out.append("%s: %s (%d chars)" % (path, "new" if action in ("create", "write_file") else "rewritten",
                                               len(files.get(path) or "")))
    return "\n".join(out)


def _short(text, n: int) -> str:
    t = re.sub(r"\s+", " ", str(text or "")).strip()
    return t if len(t) <= n else t[: n - 1] + "…"


def _existing(folder: str, rid: str) -> Optional[dict]:
    """An earlier request with this id (the same exact change): its status, or None."""
    if not os.path.exists(os.path.join(folder, rid + ".json")):
        return None
    try:
        with open(os.path.join(folder, rid + ".result.json"), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"status": "waiting"}


def queue(args, *, origin: str = "turn", repo: Optional[str] = None, folder: Optional[str] = None) -> dict:
    """Turn one skill_manage call into a ship request. Returns {"id", "status": "queued"|"waiting"|"shipped",
    "files", "request"}; raises NotShippable when it cannot be prepared (the caller keeps a proposal instead)."""
    ops = paths.skill_manage_ops(args if isinstance(args, dict) else {})
    if not ops:
        raise NotShippable("the call carries no operations")
    repo = paths.real(repo or paths.repo_root())
    if not os.path.isfile(os.path.join(repo, "scripts", "omni_ship.py")):
        # This repository ships no job that would pick the request up, so never tell a turn that one will.
        raise NotShippable("this install has no ship job; the change waits for the owner")
    folder = folder or ship_dir()
    plan = _plan(ops, repo)
    rid = _ship_id(ops)
    earlier = _existing(folder, rid)
    if earlier is not None:
        status = str(earlier.get("status") or "")
        if status in ("waiting", "shipped"):
            return {"id": rid, "status": status, "files": sorted({p for _a, p, _o in plan}),
                    "request": os.path.join(folder, rid + ".json")}
        raise NotShippable("this same change was shipped before as %s and ended %s" % (rid, status or "unknown"))

    common = _common_dir(repo)
    os.makedirs(folder, mode=0o700, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix=".skill-ship-", dir=folder)
    try:
        g = os.path.join(tmp, "g")
        _git(g, "init", "-q", "--bare", g)
        with open(os.path.join(g, "objects", "info", "alternates"), "w", encoding="utf-8") as f:
            f.write(os.path.join(common, "objects") + "\n")
        # main as the production checkout last fetched it (the ship job keeps it current, and rebases if it moved)
        base = _git(common, "rev-parse", "--verify", "-q", "refs/remotes/origin/main^{commit}").decode().strip()
        _git(g, "update-ref", "refs/remotes/origin/main", base)
        modes: Dict[str, str] = {}

        def read(path):
            line = _git(g, "ls-tree", base, "--", path).decode("utf-8", "replace").strip()
            if not line:
                return None
            meta = line.split("\t", 1)[0].split()
            if meta[1] != "blob" or meta[0] not in ("100644", "100755"):
                raise NotShippable("%s is not a plain file on main" % path)
            modes[path] = meta[0]
            try:
                return _git(g, "cat-file", "blob", meta[2]).decode("utf-8")
            except UnicodeDecodeError:
                raise NotShippable("%s is not text" % path)

        files = _apply(plan, read)
        changed = {p: t for p, t in files.items() if t != read(p)}
        if not changed:
            return {"id": rid, "status": "on-main", "files": sorted(files), "request": ""}
        index = {"GIT_INDEX_FILE": os.path.join(tmp, "index")}
        _git(g, "read-tree", base, env=index)
        entries = []        # --index-info works without a work tree: mode 0 removes the path
        for path, text in sorted(changed.items()):
            if text is None:
                entries.append("0 %s\t%s" % ("0" * len(base), path))
            else:
                blob = _git(g, "hash-object", "-w", "--stdin", stdin=text.encode("utf-8")).decode().strip()
                entries.append("%s %s\t%s" % (modes.get(path, "100644"), blob, path))
        _git(g, "update-index", "--index-info", stdin=("\n".join(entries) + "\n").encode("utf-8"), env=index)
        tree = _git(g, "write-tree", env=index).decode().strip()
        names = sorted({str(op.get("name")).strip() for op in ops})
        title = ("Skill %s: lesson from Omni's %s" % (", ".join(names), origin))[:120]
        gist = _gist(plan, changed)
        msg = "%s\n\nMade with skill_manage by Omni's %s; the guard turned it into this ship instead of editing the " \
              "production checkout.\n\n%s\n" % (title, origin, gist)
        commit = _git(g, "commit-tree", tree, "-p", base, stdin=msg.encode("utf-8"), env=IDENT).decode().strip()
        _git(g, "update-ref", "refs/heads/skill-ship", commit)
        bundle_tmp = os.path.join(tmp, "change.bundle")
        _git(g, "bundle", "create", "-q", bundle_tmp, "origin/main..skill-ship")
        why = ("Omni's %s changed the repo skill %s with skill_manage. The production checkout is never edited in "
               "place, so the exact edit ships through the tests instead.\n%s" % (origin, ", ".join(names), gist))[:2000]
        request = {"title": title, "why": why, "source": "skill_manage", "origin": origin,
                   "at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                   "skill_change": {"operations": [{k: (v[:65536] if isinstance(v, str) else v) for k, v in op.items()}
                                                   for op in ops]}}
        # The bundle first: the ship job picks a request up by its .json.
        os.replace(bundle_tmp, os.path.join(folder, rid + ".bundle"))
        part = os.path.join(folder, rid + ".json.part")
        with open(part, "w", encoding="utf-8") as f:
            json.dump(request, f, ensure_ascii=False, indent=1)
        os.replace(part, os.path.join(folder, rid + ".json"))
        return {"id": rid, "status": "queued", "files": sorted(changed), "request": os.path.join(folder, rid + ".json")}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
