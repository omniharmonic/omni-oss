"""Files an email draft may carry (omni_propose kinds `email` and `email-reply`).

A draft names its attachments; it never carries them. Each entry is one of:

* an Omni upload id (`u_…`): a file the owner attached in the app. Prism owns those bytes
  already; the id goes to Prism as it is.
* a staged attachment id (`da_…`): a file an earlier proposal already handed to Prism (a
  failed send is retried with the same ids, so the same bytes go out).
* a path: a file the agent made (an invoice PDF). THIS module decides whether it may be
  read at all, reads it once, and the caller hands the bytes to Prism's loopback hook. From
  there Prism owns a private copy: it checks the type from the content, records name, size
  and sha256, shows exactly that copy to the owner, and binds it into the draft's digest.
  The file the agent named is never opened again.

What a path must be, all of it checked on the file that was actually opened (the path of
the open descriptor, so a folder swapped for a link between the check and the open changes
nothing):

* inside a workspace root or a temporary directory (where an Omni turn may write),
* not a credential or private store (`paths.is_secret`): never attachable, wherever it is,
* a regular file, not a link, not a directory, not empty, within the size cap,
* named with an extension of a type that can be attached (Prism checks the content).

No imports from the plugin package: `scripts/omni_propose.py` loads this file on its own and
passes the `paths` module in.
"""

from __future__ import annotations

import os
import re
import stat
import tempfile
from typing import List, Tuple

MAX_FILES = 5
#: Together. Proton refuses a message over 25 MB and base64 adds 37%: 18 MB of files is 24.7 MB.
MAX_TOTAL_BYTES = 18_000_000
EMAIL_KINDS = ("email", "email-reply")
STAGE_PATH = "/api/omni/hooks/draft-attachments"

UPLOAD_ID = re.compile(r"^u_[A-Za-z0-9_-]{22}$")
STAGED_ID = re.compile(r"^da_[A-Za-z0-9_-]{22}$")
_UPLOAD_FILE = re.compile(r"^(u_[A-Za-z0-9_-]{22})\.[a-z0-9]{1,8}$")
#: The same types Prism's uploads accept (omni/uploads.ts). Prism decides from the content.
EXTENSIONS = ("pdf", "docx", "xlsx", "pptx", "txt", "md", "markdown", "csv", "json", "png", "jpg", "jpeg", "gif", "webp")
TYPES_WORDS = "PDF, Word, Excel, PowerPoint, text, Markdown, CSV, JSON, PNG, JPEG, GIF or WebP"


class Refused(ValueError):
    """The entry cannot be attached. The message is for the model and names no secret."""


def upload_dir() -> str:
    raw = (os.environ.get("OMNI_UPLOAD_DIR") or "").strip() or "~/omni-uploads"
    return os.path.realpath(os.path.expanduser(raw))


def roots(paths) -> List[str]:
    """Where an attachable file may live: the workspace(s) and the temporary directories."""
    out = list(paths.workspace_roots())
    for p in ("/private/tmp", "/tmp", "/private/var/folders", "/private/var/tmp", tempfile.gettempdir()):
        out.append(os.path.realpath(p))
    return sorted(set(out))


def entries(value) -> List[str]:
    """The draft's `attachments` as a checked list of strings, or raise Refused."""
    if value in (None, "", []):
        return []
    if isinstance(value, str):
        value = [value]
    if not isinstance(value, list) or not all(isinstance(v, str) and v.strip() for v in value):
        raise Refused("attachments must be a list of file paths or upload ids.")
    if len(value) > MAX_FILES:
        raise Refused("a draft can carry at most %d attachments." % MAX_FILES)
    out = [v.strip() for v in value]
    if len(set(out)) != len(out):
        raise Refused("the same attachment is listed twice.")
    return out


def as_id(entry: str) -> str:
    """The Prism id an entry stands for (`u_…`, `da_…`, or the saved path of an upload), or ""."""
    if UPLOAD_ID.match(entry) or STAGED_ID.match(entry):
        return entry
    if "\x00" in entry:
        return ""
    p = os.path.expanduser(entry)
    m = _UPLOAD_FILE.match(os.path.basename(p))
    # The app tells the agent where an upload is saved; naming that path means the upload itself.
    if m and os.path.isabs(p) and os.path.realpath(os.path.dirname(p)) == upload_dir():
        return m.group(1)
    return ""


def _fd_path(fd: int) -> str:
    """The real path of an open descriptor, or "" when the platform cannot say."""
    try:
        import fcntl
        getpath = getattr(fcntl, "F_GETPATH", None)
        if getpath is not None:  # macOS
            return os.path.realpath(fcntl.fcntl(fd, getpath, b"\0" * 1024).split(b"\0", 1)[0].decode("utf-8"))
    except Exception:
        return ""
    try:  # Linux
        return os.path.realpath(os.readlink("/proc/self/fd/%d" % fd))
    except OSError:
        return ""


def _in(path: str, places) -> bool:
    return any(path == r or path.startswith(r.rstrip("/") + "/") for r in places)


def read(entry: str, paths, budget: int = MAX_TOTAL_BYTES) -> Tuple[str, bytes]:
    """(file name, bytes) of a file the draft may attach, or raise Refused."""
    if not isinstance(entry, str) or not entry.strip() or "\x00" in entry:
        raise Refused("an attachment is a file path or an upload id.")
    given = os.path.expanduser(entry.strip())
    if not os.path.isabs(given):
        raise Refused("give the attachment's full path (%s is relative)." % os.path.basename(given)[:80])
    name = os.path.basename(given)
    where = "the workspace (%s) or a temporary directory" % paths.default_workspace()
    # The name as given, and what it resolves to: neither may be a credential or a private store.
    lexical = os.path.normpath(given)
    resolved = paths.real(given)
    if paths.is_secret(lexical) or paths.is_secret(resolved):
        raise Refused("%s is a credential or private file; it can never be attached." % name[:80])
    if os.path.islink(given):
        raise Refused("%s is a link; attach the file itself." % name[:80])
    allowed = roots(paths)
    if not _in(resolved, allowed):
        raise Refused("%s is outside %s. Write the file there first; nothing else can be attached." % (name[:80], where))
    ext = name.rsplit(".", 1)[-1].lower() if "." in name else ""
    if ext not in EXTENSIONS:
        raise Refused("%s cannot be attached: only %s files." % (name[:80], TYPES_WORDS))
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(resolved, flags)
    except OSError:
        raise Refused("%s does not exist (or is a link)." % name[:80]) from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise Refused("%s is not a regular file (a folder cannot be attached)." % name[:80])
        # What was opened, not what was named: a folder turned into a link after the checks above
        # would show here as a path outside the roots or inside a private store.
        opened = _fd_path(fd) or os.path.realpath(resolved)
        if opened != resolved or not _in(opened, allowed) or paths.is_secret(opened):
            raise Refused("%s changed while it was being read; nothing was attached." % name[:80])
        if st.st_size == 0:
            raise Refused("%s is empty." % name[:80])
        if st.st_size > budget:
            raise Refused("%s does not fit: the attachments of one email can be at most %d MB together."
                          % (name[:80], MAX_TOTAL_BYTES // 1_000_000))
        with os.fdopen(fd, "rb") as f:
            fd = -1
            data = f.read(budget + 1)
    finally:
        if fd >= 0:
            os.close(fd)
    if not data or len(data) > budget:
        raise Refused("%s is empty or does not fit in one email." % name[:80])
    return name, data
