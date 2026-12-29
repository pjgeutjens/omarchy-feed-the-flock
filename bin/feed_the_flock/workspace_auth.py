"""Private bootstrap and authentication for the loopback workspace."""

from __future__ import annotations

import contextlib
import html
import os
import secrets
import stat
from http.cookies import SimpleCookie
from pathlib import Path

from .common import STATE_DIR, WORKSPACE_HOST, WORKSPACE_PORT

COOKIE = "feed_the_flock_session"


@contextlib.contextmanager
def private_directory():
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor = os.open(STATE_DIR, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(descriptor)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise ValueError(
                "workspace state directory must be user-owned and mode 0700"
            )
        yield descriptor
    finally:
        os.close(descriptor)


def private_write(name: str, data: bytes) -> None:
    with private_directory() as directory:
        temporary = ".workspace-" + secrets.token_hex(16)
        descriptor = os.open(
            temporary,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600,
            dir_fd=directory,
        )
        try:
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
        finally:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(temporary, dir_fd=directory)


def read_token() -> str:
    with private_directory() as directory:
        descriptor = os.open(
            "workspace-token",
            os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
            dir_fd=directory,
        )
        with os.fdopen(descriptor, "rb") as stream:
            info = os.fstat(stream.fileno())
            if (
                not stat.S_ISREG(info.st_mode)
                or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) != 0o600
            ):
                raise ValueError("unsafe workspace token file")
            token = stream.read(129).decode("ascii")
    if len(token) != 64 or any(c not in "0123456789abcdef" for c in token):
        raise ValueError("invalid workspace token")
    return token


def create_session() -> str:
    token = secrets.token_hex(32)
    private_write("workspace-token", token.encode("ascii"))
    action = f"http://{WORKSPACE_HOST}:{WORKSPACE_PORT}/session"
    # The credential stays in this private file, never in the browser's argv,
    # an HTTP URL, a referrer, console output, or web storage.
    page = f"""<!doctype html><meta charset="utf-8"><meta name="referrer" content="no-referrer">
<title>Opening Feed the Flock</title><form method="post" action="{html.escape(action, quote=True)}">
<input type="hidden" name="token" value="{token}"><input type="hidden" name="bucket" value="inbox">
<button>Open workspace</button></form><script>
document.forms[0].elements.bucket.value = new URLSearchParams(location.search).get("bucket") || "inbox";
document.forms[0].submit();</script>"""
    private_write("workspace-login.html", page.encode())
    return token


def login_url(bucket_id: str) -> str:
    import urllib.parse

    return (
        (STATE_DIR / "workspace-login.html").as_uri()
        + "?bucket="
        + urllib.parse.quote(bucket_id, safe="")
    )


def authenticated(headers, token: str) -> bool:
    supplied = headers.get("Authorization", "")
    if supplied.startswith("Bearer "):
        supplied = supplied[7:]
    else:
        try:
            cookies = SimpleCookie(headers.get("Cookie", ""))
            supplied = cookies[COOKIE].value if COOKIE in cookies else ""
        except Exception:
            supplied = ""
    return supplied.isascii() and secrets.compare_digest(supplied, token)


def listener_owned() -> bool:
    owners = []
    for name in ("tcp", "tcp6"):
        try:
            # Fixed kernel-owned procfs tables, bounded before retention.
            with (Path("/proc/net") / name).open("rb") as stream:
                payload = stream.read(2 * 1024 * 1024 + 1)
            if len(payload) > 2 * 1024 * 1024:
                return False
            lines = payload.decode("ascii").splitlines()[1:]
        except OSError:
            return False
        for line in lines:
            fields = line.split()
            if (
                len(fields) > 7
                and fields[3] == "0A"
                and int(fields[1].rsplit(":", 1)[1], 16) == WORKSPACE_PORT
            ):
                owners.append(int(fields[7]))
    return bool(owners) and all(owner == os.getuid() for owner in owners)
