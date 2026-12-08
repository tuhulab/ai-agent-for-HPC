---
name: data-transfer
description: Cross-platform data transfer with MD5 integrity verification, background resilience (screen/SLURM), and automated logging across local workstations, SLURM clusters, Filemail, and UCloud. Use for transferring datasets to UCloud HPC.
---

# Cross-Platform Data Transfer Skill

This skill provides automated transfer scripts, background process resilience, and end-to-end MD5 integrity verification for moving datasets to UCloud HPC.

---

## 1. Connection Discovery & Prerequisites

### 1.1 UCloud SSH Connection Details
1. Start an SSH-enabled job on [UCloud](https://cloud.sdu.dk/app).
2. Find connection details on the job's progress page:
   - **Gateway Host**: `ssh.cloud.sdu.dk`
   - **User**: `ucloud`
   - **Port**: Per-job dynamic port (e.g. `52143` or `2631`) — **never hardcode**.
3. Confirm persistent destination folder exists on UCloud (e.g. `/work/<PROJECT_DRIVE>/datasets`).

### 1.2 SSH Config Alias (Optional, e.g. with ProxyJump)
Add to `~/.ssh/config` on your local machine or login node:

```sshconfig
Host ucloud
  HostName ssh.cloud.sdu.dk
  User ucloud
  Port 52143            # Set current job's port
  # ProxyJump <JUMP_USER>@<JUMP_HOST>   # Optional if high ports are firewalled
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
```

---

## 2. Transfer Scenarios

### Scenario A: Local Workstation $\rightarrow$ UCloud (Direct or Staged)
- **Tool**: `scripts/transfer/transfer_to_ucloud.sh`

```bash
# 1. Start protected screen session
screen -S data_transfer

# 2. Run transfer script (rsync + MD5 verification)
./scripts/transfer/transfer_to_ucloud.sh \
  /path/to/source_data \
  /work/<PROJECT_DRIVE>/dataset_name \
  <UCLOUD_PORT> \
  ssh.cloud.sdu.dk

# 3. Detach: Ctrl+A, then D. Reattach later: screen -r data_transfer
```

---

### Scenario B: SLURM HPC Cluster $\rightarrow$ UCloud (via Batch Queue)
- **Tool**: `scripts/transfer/submit_transfer_ucloud.sh`

```bash
# 1. Submit transfer job to SLURM
sbatch scripts/transfer/submit_transfer_ucloud.sh \
  /path/to/source_data/ \
  /work/<PROJECT_DRIVE>/dataset_name/ \
  <UCLOUD_PORT> \
  ssh.cloud.sdu.dk

# 2. Monitor job status
squeue -u $(whoami)
tail -f logs/transfer_<JOB_ID>_*.log
```

---

### Scenario C: Filemail Secure-Sharing Link $\rightarrow$ UCloud (Inbound Download)
- **Tool**: `scripts/transfer/download_from_filemail.py`
- **Workflow Guide**: [`skills/data-transfer/filemail_to_UCloud.md`](filemail_to_UCloud.md)

```bash
# 1. (Optional) Inspect transfer first: subject, size, file list, expiry
python3 scripts/transfer/download_from_filemail.py \
  https://<org>.filemail.com/t/<TRACK> \
  --dry-run --dir /work/<PROJECT_DRIVE>/incoming

# 2. Start download inside screen (resumable; re-run same command to continue)
screen -S filemail_download
python3 scripts/transfer/download_from_filemail.py \
  https://<org>.filemail.com/t/<TRACK> \
  --concurrency 4 --dir /work/<PROJECT_DRIVE>/incoming
# Detach: Ctrl+A, D   |   Monitor: tail -f download.log
```

---

## 3. Integrity Verification Protocol

The transfer tooling enforces strict integrity verification:

1. **Source Checksums**: Generates source MD5 hash table (`find <src> -type f -exec md5 / md5sum`).
2. **Transfer**: Executes `rsync -avzP --stats` over SSH with compression and attribute preservation.
3. **Destination Checksums**: Remotely computes destination MD5 hashes via SSH.
4. **Comparison**: Normalizes macOS `md5` vs Linux `md5sum` formats, performs `diff`, and flags any mismatches.
5. **Immutable Audit Logs**: Writes timestamped logs to `logs/transfer_YYYYMMDD_HHMMSS.log` and locks with `chmod 444`.

> **For Filemail inbound downloads** no MD5 diff is possible (no source checksums).
> Size verification against the transfer manifest (freshly fetched from the Filemail
> API) is the standard check — see Scenario C.

---

## 4. Troubleshooting

| Issue | Cause | Resolution |
|---|---|---|
| `Connection refused` | Job not running or wrong port | Verify job state on UCloud; check SSH port widget on progress page. |
| `Checksum mismatch` | Network corruption or concurrent write | Re-run `transfer_to_ucloud.sh`; rsync will only re-transmit failed chunks. |
| `Slow transfer from network share` | SMB/NFS latency over network | Stage dataset to local SSD first, then transfer to UCloud. |
| `SLURM job network failure` | Compute nodes blocked from external internet | Run transfer inside a `screen` session on the cluster login node instead of batch worker nodes. |
