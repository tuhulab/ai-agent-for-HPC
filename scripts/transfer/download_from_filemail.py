#!/usr/bin/env python3
"""
Download individual files from a Filemail transfer link (e.g. from
"Secure File Sharing - Filemail" pages such as https://*.filemail.com/t/<TRACK>).

Mimics the Filemail web app's API calls so no browser is needed:

  1. GET https://api.filemail.com/downloadpage/transfer?id=t/<TRACK>  -> filestoken + metadata
  2. GET https://api.filemail.com/downloadpage/files?filestoken=...   -> per-file signed URLs
  3. Downloads files using persistent HTTP/HTTPS keep-alive pools (zero process-spawn
     overhead for small files) and parallel byte-range segmented downloads via os.pwrite()
     for large files (bypassing per-TCP-stream throttling up to N*splits concurrency)
  4. Verifies each file's size against the expected size from the manifest

Usage:
  python3 download_from_filemail.py https://<org>.filemail.com/t/<TRACK>
  python3 download_from_filemail.py <TRACK>
  python3 download_from_filemail.py <URL> --concurrency 8 --splits 8 --dir /work/<FOLDER>/incoming
  python3 download_from_filemail.py <URL> --dry-run        # fetch manifest only
  python3 download_from_filemail.py <URL> --force          # re-download even if size matches

Re-running resumes interrupted/partial files at chunk granularity (native backend) or
via curl -C - (--backend curl).

Notes
-----
* The token in the URL is the only credential needed; each file URL is a
  pre-signed per-transfer link (they rotate, so we always refetch the manifest).
* `d/<transferId>` and `r/<recoveryId>` style links work too - pass the URL as-is.
* Downloads are unbounded in size (multi-100 GB transfers are normal).
"""

from __future__ import annotations

import argparse
import atexit
import concurrent.futures as cf
import fcntl
import hashlib
import http.client
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

API = "https://api.filemail.com"
HEADERS = {
    "x-api-version": "2.0",
    "source": "WebApp",
    "Accept": "application/json",
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) filemail-downloader",
}
DOWNLOAD_HEADERS = {
    "User-Agent": HEADERS["User-Agent"],
    "Connection": "keep-alive",
}

CURL = [
    "curl", "-sS", "-fL", "-C", "-",
    "--retry", "5", "--retry-delay", "5", "--retry-all-errors",
    "--connect-timeout", "30",
    "--speed-limit", "1024", "--speed-time", "60",
]

READ_BUF_SIZE = 1024 * 1024  # 1 MiB zero-copy readinto buffer
DEFAULT_SPLIT_THRESHOLD = 16 * 1024 * 1024  # 16 MiB
DEFAULT_CHUNK_SIZE = 16 * 1024 * 1024  # 16 MiB range segments for fine-grained resume
SOCKET_TIMEOUT = 60
MAX_REDIRECTS = 5

print_lock = threading.Lock()
_thread_local = threading.local()
_ssl_ctx = ssl.create_default_context()
_all_conns_lock = threading.Lock()
_all_conns: set[http.client.HTTPConnection] = set()


def _close_all_connections() -> None:
    with _all_conns_lock:
        conns = list(_all_conns)
        _all_conns.clear()
    for c in conns:
        try:
            c.close()
        except Exception:
            pass


atexit.register(_close_all_connections)


def _get_read_buf(size: int = READ_BUF_SIZE) -> bytearray:
    buf: bytearray | None = getattr(_thread_local, "buf", None)
    if buf is None or len(buf) < size:
        buf = bytearray(size)
        _thread_local.buf = buf
    return buf


def _close_thread_connections() -> None:
    pool = getattr(_thread_local, "conns", None)
    if not pool:
        return
    for conn in list(pool.values()):
        with _all_conns_lock:
            _all_conns.discard(conn)
        try:
            conn.close()
        except Exception:
            pass
    pool.clear()


def _has_proxy_env() -> bool:
    return any(
        os.environ.get(k)
        for k in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy", "ALL_PROXY")
    )


def _get_connection(scheme: str, host: str, port: int | None) -> http.client.HTTPConnection:
    """Return a thread-local keep-alive HTTP(S) connection for (scheme, host, port)."""
    pool: dict[tuple[str, str, int | None], http.client.HTTPConnection] = getattr(
        _thread_local, "conns", None
    )
    if pool is None:
        pool = {}
        _thread_local.conns = pool
    key = (scheme, host, port)
    conn = pool.get(key)
    if conn is not None and conn.sock is not None:
        return conn
    if conn is not None:
        try:
            conn.close()
        except Exception:
            pass
    if scheme == "https":
        conn = http.client.HTTPSConnection(host, port=port, timeout=SOCKET_TIMEOUT, context=_ssl_ctx)
    else:
        conn = http.client.HTTPConnection(host, port=port, timeout=SOCKET_TIMEOUT)
    conn.connect()
    if conn.sock is not None:
        try:
            conn.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
    pool[key] = conn
    with _all_conns_lock:
        _all_conns.add(conn)
    return conn


