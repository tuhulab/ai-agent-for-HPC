#!/usr/bin/env python3
"""Create a consistent, versioned Restic backup of VM-local OMP and Pi state."""

from __future__ import annotations

import concurrent.futures as cf
import fcntl
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys
import urllib.parse
import zlib


def _stat_db(db_path: str) -> tuple[int, int, int, int, int, int]:
    st = os.lstat(db_path)
    wal_path = db_path + "-wal"
    try:
        wst = os.lstat(wal_path)
        # Treat an empty 0-byte WAL (created when SQLite opens a WAL-mode DB read-only)
        # identically to an absent WAL so read-only snapshotting never invalidates our cache.
        wal_sig = (wst.st_mtime_ns, wst.st_size, wst.st_ino) if wst.st_size > 0 else (0, 0, 0)
    except FileNotFoundError:
        wal_sig = (0, 0, 0)
    return (st.st_mtime_ns, st.st_size, st.st_ino, *wal_sig)


def _scan_tree(
    root: Path,
) -> tuple[dict[str, tuple[Path, tuple[int, int, int, int, int, int]]], list[int]]:
    """
    Single-pass os.scandir walk returning:
      - regular *.db files with their (.db + -wal) stat signatures
      - lightweight aggregate fingerprint [count, total_size, max_mtime_ns, xor_hash]
        for all non-DB entries (lets unchanged hourly runs skip spawning rsync altogether).
    """
    found_dbs: dict[str, tuple[Path, tuple[int, int, int, int, int, int]]] = {}
    root_str = str(root)
    prefix_len = len(root_str) + (0 if root_str.endswith(os.sep) else 1)

    count = 0
    total_size = 0
    max_mtime_ns = 0
    xor_mix = 0
    crc32 = zlib.crc32

    stack = [root_str]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    if entry.is_symlink():
                        st = entry.stat(follow_symlinks=False)
                        count += 1
                        if st.st_mtime_ns > max_mtime_ns:
                            max_mtime_ns = st.st_mtime_ns
                        xor_mix ^= crc32(f"L:{entry.path[prefix_len:]}:{st.st_mtime_ns}:{st.st_ino}".encode())
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        st = entry.stat(follow_symlinks=False)
                        count += 1
                        if st.st_mtime_ns > max_mtime_ns:
                            max_mtime_ns = st.st_mtime_ns
                        xor_mix ^= crc32(f"D:{entry.path[prefix_len:]}:{st.st_mtime_ns}:{st.st_ino}".encode())
                        stack.append(entry.path)
                    elif name.endswith(".db") and entry.is_file(follow_symlinks=False):
                        rel = entry.path[prefix_len:].replace(os.sep, "/")
                        found_dbs[rel] = (Path(entry.path), _stat_db(entry.path))
                    elif name.endswith(".db-wal") or name.endswith(".db-shm"):
                        continue
                    elif entry.is_file(follow_symlinks=False):
                        st = entry.stat(follow_symlinks=False)
                        count += 1
                        total_size += st.st_size
                        if st.st_mtime_ns > max_mtime_ns:
                            max_mtime_ns = st.st_mtime_ns
                        xor_mix ^= crc32(f"F:{entry.path[prefix_len:]}:{st.st_mtime_ns}:{st.st_size}:{st.st_ino}".encode())
        except PermissionError:
            continue
    return found_dbs, [count, total_size, max_mtime_ns, xor_mix]


def _fast_find_dbs(root: Path) -> dict[str, tuple[Path, tuple[int, int, int, int, int, int]]]:
    return _scan_tree(root)[0]


