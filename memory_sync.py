#!/usr/bin/env python3
"""Best-effort sync of Hermes memory files to an Azure snapshot endpoint.

MEMORY_SYNC_URL is either the sync base (typically ending in /hermes-sync,
trailing slash optional) or the full snapshot URL (path ending in /snapshot).
GET and PUT use that snapshot URL with Authorization: Bearer MEMORY_SYNC_TOKEN.

The body is a gzip-compressed tar and a full replacement of:
  memories/**          (regular files; MEMORY.md and USER.md live here, and so does the
                        Holographic provider's SQLite DB, memories/holographic.db; every
                        *.db under memories/ is packed from a SQLite online backup, and its
                        -wal/-shm/-journal sidecars are left out)
  state.db             (SQLite online backup when that succeeds)
  state.db-wal         (only if the backup could not be taken)
  state.db-shm         (only if the backup could not be taken)

config.yaml, .env, and auth.json are never packed. Operational failures are
logged and do not raise; pull/push/loop exit 0 so Render startup continues.

Uploads are armed only after this process's pull confirms there is no snapshot
yet or applies one. A failed GET or a snapshot that cannot be applied leaves
uploads held, so a fresh disk cannot replace remote history.
"""

from __future__ import annotations

import gzip
import io
import os
import shutil
import signal
import sqlite3
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MAX_SNAPSHOT_BYTES = 64 * 1024 * 1024
MAX_FILES = 5000
DB_NAMES = ("state.db", "state.db-wal", "state.db-shm")
# SQLite databases inside memories/ (Holographic: memories/holographic.db) are packed from an
# online backup, never as raw bytes of a live WAL database.
MEMORY_DB_SUFFIXES = (".db", ".sqlite", ".sqlite3")
MEMORY_DB_SIDECARS = ("-wal", "-shm", "-journal")
# Written only after a confirmed-empty or successfully applied pull. Push
# refuses to run without it. Not included in the snapshot archive.
RESTORE_OK_NAME = ".memory-sync-ready"
RESTORE_OK_BODY = "ok\n"
DEFAULT_INTERVAL_SECONDS = 420
HTTP_TIMEOUT_SECONDS = 20


def snapshot_url(raw: str) -> str:
    """Return the snapshot resource for a base or full snapshot URL."""
    parts = urllib.parse.urlsplit(raw.strip())
    if parts.scheme not in ("http", "https") or not parts.netloc:
        raise ValueError("MEMORY_SYNC_URL must be an absolute http(s) URL")
    if parts.username or parts.password:
        raise ValueError("MEMORY_SYNC_URL must not include userinfo")
    path = parts.path.rstrip("/")
    if not path.endswith("/snapshot"):
        path = f"{path}/snapshot"
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, path, parts.query, ""))


def _log(message: str) -> None:
    print(f"[memory-sync] {message}", flush=True)


def _credentials() -> tuple[str, str] | None:
    url = (os.environ.get("MEMORY_SYNC_URL") or "").strip()
    token = (os.environ.get("MEMORY_SYNC_TOKEN") or "").strip()
    if not url and not token:
        _log("disabled (MEMORY_SYNC_URL and MEMORY_SYNC_TOKEN unset)")
        return None
    if not url or not token:
        _log("disabled (MEMORY_SYNC_URL and MEMORY_SYNC_TOKEN must both be set)")
        return None
    try:
        return snapshot_url(url), token
    except ValueError as exc:
        _log(f"disabled ({exc})")
        return None


def _hermes_home() -> Path | None:
    raw = (os.environ.get("HERMES_HOME") or "").strip()
    path = Path(raw).expanduser() if raw else Path.home() / ".hermes"
    if not path.is_dir():
        _log(f"HERMES_HOME {path} is not a directory; skipping")
        return None
    return path


def _interval_seconds() -> int:
    raw = (os.environ.get("MEMORY_SYNC_INTERVAL_SECONDS") or "").strip()
    if not raw:
        return DEFAULT_INTERVAL_SECONDS
    try:
        value = int(raw)
    except ValueError:
        _log(f"ignoring non-integer MEMORY_SYNC_INTERVAL_SECONDS; using {DEFAULT_INTERVAL_SECONDS}")
        return DEFAULT_INTERVAL_SECONDS
    if value < 60 or value > 3600:
        clamped = max(60, min(value, 3600))
        _log(f"clamped MEMORY_SYNC_INTERVAL_SECONDS {value} to {clamped}")
        return clamped
    return value