def _drop_connection(scheme: str, host: str, port: int | None) -> None:
    pool = getattr(_thread_local, "conns", None)
    if not pool:
        return
    conn = pool.pop((scheme, host, port), None)
    if conn is not None:
        with _all_conns_lock:
            _all_conns.discard(conn)
        try:
            conn.close()
        except Exception:
            pass


def _open_response(url: str, extra_headers: dict[str, str] | None = None):
    """Open an HTTP(S) response using persistent keep-alive connections, following redirects."""
    cur_url = url
    headers = dict(DOWNLOAD_HEADERS)
    if extra_headers:
        headers.update(extra_headers)

    for _ in range(MAX_REDIRECTS + 1):
        parsed = urllib.parse.urlsplit(cur_url)
        scheme = parsed.scheme.lower()
        host = parsed.hostname or ""
        port = parsed.port
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"

        # Retry once immediately if a pooled keep-alive socket was closed by the server
        for attempt in range(2):
            conn = _get_connection(scheme, host, port)
            try:
                conn.request("GET", path, headers=headers)
                resp = conn.getresponse()
                break
            except (http.client.RemoteDisconnected, http.client.BadStatusLine, BrokenPipeError, ConnectionResetError, OSError):
                _drop_connection(scheme, host, port)
                if attempt == 1:
                    raise

        if resp.status in (301, 302, 303, 307, 308):
            loc = resp.getheader("Location")
            resp.read()  # drain so connection stays reusable
            if not loc:
                return resp, (scheme, host, port)
            cur_url = urllib.parse.urljoin(cur_url, loc)
            continue
        return resp, (scheme, host, port)

    raise RuntimeError(f"Too many redirects fetching {url}")


def parse_page_id(url_or_track: str) -> str:
    """Accept 'https://host/t/abc', 't/abc', or bare 'abc' -> 't/abc' style page id."""
    s = (url_or_track or "").strip()
    m = re.match(r"https?://[^/]+/([dtr]/[A-Za-z0-9_-]+)", s)
    if m:
        return m.group(1)
    m = re.match(r"^(d|t|r)/[A-Za-z0-9_-]+$", s)
    if m:
        return s
    m = re.match(r"^[A-Za-z0-9_-]+$", s)
    if m:
        return f"t/{s}"
    raise SystemExit(f"Cannot parse Filemail link/track: {url_or_track!r}")


def safe_target_path(outdir: str, filename: str) -> str:
    """Resolve filename safely inside outdir, preventing path traversal attacks."""
    clean = filename.replace("\\", "/").lstrip("/")
    if not clean or "\x00" in clean:
        raise ValueError(f"Invalid filename from manifest: {filename!r}")
    base_abs = os.path.abspath(outdir)
    target_abs = os.path.abspath(os.path.join(base_abs, clean))
    if target_abs == base_abs or not target_abs.startswith(base_abs + os.sep):
        raise ValueError(f"Path traversal blocked for manifest entry: {filename!r}")
    return target_abs


def fetch_json(url: str) -> dict:
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def get_manifest(page_id: str) -> tuple[dict, list[dict]]:
    transfer_raw = fetch_json(f"{API}/downloadpage/transfer?id={page_id}")
    if transfer_raw.get("responsestatus") != "OK":
        raise SystemExit(
            "[ERROR] API rejected the transfer request: " + json.dumps(transfer_raw)[:500]
        )
    data = transfer_raw["data"]
    t = data["transfer"]
    files_raw = fetch_json(
        f"{API}/downloadpage/files?filestoken={urllib.parse.quote(str(data['filestoken']))}&filesLimit=1000"
    )
    if files_raw.get("responsestatus") != "OK":
        raise SystemExit(
            "[ERROR] API rejected the files request: " + json.dumps(files_raw)[:500]
        )
    files = files_raw["data"]["files"]
    total_size = t.get("size")
    if total_size is None:
        total_size = sum(int(f.get("filesize") or 0) for f in files)
    info = {
        "subject": t.get("subject", ""),
        "from": t.get("from", ""),
        "url": t.get("url"),
        "expires": time.strftime("%Y-%m-%d", time.localtime(t["expiredate"] / 1000))
        if t.get("expiredate")
        else "unknown",
        "size": total_size,
    }
    return info, files


