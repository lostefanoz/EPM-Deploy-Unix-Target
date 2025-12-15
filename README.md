# EPM_deploy
Bash script to deploy and activate CyberArk EPM on Linux servers (RHEL 7/8/9) over SSH, with OS detection, per-host logging, a final CSV status report, and dry-run/cleanup options.
# CyberArk EPM Deployment Script

`EPM_deploy_new.sh` deploys and activates the CyberArk EPM Linux agent on a list of remote servers via SSH, produces per-host logs and a consolidated CSV status report, and optionally compresses/encrypts logs for archiving.

## Requirements

- Bash
- `ssh`, `scp`
- `sshpass` (current authentication method)
- The remote user must have non-interactive `sudo` (NOPASSWD), because the script runs `sudo` commands without a TTY.
- Local files:
  - `servers.csv` (one host per line, CSV first column used)
  - EPM packages:
    - RHEL 7: `epm7.zip`
    - RHEL 8: `epm.zip`
    - RHEL 9: `epm9.zip`
  - Activation keys (single line each):
    - RHEL 7: `activation7.key`
    - RHEL 8: `activation.key`
    - RHEL 9: `activation9.key`

## Quick start

1) Put hosts into `servers.csv` (one per line).
2) Put the activation key into the correct file for your OS version (e.g. `activation.key` for RHEL 8).
3) Run:

```bash
./EPM_deploy_new.sh
```

## Options

- `--dry-run`  
  Collects connectivity/system info and generates reports, but does not copy/install/activate anything.

- `--only <host>` (repeatable)  
  Runs only for the specified host(s).

- `--skip-kernel`  
  Skips enabling kernel mode.

- `--cleanup-only`  
  Only removes remote artifacts under `/tmp` (controlled via marker files created by the script).

- `--keep-artifacts`  
  Keeps remote `/tmp` artifacts (useful for debugging).

- `--help`  
  Shows help.

## Outputs

- Per-host logs: `logs/<RUN_ID>_<HOST>.log`
- Master log: `logs/master_<RUN_ID>.log`
- CSV status report: `logs/epm_status_report_<RUN_ID>.csv`
- SSH known hosts (per run): `logs/known_hosts_<RUN_ID>`

The CSV includes:
- remote hostname, OS, kernel version
- EPM version (if available)
- EPM agent running state and kernel mode state
- `error_code` and `error_message` for SSH/activation/etc failures

## Environment variables

Common:
- `SERVERS_FILE` (default: `servers.csv`)
- `REMOTE_USER` (default: `user`)
- `LOG_DIR` (default: `logs`)

Packages and keys (auto-selected per host based on remote OS major version):
- `LOCAL_ZIP_RHEL7` (default: `epm7.zip`)
- `LOCAL_ZIP_RHEL8` (default: `epm.zip`)
- `LOCAL_ZIP_RHEL9` (default: `epm9.zip`)
- `KEY_FILE_RHEL7` (default: `activation7.key`)
- `KEY_FILE_RHEL8` (default: `activation.key`)
- `KEY_FILE_RHEL9` (default: `activation9.key`)

SSH hardening / host keys:
- `SSH_OPTS` (override all SSH options; use with care)
- `SSH_KNOWN_HOSTS` (default: `logs/known_hosts_<RUN_ID>`)

Remote paths:
- `REMOTE_TMP` (default: `/tmp`)
- `REMOTE_EPM_DIR` (default: `/tmp/epm`)
- `REMOTE_ZIP_NAME` (default: `epm.zip`)

Retries:
- `PKG_RETRY_COUNT` (default: `3`)
- `PKG_RETRY_DELAY` (default: `5` seconds, exponential backoff)

Logs and archiving:
- `LOG_CHMOD` (default: `1`) attempt `chmod 600` for logs (best effort)
- `COMPRESS_LOGS` (default: `0`) set to `1` to create an archive
- `ARCHIVE_DIR` (default: `archive`)
- `ENCRYPT_LOGS` (default: `0`) set to `1` to encrypt the archive with OpenSSL (prompts for passphrase)

## Security notes

- Prefer SSH keys over `sshpass` and interactive passwords.
- The script uses `StrictHostKeyChecking=accept-new` by default and writes host keys to a per-run `known_hosts` file under `logs/`.
- Logs can contain sensitive information returned by remote commands; consider enabling `COMPRESS_LOGS=1` and `ENCRYPT_LOGS=1` for handling/sharing.
