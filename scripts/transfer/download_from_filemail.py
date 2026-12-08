#!/usr/bin/env python3
"""
Download individual files from a Filemail transfer link (e.g. from
"Secure File Sharing - Filemail" pages such as https://*.filemail.com/t/<TRACK>).

Mimics the Filemail web app's API calls so no browser is needed:

  1. GET https://api.filemail.com/downloadpage/transfer?id=t/<TRACK>  -> filestoken + metadata
  2. GET https://api.filemail.com/downloadpage/files?filestoken=...   -> per-file signed URLs
  3. Downloads each file with curl (resumable -C -, retries, stall abort)
  4. Verifies each file's size against the expected size from the manifest

Usage:
  python3 download_from_filemail.py https://<org>.filemail.com/t/<TRACK>
  python3 download_from_filemail.py <TRACK>
  python3 download_from_filemail.py <URL> --concurrency 8 --dir /work/<FOLDER>/incoming
  python3 download_from_filemail.py <URL> --dry-run        # fetch manifest only
  python3 download_from_filemail.py <URL> --force          # re-download even if size matches

Re-running resumes interrupted/partial files (curl -C -). Partial files that
stall (speed < 1 KB/s for 60 s) are retried, then restarted from scratch.

Notes
-----
* The token in the URL is the only credential needed; each file URL is a
  pre-signed per-transfer link (they rotate, so we always refetch the manifest).
* `d/<transferId>` and `r/<recoveryId>` style links work too - pass the URL as-is.
* Downloads are unbounded in size (multi-100 GB transfers are normal).
"""

import argparse
import concurrent.futures as cf
import fcntl
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.request

API = "https://api.filemail.com"
HEADERS = {
    "x-api-version": "2.0",
    "source": "WebApp",
    "Accept": "application/json",
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) filemail-downloader",
}

CURL = ["curl", "-sS", "-fL", "-C", "-",
        "--retry", "5", "--retry-delay", "5", "--retry-all-errors",
        "--connect-timeout", "30",
        "--speed-limit", "1024", "--speed-time", "60"]

print_lock = threading.Lock()


def parse_page_id(url_or_track):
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


def fetch_json(url):
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def get_manifest(page_id):
    transfer_raw = fetch_json(f"{API}/downloadpage/transfer?id={page_id}")
    if transfer_raw.get("responsestatus") != "OK":
        raise SystemExit("[ERROR] API rejected the transfer request: "
                         + json.dumps(transfer_raw)[:500])
    data = transfer_raw["data"]
    t = data["transfer"]
    info = {
        "subject": t["subject"],
        "from": t["from"],
        "url": t.get("url"),
        "expires": time.strftime("%Y-%m-%d", time.localtime(t["expiredate"] / 1000))
        if t.get("expiredate") else "unknown",
        "size": t.get("size"),
    }
    files_raw = fetch_json(f"{API}/downloadpage/files?filestoken={data['filestoken']}&filesLimit=1000")
    if files_raw.get("responsestatus") != "OK":
        raise SystemExit("[ERROR] API rejected the files request: "
                         + json.dumps(files_raw)[:500])
    files = files_raw["data"]["files"]
    return info, files


def file_lock(name):
    """Advisory per-file lock so parallel script instances never clash."""
    lock_path = name + ".lock"
    f = open(lock_path, "w")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return f
    except OSError:
        f.close()
        return None


def download_one(idx, total, fi, outdir, force):
    name = fi["filename"]
    expected = fi["filesize"]
    url = fi["downloadurl"]
    target = os.path.join(outdir, name)

    with print_lock:
        print(f"[{idx:2d}/{total}] start  {name}  ({expected / 1e9:.2f} GB)", flush=True)

    if os.path.exists(target) and os.path.getsize(target) == expected and not force:
        with print_lock:
            print(f"[{idx:2d}/{total}] skip   {name} (already complete)", flush=True)
        return True

    lock = file_lock(target)
    if lock is None:
        with print_lock:
            print(f"[{idx:2d}/{total}] skip   {name} (another process is downloading it)", flush=True)
        return False

    t0 = time.time()
    ok = False
    try:
        for round_no in range(1, 6):
            if os.path.exists(target):
                cur = os.path.getsize(target)
                if cur > expected:          # bogus partial bigger than the file
                    os.remove(target)
                elif cur == expected and not force:
                    ok = True
                    break
                if round_no == 4:
                    # resumed download stalled 3 times; restart from scratch
                    os.remove(target)
            subprocess.run(CURL + ["-o", target, url], check=False)
            if os.path.exists(target) and os.path.getsize(target) == expected:
                ok = True
                break
        else:
            if os.path.exists(target):
                os.remove(target)
    finally:
        lock.close()
        try:
            os.unlink(target + ".lock")
        except OSError:
            pass

    dt = time.time() - t0
    if ok:
        with print_lock:
            print(f"[{idx:2d}/{total}] DONE   {name}  ({expected / 1e9:.2f} GB, "
                  f"{expected / 1e6 / dt:.1f} MB/s, {dt / 60:.1f} min)", flush=True)
    else:
        with print_lock:
            print(f"[{idx:2d}/{total}] FAIL   {name}  (after 5 attempts)", flush=True)
    return ok


def main():
    ap = argparse.ArgumentParser(description="Download all files from a Filemail transfer link.")
    ap.add_argument("url_or_track", help="Filemail link (https://*.filemail.com/t/XXX) or bare track id")
    ap.add_argument("--concurrency", type=int, default=4)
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
        print(f"  {i:2d}. {fi['filename']}  ({fi['filesize'] / 1e9:.2f} GB)")

    if args.dry_run:
        print("\nDry run: not downloading.")
        return
    if args.force:
        print("\n--force: re-downloading files even if already complete.")

    results, failures = [], []
    with cf.ThreadPoolExecutor(max_workers=args.concurrency) as ex:
        futs = {ex.submit(download_one, i, len(files), fi, args.dir, args.force): i
                for i, fi in enumerate(files, 1)}
        for fut in cf.as_completed(futs):
            i = futs[fut]
            try:
                ok = fut.result()
            except Exception as e:
                ok = False
                print(f"[{i:2d}] EXC {e}")
            results.append((i, ok))
            if not ok:
                failures.append(i)

    good = sum(1 for _, ok in results if ok)
    print(f"\nDownload finished: {good}/{len(files)} files OK.")
    if failures:
        print("Failed files:", failures)
        print("Re-run the same command to resume them.")
        sys.exit(1)


if __name__ == "__main__":
    main()