def file_lock(name: str):
    """Advisory per-file lock so parallel script instances never clash."""
    os.makedirs(os.path.dirname(name) or ".", exist_ok=True)
    lock_path = name + ".lock"
    f = open(lock_path, "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return f
    except OSError:
        f.close()
        return None


def _stream_single(url: str, target: str, expected: int, force: bool) -> bool:
    """Download a single file with keep-alive HTTP(S) connection and Range resume."""
    if force and os.path.exists(target):
        os.remove(target)

    buf = _get_read_buf(min(READ_BUF_SIZE, max(expected, 65536)))
    mv = memoryview(buf)

    for round_no in range(1, 6):
        offset = 0
        if os.path.exists(target):
            cur = os.path.getsize(target)
            if cur > expected or round_no == 4:
                os.remove(target)
                offset = 0
            elif cur == expected and not force:
                return True
            else:
                offset = cur

        extra = {"Range": f"bytes={offset}-"} if offset > 0 else None
        key = None
        try:
            resp, key = _open_response(url, extra_headers=extra)
            if resp.status == 416 and offset == expected:
                resp.read()
                return True
            if offset > 0 and resp.status == 200:
                # Server ignored Range header; restart from 0
                offset = 0
            elif resp.status not in (200, 206):
                resp.read()
                time.sleep(min(2 ** round_no, 10))
                continue

            mode = "r+b" if offset > 0 else "wb"
            with open(target, mode) as out:
                if offset > 0:
                    out.seek(offset)
                written = offset
                while True:
                    n = resp.readinto(buf)
                    if not n:
                        break
                    out.write(mv[:n])
                    written += n
            if resp.will_close and key:
                _drop_connection(*key)
            if written == expected:
                return True
        except Exception:
            if key:
                _drop_connection(*key)
            time.sleep(min(2 ** round_no, 10))

    if os.path.exists(target):
        try:
            os.remove(target)
        except OSError:
            pass
    return False


def _download_range_chunk(
    url: str, fd: int, start: int, end: int
) -> tuple[bool, bool]:
    """
    Download inclusive byte range [start, end] into fd via os.pwrite().
    Returns (success, server_supported_ranges).
    """
    expected_len = end - start + 1
    buf = _get_read_buf(min(READ_BUF_SIZE, expected_len))
    mv = memoryview(buf)

    for attempt in range(1, 5):
        key = None
        try:
            resp, key = _open_response(url, extra_headers={"Range": f"bytes={start}-{end}"})
            if resp.status == 200:
                # Server does not support byte ranges
                _drop_connection(*key)
                return False, False
            if resp.status != 206:
                resp.read()
                time.sleep(min(2 ** attempt, 8))
                continue

            pos = start
            remaining = expected_len
            while remaining > 0:
                n = resp.readinto(buf if remaining >= len(buf) else mv[:remaining])
                if not n:
                    break
                os.pwrite(fd, mv[:n], pos)
                pos += n
                remaining -= n
            if resp.will_close and key:
                _drop_connection(*key)
            if remaining == 0:
                return True, True
        except Exception:
            if key:
                _drop_connection(*key)
            time.sleep(min(2 ** attempt, 8))
    return False, True


def _download_segmented(
    url: str,
    target: str,
    expected: int,
    splits: int,
    chunk_size: int,
    force: bool,
) -> bool | None:
    """
    Parallel segmented byte-range download using os.pwrite() with chunk-level resume.
    Returns True on success, False on hard failure, or None if server lacks Range support
    (caller should fall back to _stream_single).
    """
    state_path = target + ".part.json"
    if force:
        for p in (target, state_path):
            if os.path.exists(p):
                os.remove(p)

    # Build chunk schedule
    chunks = []
    pos = 0
    cid = 0
    while pos < expected:
        end = min(pos + chunk_size - 1, expected - 1)
        chunks.append((cid, pos, end))
        pos = end + 1
        cid += 1

    done_set: set[int] = set()
    if os.path.exists(state_path) and os.path.exists(target):
        try:
            st = json.loads(open(state_path).read())
            if st.get("filesize") == expected and st.get("chunk_size") == chunk_size:
                done_set = set(st.get("done", []))
        except Exception:
            done_set = set()

    pending = [c for c in chunks if c[0] not in done_set]
    if not pending and os.path.exists(target) and os.path.getsize(target) == expected:
        try:
            os.remove(state_path)
        except OSError:
            pass
        return True

    # Open/pre-size target file without truncating existing resumed chunks
    flags = os.O_CREAT | os.O_RDWR
    fd = os.open(target, flags, 0o644)
    try:
        st_size = os.fstat(fd).st_size
        if st_size != expected:
            os.ftruncate(fd, expected)

        # Lightweight 1-byte Range probe (~1 ms) so all N chunk workers can start immediately in parallel
        key = None
        try:
            probe_resp, key = _open_response(url, extra_headers={"Range": "bytes=0-0"})
            if probe_resp.status != 206:
                _drop_connection(*key)
                os.ftruncate(fd, 0)
                return None
            probe_resp.read()
        except Exception:
            if key:
                _drop_connection(*key)
            os.ftruncate(fd, 0)
            return None

        state_lock = threading.Lock()
        if pending:
            failed = False

            def worker(item):
                c_id, s, e = item
                try:
                    c_ok, _ = _download_range_chunk(url, fd, s, e)
                    if c_ok:
                        with state_lock:
                            done_set.add(c_id)
                            _save_part_state(state_path, expected, chunk_size, done_set)
                    return c_ok
                finally:
                    _close_thread_connections()

            workers = min(splits, len(pending))
            with cf.ThreadPoolExecutor(max_workers=workers) as ex:
                for res in ex.map(worker, pending):
                    if not res:
                        failed = True
            if failed:
                return False
    finally:
        os.close(fd)

    if os.path.getsize(target) == expected:
        try:
            if os.path.exists(state_path):
                os.remove(state_path)
        except OSError:
            pass
        return True
    return False


def _save_part_state(state_path: str, filesize: int, chunk_size: int, done_set: set[int]) -> None:
    tmp = state_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"filesize": filesize, "chunk_size": chunk_size, "done": sorted(done_set)}, f)
    os.replace(tmp, state_path)


