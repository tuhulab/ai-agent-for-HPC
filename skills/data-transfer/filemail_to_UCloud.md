---
name: Filemail to UCloud
description: Download files shared via a Filemail secure-sharing link (https://*.filemail.com/t/... or /d/..., /r/...) onto UCloud, with resumability and size verification.
---

# Skill Instructions: Download from Filemail to UCloud

## Overview
[Filemail](https://www.filemail.com) is a secure file-sharing service used by
collaborators (e.g. university departments) to send large datasets. Links look like:

```
https://<org>.filemail.com/t/<TRACK>         # track-id style link
https://<org>.filemail.com/d/<TRANSFER_ID>   # transfer-id style link
https://<org>.filemail.com/r/<RECOVERY_ID>   # recovery style link
```

There is **no need for a browser or a Filemail account**: the links expose signed
per-transfer download URLs that work from any shell (curl/wget). Transfers are
commonly very large (100+ GB, tens of files), so use the provided script which
parallelizes, resumes, and verifies.

**Key benefits:**
- Browser-free: works from a login node / SSH job / `screen` on UCloud
- Resumable downloads (`curl -C -`); safe to re-run after disconnects
- Parallel streams with configurable concurrency
- Size verification against the transfer manifest on every run
- Fresh signed URLs are fetched from the Filemail API on each run (they rotate)

---

## Prerequisites
1. **Filemail link** from the sender (the `t/...`, `d/...`, or `r/...` id is enough)
2. **Python 3** and **curl** available (both standard on UCloud jobs)
3. **Destination path on UCloud** with enough free space (`df -h /work`; `nohup` /
   `tmux` / `screen` recommended for multi-hour transfers)

---

## Transfer Workflow

### Step 1: Inspect the transfer (dry run, no download)
```bash
python3 scripts/transfer/download_from_filemail.py \
  https://<org>.filemail.com/t/<TRACK> \
  --dry-run --dir /work/<PROJECT_DRIVE>/incoming
```
Prints subject, sender, file count, total size, expiry, and saves `manifest.json`
containing the per-file signed download URLs.

### Step 2: Start the download (protected from disconnects)
```bash
# Inside a screen/tmux session (or with nohup):
screen -S filemail_download        # or: tmux new -s filemail_download
python3 scripts/transfer/download_from_filemail.py \
  https://<org>.filemail.com/t/<TRACK> \
  --concurrency 4 --dir /work/<PROJECT_DRIVE>/incoming \
  > download.log 2>&1
```
Detach (`Ctrl+A D`) and monitor with:
```bash
tail -f download.log
ls -lh /work/<PROJECT_DRIVE>/incoming/
```

### Step 3: Verify sizes / resume after interruption
The script checks every file's size against `manifest.json`, skips complete files,
and resumes partial ones. Simply re-run **the same command** to continue:
```bash
python3 scripts/transfer/download_from_filemail.py \
  https://<org>.filemail.com/t/<TRACK> \
  --concurrency 4 --dir /work/<PROJECT_DRIVE>/incoming
```

---

## How it works (internals, for manual use)

The Filemail web app is a React SPA; the real data lives behind a small JSON API:

1. **Fetch transfer + file list** (refreshes the signed URLs):
   ```bash
   curl -s "https://api.filemail.com/downloadpage/transfer?id=t/<TRACK>" \
     -H "x-api-version: 2.0" -H "source: WebApp" -H "Accept: application/json"
   curl -s "https://api.filemail.com/downloadpage/files?filestoken=<FILETOKEN>&filesLimit=1000" \
     -H "x-api-version: 2.0" -H "source: WebApp" -H "Accept: application/json"
   ```
2. **Download each file** via its signed URL, e.g.:
   ```bash
   curl -C - -O "https://<server>.filemail.com/api/file/get?filekey=<FILEKEY>&track=<TRACK>"
   ```
   (`Accept-Ranges: bytes` is supported, so `curl -C -` resumes cleanly.)

Optional one-liner — whole transfer as a single ZIP (`compressedfileurl` in the
transfer metadata), when the sender enabled it:
```bash
curl -L -o "transfer.zip" "https://<server>/api/file/get?compressedfilekey=<KEY>&track=<TRACK>"
```
Note: the ZIP is the same total size (no recompression benefit) and is a single
non-resumable stream, so prefer per-file downloads for multi-100GB transfers.

---

## Troubleshooting

| Issue | Cause | Resolution |
|---|---|---|
| Slower than expected | Network path / host queue | Increase `--concurrency` (e.g. `8`); each stream typically gets ~10-15 MB/s |
| Download stalls | Transient network | Script auto-retries; stalled streams (speed < 1 KB/s for 60 s) are restarted from scratch |
| `curl: (33) HTTP server doesn't seem to support byte ranges` | Partial file corrupted | Delete the partial file and re-run, or use `--force` |
| Interrupted session | Detached/no terminal | Re-run same command — it resumes; run inside `screen` for long transfers |
| `responsestatus` not `OK` | Expired / wrong link | Re-check expiry and the exact `t/...` id from the sender |
| Missing files in list | Sender didn't upload them | Compare manifest file names with the sender's expected list |

---

## Verify integrity (optional, stronger than size check)
```bash
# Per-file md5 after download
find /work/<PROJECT_DRIVE>/incoming -type f -exec md5sum {} + > downloaded.md5
sort -k2 downloaded.md5
```
(Filemail does not publish source checksums; size comparison via the manifest is
the standard check.)