def _request(url: str, token: str, data: bytes | None, method: str) -> tuple[int, bytes]:
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/gzip, application/x-tar",
    }
    if data is not None:
        headers["Content-Type"] = "application/gzip"
    # Do not follow redirects: a 3xx could forward the bearer token elsewhere.
    opener = urllib.request.build_opener(_NoRedirect)
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with opener.open(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
        status = getattr(resp, "status", resp.getcode())
        body = _read_capped(resp)
        return status, body


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # 3xx would forward Authorization if the client followed it.
        raise urllib.error.HTTPError(req.full_url, code, msg, headers, fp)


def _read_capped(resp) -> bytes:
    chunks: list[bytes] = []
    total = 0
    while True:
        chunk = resp.read(64 * 1024)
        if not chunk:
            break
        total += len(chunk)
        if total > MAX_SNAPSHOT_BYTES:
            raise ValueError(f"snapshot exceeds {MAX_SNAPSHOT_BYTES} bytes")
        chunks.append(chunk)
    return b"".join(chunks)


def _sqlite_backup(src: Path, dest: Path) -> bool:
    try:
        source = sqlite3.connect(src, timeout=5)
        try:
            target = sqlite3.connect(dest)
            try:
                source.backup(target)
            finally:
                target.close()
        finally:
            source.close()
        return dest.is_file() and dest.stat().st_size > 0
    except Exception as exc:
        _log(f"sqlite backup failed ({type(exc).__name__}: {exc}); copying db files")
        return False


def _regular_file(path: Path) -> bool:
    return path.is_file() and not path.is_symlink()


def build_archive(home: Path) -> bytes | None:
    """Gzip tar of memory files, or None when there is nothing safe to send."""
    buf = io.BytesIO()
    added = 0
    uncompressed = 0

    def account(size: int) -> bool:
        nonlocal uncompressed
        uncompressed += size
        if uncompressed > MAX_SNAPSHOT_BYTES:
            _log(f"snapshot would exceed {MAX_SNAPSHOT_BYTES} bytes; not uploading")
            return False
        return True

    with tempfile.TemporaryDirectory(prefix="hermes-sync-") as tmp:
        db_arc: Path | None = None
        extra_db: list[tuple[str, Path]] = []
        db_src = home / "state.db"
        if _regular_file(db_src):
            # Copy sidecars first. A failed sqlite open can unlink wal/shm, and the
            # fallback archive still needs the bytes from before that attempt.
            sidecars: list[tuple[str, Path]] = []
            for name in ("state.db-wal", "state.db-shm"):
                path = home / name
                if _regular_file(path):
                    copied = Path(tmp) / name
                    shutil.copyfile(path, copied)
                    sidecars.append((name, copied))
            backup_to = Path(tmp) / "state.db"
            if _sqlite_backup(db_src, backup_to):
                db_arc = backup_to
            else:
                db_arc = db_src
                extra_db = sidecars

        with tarfile.open(fileobj=buf, mode="w:gz") as tar:
            memories = home / "memories"
            if memories.is_dir() and not memories.is_symlink():
                all_files = sorted(p for p in memories.rglob("*") if _regular_file(p))
                memory_dbs = {p for p in all_files if p.name.endswith(MEMORY_DB_SUFFIXES)}
                backed_up: set[Path] = set()
                for path in all_files:
                    arcname = path.relative_to(home).as_posix()
                    source = path
                    if path in memory_dbs:
                        # Same rule as state.db: copy sidecars first (a failed open can
                        # unlink them), then take an online backup that includes the WAL.
                        sidecars = []
                        for suffix in MEMORY_DB_SIDECARS:
                            side = path.with_name(path.name + suffix)
                            if _regular_file(side):
                                copied = Path(tmp) / f"{len(backed_up)}-{side.name}"
                                shutil.copyfile(side, copied)
                                sidecars.append((side, copied))
                        snap = Path(tmp) / f"{len(backed_up)}-{path.name}"
                        if _sqlite_backup(path, snap):
                            source = snap
                            backed_up.add(path)
                        else:
                            for side, copied in sidecars:
                                if not account(copied.stat().st_size):
                                    return None
                                tar.add(copied, arcname=side.relative_to(home).as_posix(), recursive=False)
                                added += 1
                    elif any(path.name == d.name + s and path.parent == d.parent
                             for d in memory_dbs for s in MEMORY_DB_SIDECARS):
                        # Sidecar of a memories/ database: the backup (or the fallback above)
                        # already covers it.
                        continue
                    if not account(source.stat().st_size):
                        return None
                    tar.add(source, arcname=arcname, recursive=False)
                    added += 1
                    if added > MAX_FILES:
                        _log(f"more than {MAX_FILES} memory files; not uploading")
                        return None
            if db_arc is not None:
                if not account(db_arc.stat().st_size):
                    return None
                tar.add(db_arc, arcname="state.db", recursive=False)
                added += 1
            for name, path in extra_db:
                if not account(path.stat().st_size):
                    return None
                tar.add(path, arcname=name, recursive=False)
                added += 1

    if added == 0:
        return None
    return buf.getvalue()


def _member_parts(name: str) -> list[str] | None:
    raw = name.replace("\\", "/")
    if raw.startswith("/") or (len(raw) >= 2 and raw[1] == ":"):
        return None
    parts: list[str] = []
    for part in raw.split("/"):
        if part in ("", "."):
            continue
        if part == ".." or len(part) > 255:
            return None
        parts.append(part)
    if not parts or len(raw) > 512:
        return None
    if parts[0] == "memories":
        return parts
    if len(parts) == 1 and parts[0] in DB_NAMES:
        return parts
    return None


def _inflate(data: bytes) -> bytes:
    """Return tar bytes, capping gzip expansion so a snapshot cannot blow RAM."""
    if data[:2] != b"\x1f\x8b":
        return data
    out = io.BytesIO()
    total = 0
    with gzip.GzipFile(fileobj=io.BytesIO(data)) as gz:
        while True:
            chunk = gz.read(64 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_SNAPSHOT_BYTES:
                raise ValueError(f"uncompressed snapshot exceeds {MAX_SNAPSHOT_BYTES} bytes")
            out.write(chunk)
    return out.getvalue()


def _open_tar(data: bytes) -> tarfile.TarFile:
    return tarfile.open(fileobj=io.BytesIO(_inflate(data)), mode="r:")


def apply_archive(home: Path, data: bytes) -> None:
    """Replace memories/ and state.db* with the archive contents."""
    if len(data) > MAX_SNAPSHOT_BYTES:
        raise ValueError(f"snapshot exceeds {MAX_SNAPSHOT_BYTES} bytes")
    with _open_tar(data) as tar:
        members = tar.getmembers()
        if len(members) > MAX_FILES:
            raise ValueError(f"snapshot has more than {MAX_FILES} members")
        planned: list[tuple[tarfile.TarInfo, list[str]]] = []
        total = 0
        for member in members:
            parts = _member_parts(member.name)
            if parts is None or member.issym() or member.islnk() or not (member.isdir() or member.isfile()):
                raise ValueError(f"rejected unsafe snapshot member {member.name!r}")
            if member.isfile():
                total += member.size
                if total > MAX_SNAPSHOT_BYTES:
                    raise ValueError(f"snapshot exceeds {MAX_SNAPSHOT_BYTES} bytes")
            planned.append((member, parts))

        staging = Path(tempfile.mkdtemp(prefix="hermes-sync-restore-"))
        try:
            for member, parts in planned:
                # extract only after the name is allowlisted; filter blocks links.
                member.name = "/".join(parts)
                tar.extract(member, path=staging, set_attrs=False, filter="data")
            _swap_tree(home / "memories", staging / "memories" if (staging / "memories").exists() else None)
            present = {name for name in DB_NAMES if _regular_file(staging / name)}
            for name in present:
                _replace_file(staging / name, home / name)
            for name in DB_NAMES:
                if name in present:
                    continue
                target = home / name
                if target.exists() and not target.is_symlink():
                    target.unlink()
                elif target.is_symlink():
                    target.unlink()
        finally:
            shutil.rmtree(staging, ignore_errors=True)


def _swap_tree(dest: Path, src: Path | None) -> None:
    parent = dest.parent
    tmp = parent / f".memories-new-{os.getpid()}"
    bak = parent / f".memories-bak-{os.getpid()}"
    if tmp.exists():
        shutil.rmtree(tmp)
    if src is not None and src.exists():
        shutil.copytree(src, tmp, symlinks=False)
    else:
        tmp.mkdir()
    for path in tmp.rglob("*"):
        if path.is_symlink():
            path.unlink()
            continue
        os.chmod(path, 0o700 if path.is_dir() else 0o600)
    os.chmod(tmp, 0o700)
    moved = False
    if dest.exists() or dest.is_symlink():
        if dest.is_symlink():
            dest.unlink()
        else:
            dest.rename(bak)
            moved = True
    try:
        tmp.rename(dest)
    except Exception:
        if moved and bak.exists() and not dest.exists():
            bak.rename(dest)
        raise
    if bak.exists():
        shutil.rmtree(bak, ignore_errors=True)


def _replace_file(src: Path, dest: Path) -> None:
    tmp = dest.with_name(f".{dest.name}.sync-{os.getpid()}")
    shutil.copyfile(src, tmp)
    os.chmod(tmp, 0o600)
    os.replace(tmp, dest)


def _restore_marker(home: Path) -> Path:
    return home / RESTORE_OK_NAME


def mark_restore_ok(home: Path) -> None:
    """Arm uploads after a confirmed-empty pull or a successful apply."""
    path = _restore_marker(home)
    if path.is_symlink():
        path.unlink()
    path.write_text(RESTORE_OK_BODY)
    try:
        os.chmod(path, 0o600)
    except OSError as exc:
        _log(f"could not chmod restore marker ({exc})")


def clear_restore_ok(home: Path) -> None:
    """Hold uploads until this boot's pull confirms remote state."""
    path = _restore_marker(home)
    if path.is_symlink() or path.exists():
        path.unlink()


def restore_ok(home: Path) -> bool:
    path = _restore_marker(home)
    if path.is_symlink() or not path.is_file():
        return False
    try:
        return path.read_text() == RESTORE_OK_BODY
    except OSError:
        return False


def pull() -> None:
    creds = _credentials()
    if creds is None:
        return
    home = _hermes_home()
    if home is None:
        return
    try:
        clear_restore_ok(home)
    except OSError as exc:
        _log(f"could not hold uploads ({exc}); not pulling")
        return
    url, token = creds
    try:
        status, body = _request(url, token, None, "GET")
    except urllib.error.HTTPError as exc:
        if exc.code in (204, 404, 410):
            mark_restore_ok(home)
            _log(f"pull {exc.code} (no snapshot yet)")
            return
        _log(f"pull failed: HTTP {exc.code}")
        return
    except Exception as exc:
        _log(f"pull failed: {type(exc).__name__}: {exc}")
        return
    if status in (204, 404, 410) or not body:
        mark_restore_ok(home)
        _log(f"pull {status} (no snapshot yet)")
        return
    if status < 200 or status >= 300:
        _log(f"pull failed: HTTP {status}")
        return
    try:
        apply_archive(home, body)
    except Exception as exc:
        _log(f"pull apply failed: {type(exc).__name__}: {exc}")
        return
    mark_restore_ok(home)
    _log(f"pull ok bytes={len(body)}")


def push() -> None:
    creds = _credentials()
    if creds is None:
        return
    home = _hermes_home()
    if home is None:
        return
    if not restore_ok(home):
        _log("push skipped (snapshot restore did not succeed this boot)")
        return
    url, token = creds
    try:
        data = build_archive(home)
    except Exception as exc:
        _log(f"push pack failed: {type(exc).__name__}: {exc}")
        return
    if not data:
        _log("push skipped (no memories or state.db)")
        return
    try:
        status, _body = _request(url, token, data, "PUT")
    except urllib.error.HTTPError as exc:
        _log(f"push failed: HTTP {exc.code}")
        return
    except Exception as exc:
        _log(f"push failed: {type(exc).__name__}: {exc}")
        return
    if status < 200 or status >= 300:
        _log(f"push failed: HTTP {status}")
        return
    _log(f"push ok status={status} bytes={len(data)}")


def loop() -> None:
    def _stop(signum, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    if _credentials() is None:
        return
    home = _hermes_home()
    if home is None or not restore_ok(home):
        _log("push loop not started (snapshot restore did not succeed this boot)")
        return
    interval = _interval_seconds()
    _log(f"push loop every {interval}s")
    while True:
        end = time.monotonic() + interval
        while True:
            remaining = end - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(1.0, remaining))
        push()


def main(argv: list[str]) -> int:
    if len(argv) != 1 or argv[0] not in {"pull", "push", "loop"}:
        print("usage: memory_sync.py pull|push|loop", file=sys.stderr)
        return 2
    command = argv[0]
    try:
        {"pull": pull, "push": push, "loop": loop}[command]()
    except SystemExit:
        raise
    except Exception as exc:
        _log(f"{command} failed: {type(exc).__name__}: {exc}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except SystemExit as exc:
        code = exc.code
        sys.exit(0 if code is None else code)