def _download_with_curl(url: str, target: str, expected: int, force: bool) -> bool:
    if force and os.path.exists(target):
        os.remove(target)
    for round_no in range(1, 6):
        if os.path.exists(target):
            cur = os.path.getsize(target)
            if cur > expected or round_no == 4:
                os.remove(target)
            elif cur == expected and not force:
                return True
        subprocess.run(CURL + ["-o", target, url], check=False)
        if os.path.exists(target) and os.path.getsize(target) == expected:
            return True
    if os.path.exists(target):
        os.remove(target)
    return False


def _compute_checksum(path: str, algo: str) -> str:
    h = hashlib.new(algo)
    buf = _get_read_buf(min(READ_BUF_SIZE, max(expected, 65536)))
    mv = memoryview(buf)
    with open(path, "rb") as f:
        while True:
            n = f.readinto(buf)
            if not n:
                break
            h.update(mv[:n])
    return h.hexdigest()


def download_one(
    idx: int,
    total: int,
    fi: dict,
    outdir: str,
    force: bool,
    *,
    splits: int = 8,
    split_threshold: int = DEFAULT_SPLIT_THRESHOLD,
    chunk_size: int = DEFAULT_CHUNK_SIZE,
    backend: str = "auto",
) -> bool:
    name = fi["filename"]
    expected = int(fi["filesize"])
    url = fi["downloadurl"]
    target = safe_target_path(outdir, name)
    os.makedirs(os.path.dirname(target), exist_ok=True)

    with print_lock:
        print(f"[{idx:2d}/{total}] start  {name}  ({expected / 1e9:.2f} GB)", flush=True)

    if os.path.exists(target) and os.path.getsize(target) == expected and not force:
        if not os.path.exists(target + ".part.json"):
            with print_lock:
                print(f"[{idx:2d}/{total}] skip   {name} (already complete)", flush=True)
            return True

    lock = file_lock(target)
    if lock is None:
        with print_lock:
            print(
                f"[{idx:2d}/{total}] skip   {name} (another process is downloading it)",
                flush=True,
            )
        return False

    t0 = time.monotonic()
    ok = False
    try:
        use_curl = backend == "curl" or (backend == "auto" and _has_proxy_env())
        if use_curl:
            ok = _download_with_curl(url, target, expected, force)
        elif expected == 0:
            open(target, "wb").close()
            ok = True
        elif splits > 1 and expected >= split_threshold:
            seg = _download_segmented(url, target, expected, splits, chunk_size, force)
            if seg is None:
                if os.path.exists(target):
                    os.remove(target)
                ok = _stream_single(url, target, expected, True)
            else:
                ok = seg
        else:
            ok = _stream_single(url, target, expected, force)
    finally:
        lock.close()

    dt = max(time.monotonic() - t0, 1e-6)
    if ok:
        with print_lock:
            print(
                f"[{idx:2d}/{total}] DONE   {name}  ({expected / 1e9:.2f} GB, "
                f"{expected / 1e6 / dt:.1f} MB/s, {dt / 60:.1f} min)",
                flush=True,
            )
    else:
        with print_lock:
            print(f"[{idx:2d}/{total}] FAIL   {name}  (after retries)", flush=True)
    return ok