def snapshot_sqlite(source: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temporary = destination.with_name(f".{destination.name}.tmp")
    temporary.unlink(missing_ok=True)
    uri_path = urllib.parse.quote(str(source), safe="/")
    source_db = sqlite3.connect(f"file:{uri_path}?mode=ro", uri=True, timeout=30)
    destination_db = sqlite3.connect(temporary)
    try:
        source_db.backup(destination_db)
        result = destination_db.execute("PRAGMA quick_check").fetchone()
        if result != ("ok",):
            raise RuntimeError(f"SQLite quick_check failed for {source}: {result!r}")
    finally:
        destination_db.close()
        source_db.close()
    os.chmod(temporary, 0o600)
    for suffix in ("-wal", "-shm"):
        temporary.with_name(temporary.name + suffix).unlink(missing_ok=True)
        destination.with_name(destination.name + suffix).unlink(missing_ok=True)
    temporary.replace(destination)


def stage_tree(
    source: Path,
    destination: Path,
    *,
    prev_db_manifest: dict[str, list[int]],
    prev_tree_fp: list[int] | None = None,
    protect_dirs: tuple[str, ...] = (),
) -> tuple[bool, dict[str, list[int]], list[int]]:
    """
    Incrementally sync non-DB files via rsync (skipping rsync entirely when the
    single-pass scandir fingerprint is unchanged) and snapshot only new/modified
    SQLite DBs in parallel. Returns (changed, new_db_manifest, new_tree_fp).
    """
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)

    current_dbs, tree_fp = _scan_tree(source)
    need_rsync = prev_tree_fp is None or prev_tree_fp != tree_fp

    changed = False
    if need_rsync:
        rsync_cmd = [
            "rsync",
            "-a",
            "--delete",
            "--itemize-changes",
        ]
        for pdir in protect_dirs:
            rsync_cmd.extend(["--filter", f"P /{pdir}", "--exclude", f"/{pdir}"])
        rsync_cmd.extend(
            [
                "--exclude=*.db",
                "--exclude=*.db-wal",
                "--exclude=*.db-shm",
                f"{source}/",
                f"{destination}/",
            ]
        )
        rsync_proc = subprocess.run(rsync_cmd, check=True, stdout=subprocess.PIPE, text=True)
        changed = bool(rsync_proc.stdout.strip())

    # Remove stale staged .db files that no longer exist in source
    stale_rels = set(prev_db_manifest.keys()) - set(current_dbs.keys())
    for rel in stale_rels:
        stale_path = destination / rel
        if stale_path.exists() or stale_path.is_symlink():
            stale_path.unlink(missing_ok=True)
            changed = True

    # Determine which SQLite DBs actually changed since the last staged snapshot
    dirty: list[tuple[Path, Path]] = []
    new_manifest: dict[str, list[int]] = {}
    for rel, (src_db, sig) in current_dbs.items():
        dst_db = destination / rel
        sig_list = list(sig)
        new_manifest[rel] = sig_list
        if prev_db_manifest.get(rel) == sig_list and dst_db.is_file() and not dst_db.is_symlink():
            continue
        dirty.append((src_db, dst_db))

    if dirty:
        changed = True
        max_workers = min(len(dirty), os.cpu_count() or 4)
        if max_workers == 1:
            snapshot_sqlite(*dirty[0])
        else:
            with cf.ThreadPoolExecutor(max_workers=max_workers) as pool:
                futs = [pool.submit(snapshot_sqlite, src_db, dst_db) for src_db, dst_db in dirty]
                for fut in futs:
                    fut.result()
        # Re-stat snapshotted DBs after SQLite closes so manifest reflects exact post-snapshot state
        for rel, (src_db, _) in current_dbs.items():
            if any(d[0] == src_db for d in dirty):
                new_manifest[rel] = list(_stat_db(str(src_db)))

    return changed, new_manifest, tree_fp


