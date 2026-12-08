#!/usr/bin/env python3
"""Automated test suite for HPC setup, transfer, backup, and SSH helper scripts."""

from __future__ import annotations

import hashlib
import http.server
import os
from pathlib import Path
import socketserver
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts" / "transfer"))
import download_from_filemail as dfm  # noqa: E402


class RangeHTTPRequestHandler(http.server.BaseHTTPRequestHandler):
    """HTTP server supporting HTTP/1.1 keep-alive and byte Range requests."""

    protocol_version = "HTTP/1.1"
    root_dir: Path
    support_ranges: bool = True
    per_chunk_delay: float = 0.0

    def log_message(self, format, *args):  # noqa: A002
        pass

    def do_GET(self):
        rel = self.path.lstrip("/").split("?", 1)[0]
        target = self.root_dir / rel
        if not target.is_file():
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        data = target.read_bytes()
        size = len(data)
        range_hdr = self.headers.get("Range")

        try:
            if self.support_ranges and range_hdr and range_hdr.startswith("bytes="):
                spec = range_hdr[len("bytes="):]
                start_s, end_s = spec.split("-", 1)
                start = int(start_s) if start_s else 0
                end = int(end_s) if end_s else size - 1
                if start >= size:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                end = min(end, size - 1)
                body = data[start : end + 1]
                if self.per_chunk_delay > 0:
                    time.sleep(self.per_chunk_delay)
                self.send_response(206)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            else:
                if self.per_chunk_delay > 0:
                    time.sleep(self.per_chunk_delay)
                self.send_response(200)
                if self.support_ranges:
                    self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(size))
                self.end_headers()
                self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class TestSyntax(unittest.TestCase):
    def test_all_shell_scripts_parse(self):
        scripts = list((REPO_ROOT / "scripts").rglob("*.sh")) + list(
            (REPO_ROOT / "skills").rglob("*.sh")
        )
        self.assertGreater(len(scripts), 0)
        for script in scripts:
            res = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"bash -n failed for {script}: {res.stderr}")

    def test_all_python_scripts_compile(self):
        scripts = list((REPO_ROOT / "scripts").rglob("*.py"))
        self.assertGreater(len(scripts), 0)
        for script in scripts:
            res = subprocess.run(
                [sys.executable, "-m", "py_compile", str(script)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"py_compile failed for {script}: {res.stderr}")


class TestFilemailDownloader(unittest.TestCase):
    def test_parse_page_id(self):
        self.assertEqual(dfm.parse_page_id("https://uni.filemail.com/t/abc123"), "t/abc123")
        self.assertEqual(dfm.parse_page_id("https://uni.filemail.com/d/xyz_99"), "d/xyz_99")
        self.assertEqual(dfm.parse_page_id("r/rec-1"), "r/rec-1")
        self.assertEqual(dfm.parse_page_id("bareTrack"), "t/bareTrack")
        with self.assertRaises(SystemExit):
            dfm.parse_page_id("https://uni.filemail.com/bad/path!")

    def test_safe_target_path_blocks_traversal(self):
        with tempfile.TemporaryDirectory() as td:
            ok = dfm.safe_target_path(td, "sub/sample 1.fastq.gz")
            self.assertTrue(ok.startswith(os.path.abspath(td) + os.sep))
            with self.assertRaises(ValueError):
                dfm.safe_target_path(td, "../../etc/passwd")
            with self.assertRaises(ValueError):
                dfm.safe_target_path(td, "../outside.txt")

    def test_segmented_and_small_downloads_with_resume_and_force(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            srv_dir = td_path / "srv"
            out_dir = td_path / "out"
            srv_dir.mkdir()
            out_dir.mkdir()

            big_data = os.urandom(2 * 1024 * 1024 + 12345)
            (srv_dir / "big.bin").write_bytes(big_data)
            small_data = b"hello filemail" * 100
            (srv_dir / "nested").mkdir()
            (srv_dir / "nested" / "small.txt").write_bytes(small_data)
            (srv_dir / "empty.bin").write_bytes(b"")

            class Handler(RangeHTTPRequestHandler):
                root_dir = srv_dir
                support_ranges = True
                per_chunk_delay = 0.0

            srv = ThreadedHTTPServer(("127.0.0.1", 0), Handler)
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                # Segmented range download
                fi_big = {
                    "filename": "big.bin",
                    "filesize": len(big_data),
                    "downloadurl": f"http://127.0.0.1:{port}/big.bin",
                }
                ok = dfm.download_one(
                    1, 3, fi_big, str(out_dir), False,
                    splits=4, split_threshold=256 * 1024, chunk_size=256 * 1024, backend="native"
                )
                self.assertTrue(ok)
                self.assertEqual((out_dir / "big.bin").read_bytes(), big_data)
                self.assertFalse((out_dir / "big.bin.part.json").exists())

                # Nested small file
                fi_small = {
                    "filename": "nested/small.txt",
                    "filesize": len(small_data),
                    "downloadurl": f"http://127.0.0.1:{port}/nested/small.txt",
                }
                self.assertTrue(dfm.download_one(2, 3, fi_small, str(out_dir), False, backend="native"))
                self.assertEqual((out_dir / "nested" / "small.txt").read_bytes(), small_data)

                # Zero-byte file (regression test for ZeroDivisionError)
                fi_empty = {
                    "filename": "empty.bin",
                    "filesize": 0,
                    "downloadurl": f"http://127.0.0.1:{port}/empty.bin",
                }
                self.assertTrue(dfm.download_one(3, 3, fi_empty, str(out_dir), False, backend="native"))
                self.assertEqual((out_dir / "empty.bin").stat().st_size, 0)

                # --force must actually re-download even when existing file size matches
                (out_dir / "nested" / "small.txt").write_bytes(b"X" * len(small_data))
                self.assertTrue(dfm.download_one(2, 3, fi_small, str(out_dir), True, backend="native"))
                self.assertEqual((out_dir / "nested" / "small.txt").read_bytes(), small_data)
            finally:
                dfm._close_all_connections()
                srv.shutdown()
                srv.server_close()

    def test_fallback_when_server_ignores_ranges(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            srv_dir = td_path / "srv"
            out_dir = td_path / "out"
            srv_dir.mkdir()
            out_dir.mkdir()
            payload = os.urandom(600 * 1024)
            (srv_dir / "norange.bin").write_bytes(payload)

            class NoRangeHandler(RangeHTTPRequestHandler):
                root_dir = srv_dir
                support_ranges = False
                per_chunk_delay = 0.0

            srv = ThreadedHTTPServer(("127.0.0.1", 0), NoRangeHandler)
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                fi = {
                    "filename": "norange.bin",
                    "filesize": len(payload),
                    "downloadurl": f"http://127.0.0.1:{port}/norange.bin",
                }
                ok = dfm.download_one(
                    1, 1, fi, str(out_dir), False,
                    splits=4, split_threshold=128 * 1024, chunk_size=128 * 1024, backend="native"
                )
                self.assertTrue(ok)
                self.assertEqual((out_dir / "norange.bin").read_bytes(), payload)
            finally:
                dfm._close_all_connections()
                srv.shutdown()
                srv.server_close()


class TestBackupOmpVm(unittest.TestCase):
    def test_incremental_backup_and_noop_skip(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            omp_dir = td_path / "omp"
            pi_dir = td_path / "pi"
            state_dir = td_path / "state"
            repo_dir = td_path / "repo"
            pw_file = td_path / "repo.key"
            (omp_dir / "agent").mkdir(parents=True)
            (pi_dir / "agent").mkdir(parents=True)
            (omp_dir / "agent" / "config.yml").write_text("theme: dark\n")
            (pi_dir / "agent" / "auth.json").write_text('{"ok": true}\n')

            db_path = omp_dir / "agent" / "agent.db"
            con = sqlite3.connect(db_path)
            con.execute("PRAGMA journal_mode=WAL")
            con.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
            con.execute("INSERT INTO items (name) VALUES ('initial')")
            con.commit()
            con.close()

            env = os.environ.copy()
            env.update({
                "OMP_HOME": str(omp_dir),
                "PI_HOME": str(pi_dir),
                "OMP_BACKUP_STATE": str(state_dir),
                "RESTIC_REPOSITORY": str(repo_dir),
                "RESTIC_PASSWORD_FILE": str(pw_file),
            })

            script = str(REPO_ROOT / "scripts" / "setup" / "backup_omp_vm.py")
            # Run 1: initial backup creates snapshot
            subprocess.run([sys.executable, script], env=env, check=True, stdout=subprocess.DEVNULL)
            snaps1 = subprocess.check_output(
                ["restic", "snapshots", "--json"], env=env, text=True
            )
            self.assertEqual(len(__import__("json").loads(snaps1)), 1)

            # Verify stage/pi survived and DB was staged
            staged_db = state_dir / "stage" / "agent" / "agent.db"
            staged_pi = state_dir / "stage" / "pi" / "agent" / "auth.json"
            self.assertTrue(staged_db.is_file())
            self.assertTrue(staged_pi.is_file())
            db_mtime_before = staged_db.stat().st_mtime_ns
            pi_mtime_before = staged_pi.stat().st_mtime_ns

            # Run 2: unchanged -> fast no-op, does not touch staged DB or stage/pi
            subprocess.run([sys.executable, script], env=env, check=True, stdout=subprocess.DEVNULL)
            self.assertEqual(staged_db.stat().st_mtime_ns, db_mtime_before)
            self.assertEqual(staged_pi.stat().st_mtime_ns, pi_mtime_before)
            snaps2 = subprocess.check_output(
                ["restic", "snapshots", "--json"], env=env, text=True
            )
            self.assertEqual(len(__import__("json").loads(snaps2)), 1)

            # Run 3: mutate SQLite DB -> detects change and creates new snapshot
            con = sqlite3.connect(db_path)
            con.execute("INSERT INTO items (name) VALUES ('updated')")
            con.commit()
            con.close()
            subprocess.run([sys.executable, script], env=env, check=True, stdout=subprocess.DEVNULL)
            snaps3 = subprocess.check_output(
                ["restic", "snapshots", "--json"], env=env, text=True
            )
            self.assertEqual(len(__import__("json").loads(snaps3)), 2)

            # Verify restored DB contains 'updated'
            con_staged = sqlite3.connect(staged_db)
            rows = [r[0] for r in con_staged.execute("SELECT name FROM items ORDER BY id")]
            con_staged.close()
            self.assertEqual(rows, ["initial", "updated"])


class TestConnectUcloud(unittest.TestCase):
    def test_config_update_preserves_proxyjump_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            cfg = td_path / "config"
            bdir = td_path / "backups"
            cfg.write_text(
                "Host other-host\n  HostName example.org\n  User alice\n\n"
                "Host ucloud-k8s\n  HostName ssh.cloud.sdu.dk\n  User ucloud\n  Port 1111\n  ProxyJump user@jump.edu\n\n"
                "Host after-host\n  HostName after.org\n"
            )
            env = os.environ.copy()
            env["SSH_CONFIG_FILE"] = str(cfg)
            env["SSH_BACKUP_DIR"] = str(bdir)
            script = str(REPO_ROOT / "skills" / "ucloud-hpc" / "connect_ucloud.sh")

            # Update k8s port without specifying --proxyjump -> must preserve ProxyJump
            res = subprocess.run(
                ["bash", script, "-n", "k8s", "2820"],
                env=env, capture_output=True, text=True, check=True
            )
            self.assertIn("ProxyJump user@jump.edu", res.stdout)
            # Regression test: must NOT print the following Host header ("Host after-host")
            self.assertNotIn("Host after-host", res.stdout)
            text = cfg.read_text()
            self.assertIn("Port 2820", text)
            self.assertIn("ProxyJump user@jump.edu", text)
            self.assertIn("Host after-host", text)
            self.assertEqual(len(list(bdir.iterdir())), 1)

            # Second identical run -> no unnecessary backup created
            subprocess.run(
                ["bash", script, "-n", "k8s", "2820"],
                env=env, capture_output=True, text=True, check=True
            )
            self.assertEqual(len(list(bdir.iterdir())), 1)

            # --direct must clear ProxyJump
            subprocess.run(
                ["bash", script, "-n", "--direct", "k8s", "2820"],
                env=env, capture_output=True, text=True, check=True
            )
            self.assertNotIn("ProxyJump", cfg.read_text())


class TestResticWrapper(unittest.TestCase):
    def test_backup_and_restore_local(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            src = td_path / "src"
            repo = td_path / "repo"
            restored = td_path / "restored"
            pw = td_path / "pw.txt"
            src.mkdir()
            (src / "data.txt").write_text("important research data\n")
            (src / "ignore.tmp").write_text("temp\n")
            pw.write_text("super-secret-password\n")
            pw.chmod(0o600)

            env = os.environ.copy()
            env["RESTIC_SKIP_BASHRC"] = "1"
            env["RESTIC_NO_CRON"] = "1"
            env["RESTIC_CACHE_DIR"] = str(td_path / "cache")
            script = str(REPO_ROOT / "scripts" / "backup" / "restic_wrapper.sh")

            subprocess.run(
                ["bash", script, "backup", "-r", str(repo), "-s", str(src), "-p", str(pw), "--exclude", "*.tmp"],
                env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            )
            subprocess.run(
                [
                    "bash", script, "restore",
                    "-r", str(repo), "-t", str(restored), "-p", str(pw),
                    "--snapshot", f"latest:{src}",
                ],
                env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            )
            restored_file = restored / "data.txt"
            ignored_file = restored / "ignore.tmp"
            self.assertTrue(restored_file.is_file())
            self.assertEqual(restored_file.read_text(), "important research data\n")
            self.assertFalse(ignored_file.exists())


class TestTransferChecksums(unittest.TestCase):
    def test_parallel_md5_with_spaces(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            src = td_path / "my dataset"
            (src / "sub dir").mkdir(parents=True)
            (src / "file one.txt").write_bytes(b"hello world\n")
            (src / "sub dir" / "file (two).fastq.gz").write_bytes(b"binary\x00data")

            # Run the exact parallel checksum pipeline used in transfer_to_ucloud.sh
            cmd = (
                "cd \"$1\" && find . -type f -print0 | xargs -0 -r -P 4 -n 64 md5sum "
                "| sed -E 's/^([0-9a-fA-F]+)[[:space:]]+\\*?/\\1\\t/' | LC_ALL=C sort"
            )
            out = subprocess.check_output(["bash", "-c", cmd, "_", str(src)], text=True)
            lines = [line.split("\t", 1) for line in out.strip().splitlines()]
            self.assertEqual(len(lines), 2)
            by_path = {path: digest for digest, path in lines}
            self.assertEqual(
                by_path["./file one.txt"],
                hashlib.md5(b"hello world\n").hexdigest(),
            )
            self.assertEqual(
                by_path["./sub dir/file (two).fastq.gz"],
                hashlib.md5(b"binary\x00data").hexdigest(),
            )


if __name__ == "__main__":
    unittest.main()
