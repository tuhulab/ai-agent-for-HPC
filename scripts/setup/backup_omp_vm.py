#!/usr/bin/env python3
"""Create a consistent, versioned Restic backup of VM-local OMP and Pi state."""

from __future__ import annotations

import fcntl
import os
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys


def run(*args: str, cwd: Path | None = None) -> None:
    subprocess.run(args, cwd=cwd, check=True)


def stage_tree(source: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)
    run(
        "rsync",
        "-a",
        "--delete",
        "--delete-excluded",
        "--exclude=*.db",
        "--exclude=*.db-wal",
        "--exclude=*.db-shm",
        f"{source}/",
        f"{destination}/",
    )
    for database in sorted(source.rglob("*.db")):
        if database.is_file() and not database.is_symlink():
            snapshot_sqlite(database, destination / database.relative_to(source))


def snapshot_sqlite(source: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temporary = destination.with_name(f".{destination.name}.tmp")
    temporary.unlink(missing_ok=True)
    source_db = sqlite3.connect(f"file:{source}?mode=ro", uri=True, timeout=30)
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


def main() -> int:
    os.umask(0o077)
    home = Path.home()
    source = Path(os.environ.get("OMP_HOME", home / ".omp"))
    state = Path(os.environ.get("OMP_BACKUP_STATE", home / ".local/state/omp-backup"))
    stage = state / "stage"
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

    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock_path = state / "backup.lock"
    with lock_path.open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

        stage.mkdir(parents=True, exist_ok=True, mode=0o700)
        stage_tree(source, stage)

        pi_home = os.environ.get("PI_HOME", "")
        if pi_home:
            pi = Path(pi_home)
            if pi.is_symlink():
                raise RuntimeError(f"refusing to back up symlinked Pi state: {pi}")
            if pi.is_dir():
                # Staged after the OMP rsync. That rsync uses --delete and would
                # remove this directory if it ran second.
                stage_tree(pi.resolve(), stage / "pi")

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
            ["restic", "--retry-lock", "5m", "backup", ".", "--host", socket.gethostname(), "--tag", "omp-vm"],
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
                socket.gethostname(),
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