def _load_json(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except Exception:
        return {}


def _save_json(path: Path, data: dict) -> None:
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(json.dumps(data, separators=(",", ":")))
    os.chmod(tmp, 0o600)
    tmp.replace(path)


def _repo_has_snapshots(repository: Path) -> bool:
    snaps_dir = repository / "snapshots"
    if not snaps_dir.is_dir():
        return False
    try:
        with os.scandir(snaps_dir) as it:
            return any(True for _ in it)
    except OSError:
        return False


def main() -> int:
    os.umask(0o077)
    home = Path.home()
    source = Path(os.environ.get("OMP_HOME", home / ".omp"))
    state = Path(os.environ.get("OMP_BACKUP_STATE", home / ".local/state/omp-backup"))
    repo_env = os.environ.get("RESTIC_REPOSITORY", "")
    pw_env = os.environ.get("RESTIC_PASSWORD_FILE", "")
    if not repo_env or not pw_env:
        raise RuntimeError("RESTIC_REPOSITORY and RESTIC_PASSWORD_FILE must be set")
    repository = Path(repo_env)
    password_file = Path(pw_env)

    if source.is_symlink():
        raise RuntimeError(f"refusing to back up symlinked OMP state: {source}")
    source = source.resolve()
    state = state.resolve()
    if source == state or source in state.parents:
        raise RuntimeError("OMP backup state must not be inside the source directory")
    if repository.is_symlink() or password_file.is_symlink():
        raise RuntimeError("Restic repository and password file must not be symlinks")
    stage = state / "stage"

    if not source.is_dir():
        raise RuntimeError(f"OMP state directory does not exist: {source}")
    if shutil.which("restic") is None or shutil.which("rsync") is None:
        raise RuntimeError("restic and rsync must be installed")

    pi_home = os.environ.get("PI_HOME", "")
    pi_source: Path | None = None
    if pi_home:
        pi = Path(pi_home)
        if pi.is_symlink():
            raise RuntimeError(f"refusing to back up symlinked Pi state: {pi}")
        if pi.is_dir():
            pi_source = pi.resolve()

    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock_path = state / "backup.lock"
    manifest_path = state / "backup_state.json"

    with lock_path.open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

        prev_state = _load_json(manifest_path)
        prev_omp_dbs = prev_state.get("omp_dbs", {})
        prev_pi_dbs = prev_state.get("pi_dbs", {})
        prev_omp_fp = prev_state.get("omp_fp")
        prev_pi_fp = prev_state.get("pi_fp")

        stage.mkdir(parents=True, exist_ok=True, mode=0o700)

        # Stage OMP and Pi concurrently; protect stage/pi so OMP rsync never wipes it!
        protect = ("pi",) if pi_source is not None else ()
        if pi_source is not None:
            with cf.ThreadPoolExecutor(max_workers=2) as pool:
                omp_fut = pool.submit(
                    stage_tree,
                    source,
                    stage,
                    prev_db_manifest=prev_omp_dbs,
                    prev_tree_fp=prev_omp_fp,
                    protect_dirs=protect,
                )
                pi_fut = pool.submit(
                    stage_tree,
                    pi_source,
                    stage / "pi",
                    prev_db_manifest=prev_pi_dbs,
                    prev_tree_fp=prev_pi_fp,
                )
                omp_changed, new_omp_dbs, new_omp_fp = omp_fut.result()
                pi_changed, new_pi_dbs, new_pi_fp = pi_fut.result()
            any_changed = omp_changed or pi_changed
        else:
            any_changed, new_omp_dbs, new_omp_fp = stage_tree(
                source,
                stage,
                prev_db_manifest=prev_omp_dbs,
                prev_tree_fp=prev_omp_fp,
            )
            new_pi_dbs = {}
            new_pi_fp = None

        hostname = socket.gethostname()
        repo_resolved = str(repository.resolve()) if repository.exists() else str(repository)
        force_backup = os.environ.get("OMP_BACKUP_FORCE", "0") == "1"

        # Fast-path no-op: if nothing changed and repo already has verified snapshots for this host
        if (
            not force_backup
            and not any_changed
            and prev_state.get("last_ok_repo") == repo_resolved
            and prev_state.get("last_ok_host") == hostname
            and (repository / "config").exists()
            and _repo_has_snapshots(repository)
        ):
            return 0

        repository.mkdir(parents=True, exist_ok=True, mode=0o700)
        if not password_file.exists():
            password_file.write_text(secrets.token_urlsafe(48) + "\n")
            password_file.chmod(0o600)

        env = os.environ.copy()
        env["RESTIC_REPOSITORY"] = str(repository)
        env["RESTIC_PASSWORD_FILE"] = str(password_file)
        if not (repository / "config").exists():
            subprocess.run(["restic", "--retry-lock", "5m", "init"], env=env, check=True)

        subprocess.run(
            [
                "restic",
                "--retry-lock",
                "5m",
                "backup",
                ".",
                "--host",
                hostname,
                "--tag",
                "omp-vm",
            ],
            cwd=stage,
            env=env,
            check=True,
        )
        subprocess.run(
            [
                "restic",
                "--retry-lock",
                "5m",
                "forget",
                "--host",
                hostname,
                "--tag",
                "omp-vm",
                "--keep-hourly",
                "24",
                "--keep-daily",
                "7",
                "--keep-weekly",
                "4",
            ],
            env=env,
            check=True,
        )

        _save_json(
            manifest_path,
            {
                "omp_dbs": new_omp_dbs,
                "pi_dbs": new_pi_dbs,
                "omp_fp": new_omp_fp,
                "pi_fp": new_pi_fp,
                "last_ok_repo": str(repository.resolve()),
                "last_ok_host": hostname,
            },
        )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BlockingIOError:
        print("OMP backup already running", file=sys.stderr)
        raise SystemExit(0)
    except Exception as error:
        print(f"OMP backup failed: {error}", file=sys.stderr)
        raise SystemExit(1)