def main():
    ap = argparse.ArgumentParser(description="Download all files from a Filemail transfer link.")
    ap.add_argument("url_or_track", help="Filemail link (https://*.filemail.com/t/XXX) or bare track id")
    ap.add_argument("--concurrency", type=int, default=4, help="Parallel files to download simultaneously")
    ap.add_argument("--splits", type=int, default=8, help="Parallel byte-range connections per large file")
    ap.add_argument(
        "--split-threshold",
        type=int,
        default=DEFAULT_SPLIT_THRESHOLD,
        help="Minimum file size in bytes for segmented downloads (default: 16 MiB)",
    )
    ap.add_argument(
        "--chunk-size",
        type=int,
        default=DEFAULT_CHUNK_SIZE,
        help="Segment chunk size in bytes for resumable ranged downloads (default: 16 MiB)",
    )
    ap.add_argument(
        "--backend",
        choices=("auto", "native", "curl"),
        default="auto",
        help="Download engine: auto (native keep-alive + range, curl if proxy set), native, or curl",
    )
    ap.add_argument(
        "--checksum",
        choices=("md5", "sha256"),
        default=None,
        help="Optional post-download parallel checksum manifest (<dir>/checksums.<algo>)",
    )
    ap.add_argument("--dir", default=os.getcwd())
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--manifest", default="manifest.json")
    args = ap.parse_args()

    page_id = parse_page_id(args.url_or_track)
    info, files = get_manifest(page_id)
    os.makedirs(args.dir, exist_ok=True)

    print(f"Transfer: {info['subject']}  from {info['from']}")
    print(f"Files: {len(files)}   Total: {info['size'] / 1e9:.2f} GB   Expires: {info['expires']}")
    with open(args.manifest, "w") as f:
        json.dump({"page_id": page_id, "info": info, "files": files}, f, indent=2)
    print(f"Manifest saved to {args.manifest}")
    for i, fi in enumerate(files, 1):
        print(f"  {i:2d}. {fi['filename']}  ({int(fi['filesize']) / 1e9:.2f} GB)")

    if args.dry_run:
        print("\nDry run: not downloading.")
        return
    if args.force:
        print("\n--force: re-downloading files even if already complete.")

    # Longest Processing Time (LPT) scheduling: start largest files first to eliminate tail latency
    scheduled = sorted(enumerate(files, 1), key=lambda pair: int(pair[1]["filesize"]), reverse=True)

    results, failures = [], []
    with cf.ThreadPoolExecutor(max_workers=max(1, args.concurrency)) as ex:
        futs = {
            ex.submit(
                download_one,
                idx,
                len(files),
                fi,
                args.dir,
                args.force,
                splits=max(1, args.splits),
                split_threshold=max(1, args.split_threshold),
                chunk_size=max(65536, args.chunk_size),
                backend=args.backend,
            ): idx
            for idx, fi in scheduled
        }
        for fut in cf.as_completed(futs):
            i = futs[fut]
            try:
                ok = fut.result()
            except Exception as e:
                ok = False
                print(f"[{i:2d}] EXC {e}", flush=True)
            results.append((i, ok))
            if not ok:
                failures.append(i)

    good = sum(1 for _, ok in results if ok)
    print(f"\nDownload finished: {good}/{len(files)} files OK.")
    if failures:
        print("Failed files:", sorted(failures))
        print("Re-run the same command to resume them.")
        sys.exit(1)

    if args.checksum:
        out_ck = os.path.join(args.dir, f"checksums.{args.checksum}")
        with cf.ThreadPoolExecutor(max_workers=min(os.cpu_count() or 4, max(1, len(files)))) as ex:
            ck_futs = [
                (fi["filename"], ex.submit(_compute_checksum, safe_target_path(args.dir, fi["filename"]), args.checksum))
                for fi in files
            ]
            with open(out_ck, "w") as out:
                for fname, fut in sorted(ck_futs, key=lambda x: x[0]):
                    out.write(f"{fut.result()}  {fname}\n")
        print(f"Checksums written to {out_ck}")


if __name__ == "__main__":
    main()
