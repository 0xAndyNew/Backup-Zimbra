#!/usr/bin/env python3
"""Publish release and upload installer packages (.deb & .rpm) to GitHub Releases."""

import hashlib
import json
import os
import subprocess
import sys
import urllib.request


def get_pkg_meta() -> tuple[str, str]:
    """Read ZB_VERSION and ZB_PKG_RELEASE from lib/common.sh."""
    version = "0.3.40"
    pkg_release = "1"
    common_path = os.path.join(os.path.dirname(__file__), "..", "lib", "common.sh")
    with open(common_path, "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("ZB_VERSION="):
                version = line.strip().split("=", 1)[1].strip('"\'')
            elif line.startswith("ZB_PKG_RELEASE="):
                pkg_release = line.strip().split("=", 1)[1].strip('"\'')
    return version, pkg_release


def get_github_token() -> str:
    """Extract GitHub token from Git Credential Manager or GITHUB_TOKEN env var."""
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        return token
    try:
        raw = subprocess.check_output(
            ["git", "credential", "fill"],
            input=b"protocol=https\nhost=github.com\n\n",
            stderr=subprocess.DEVNULL
        ).decode("utf-8")
        data = dict(line.split("=", 1) for line in raw.strip().split("\n") if "=" in line)
        token = data.get("password")
        if token:
            return token
    except Exception:
        pass
    print("ERROR: GitHub token not found in git credential manager or GITHUB_TOKEN env.", file=sys.stderr)
    sys.exit(1)


def sha256_file(filepath: str) -> str:
    h = hashlib.sha256()
    with open(filepath, "rb") as f:
        while chunk := f.read(65536):
            h.update(chunk)
    return h.hexdigest()


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    default_ver, default_rel = get_pkg_meta()
    version = args[0] if args else default_ver
    pkg_release = os.environ.get("PKG_RELEASE", default_rel)
    release_tag = f"v{version}"
    rpm_asset = f"zimbra-backup-{version}-{pkg_release}.noarch.rpm"
    deb_asset = f"zimbra-backup_{version}-{pkg_release}_all.deb"

    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    rpm_path = os.path.join(repo_root, rpm_asset)
    deb_path = os.path.join(repo_root, deb_asset)

    if not os.path.isfile(rpm_path) or not os.path.isfile(deb_path):
        print(f"ERROR: Build assets missing ({rpm_path} or {deb_path}). Build them first.", file=sys.stderr)
        sys.exit(1)

    rpm_sha = sha256_file(rpm_path)
    deb_sha = sha256_file(deb_path)
    sha256sums_bytes = f"{rpm_sha}  {rpm_asset}\n{deb_sha}  {deb_asset}\n".encode("utf-8")

    token = get_github_token()
    headers = {
        "Authorization": f"token {token}",
        "Accept": "application/vnd.github.v3+json",
        "User-Agent": "Zimbra-Backup-Release-Publisher"
    }

    # Find existing release by exact tag (avoids 30-item pagination truncation on /releases)
    list_url = "https://api.github.com/repos/0xAndyNew/Backup-Zimbra/releases"
    tag_url = f"{list_url}/tags/{release_tag}"
    rel = None
    try:
        req = urllib.request.Request(tag_url, headers=headers)
        with urllib.request.urlopen(req, timeout=30) as resp:
            rel = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise

    body = f"""## Zimbra Backup & Restore (`zimbra-backup` v{version})

### Key Highlights in v{version}
- **Clean, Human-Readable FTP/SFTP Archive Naming & Flat Folder Layout**:
  - Uploads directly into `/<remote_dir>/full/`, `/<remote_dir>/incremental/`, and `/<remote_dir>/account/` using clean filenames (`full-DD-MM-YYYY.tar` + `.manifest`, `001-incremental-DD-MM-YYYY.tar` + `.manifest`) without long `-zb-<64-char-sha256>` filename suffixes or extra `zb-<hash>` subfolders.
  - Preserves strict per-job and per-host remote retention isolation by verifying `job_id` and `host` in each `.manifest` sidecar (skipping snapshots owned by other jobs/hosts untouched) while remaining 100% backward compatible when discovering or restoring legacy hashed archives.
- **Synthetic Full & FFI Archive Ordering Fix (`zb_pack_mailbox_dir`)**:
  - Orders every `.meta` entry immediately before its paired data entry when repacking mailbox TGZ archives for **Synthetic Full** and **Forever Forward Incremental (FFI)** merges, matching Zimbra `ArchiveFormatter` requirements (fixes partial restores where filesystem-ordered tarballs dropped messages despite valid checksums).
  - Omits redundant physical directory entries when metadata entries are present, fails closed on unpaired data files or `.err` artifacts, and preserves valid empty archives for empty mailboxes across both Ubuntu `mawk` and RHEL/Rocky `gawk`.
- **27x Faster Bulk Full-Account Classification (`zb_find_unarchived_chain_accounts`)**:
  - Replaces per-account Bash loops and `grep` calls with a single batched `find` + `awk` pass across prior chain steps, cutting classification median time on 30,000 accounts / ~90,000 files from **4.15s to 0.15s** while ensuring explicit failures in the latest `failed_accounts.txt` still force a self-healing Full export.
- **Resilient FTP/SFTP Transient Error Handling (`zb_curl_retry_transient`)**:
  - Adds a Bash-level retry wrapper in `lib/common.sh` (applied to idempotent read/list/download/test calls in `lib/notify.sh`, `lib/backup.sh`, and `lib/restore.sh`) that retries up to 3 times **only** on `curl` exit code `28` (such as FileZilla Server passive `421 Could not create socket.`) without using `curl --retry` (which can mask TLS error `64` as exit `0` on some `curl` builds).
- **Live 2-VM Zimbra & Multi-Distro Verification**:
  - Verified end-to-end on isolated 2-VM Zimbra lab (`Full + Incremental`, `FFI`, standalone `Synthetic Full`, corrupt-archive rejection, `--mode reset` overwrite restore, 30-account / 150.6 MiB batch backup & FTP DR restore with 30/30 accounts and 85/85 messages verified by attachment SHA-256, FileZilla FTP 15/15 checks, SFTP, SMTP, and live Telegram alerts).
  - Passes **457/457** automated tests + **12/12** integrity/recovery regression groups (`A-L`) across Ubuntu 22.04/24.04 (`mawk`) and Rocky Linux 8/9 (`gawk` + native `rpm`), with 100% pure 7-bit ASCII and Unix LF across all 16 packaged files.

### Previous Highlights Retained
- **Job ID Naming & TUI Auto-Suggest Fix (`zb_valid_slug` & Create Job Wizard)**:
  - Expands valid `JOB_ID` length from 48 to **128 characters** and allows **dots (`.`)** (e.g. `mail.domain.vn`) and **leading underscores (`_`)**, while continuing to reject `..`, leading `.`/`-`, trailing `.`, spaces, and shell/cron metacharacters.
  - When invalid characters or spaces are entered in the TUI Create Job wizard, automatically suggests a sanitized slug as the next prompt default so you can press Enter to accept it (free-form notes can be stored in Job Description).
- **TUI Fix — Telegram Bot Token Paste Support (`Menu 7 -> 6`)**:
  - Removes `read -s` silent mode when entering the Telegram Bot Token so pasted tokens are visible for immediate verification across SSH clients (MobaXterm, PuTTY, Windows Terminal), while still keeping the existing saved token hidden when left blank.
  - Automatically strips terminal bracketed-paste escape sequences (`\033[200~` / `\033[201~`) and surrounding whitespace before validation.
- **Cross-OS & Multi-Distro Production Hardening (Ubuntu 18.04-24.04, CentOS/RHEL/Rocky/Alma 7-9, Zimbra 8.8.15/9/10)**:
  - **System `curl` Auto-Resolution for External TLS & SFTP**: Extends `zb_resolve_curl_bin()` so external **HTTPS** (Telegram alerts, GitHub self-update), **FTPS** (`--ssl-reqd`), and **SFTP** automatically prefer OS `/usr/bin/curl` (modern TLS 1.2/1.3, up-to-date OS `ca-certificates`, `libssh` SFTP) whenever `/opt/zimbra/common/bin/curl` is first in `$PATH`.
  - **Configurable Transfer Timeouts for 50-100+ GB Mailboxes**: Supports optional validated overrides (`EXPORT_MAX_TIME`, `IMPORT_MAX_TIME`, `FTP_MAX_TIME` in `settings.conf` or `ZB_EXPORT_MAX_TIME`, `ZB_IMPORT_MAX_TIME`, `ZB_FTP_MAX_TIME` env vars, 60..604800s; defaults remain 7200s / 10800s / 14400s).
  - **Read-Only SELinux & External Curl Diagnostics in `zimbra-backup doctor`**: Detects SELinux `Enforcing` on RHEL/Rocky/Alma 8-9 when `/var/lib/zimbra-backup/logs` is not labeled `var_log_t` (with copy-paste `semanage fcontext` + `restorecon` fix) and reports resolved SFTP/HTTPS `curl` binaries.
  - **Multi-Distro GitHub Actions CI Matrix**: Runs the full test suite on Ubuntu 22.04 (`mawk`), Ubuntu 24.04 (`Bash 5.2+`), Rocky Linux 8, and Rocky Linux 9 containers, plus native `rpm` and `dpkg` package verification.
- **Live Zimbra 10 SFTP Fix (`zb_resolve_curl_bin`)**:
  - Under user `zimbra`, `$PATH` puts `/opt/zimbra/common/bin/curl` (compiled without `libssh`/SFTP support) ahead of OS `/usr/bin/curl`, previously causing `curl: (1) Protocol "sftp" not supported or disabled in libcurl`.
  - Adds `zb_resolve_curl_bin()` in `lib/common.sh` and wires it across `lib/notify.sh`, `lib/backup.sh`, and `lib/restore.sh` so SFTP connection tests, streaming uploads, remote pruning, and Menu 5 browse/discover/download/restore automatically use `/usr/bin/curl` whenever Zimbra's bundled `curl` lacks SFTP support.
  - Verified end-to-end on a live **Ubuntu 22.04.5 LTS + Zimbra 10.1.20 GA FOSS** mail server (Full -> Incremental #1/#2 chain backup & restore, Subfolder restore, Disaster Recovery account + password-hash restore, SHA-256 tamper rejection, SFTP upload/prune/Menu 5 restore, `operation.lock`, MTA email alert, and zero credential exposure in `ps`).
- **Full Production Audit Security, Integrity & Cross-OS Hardening**:
  - **DR/Migration & Security Fixes**: Stops restore from reading `zimbraMailHost` out of source backup LDIFs (preventing cross-server overwrites/token leaks on DR/migration hosts), blocks Bash array-subscript command injection in catalog sorting, defends FTP archive extraction against **Tar Slip** (rejects symlinks/hardlinks/devices via `tar -tvf`), fixes root symlink truncation & lock ownership TOCTOU in `logrotate`, and validates metadata before `zmprov -f` batch writes.
  - **FFI, Synthetic Full & Remote FTP Integrity**: Writes & SHA-256 hashes FFI rolled-forward base full *before* atomic base swap (with automatic rollback on interrupt), preserves original `created_at` so rolled-forward bases never sort to `[1]`, tolerates prior partial failures during FFI/SFB synthesis without deadlocking retention, deletes expired chains in reverse order (`incr -> full`), uploads rolled-forward FFI bases & checks `job_id` during remote pruning, adds upload retries + optional strict TLS/SSH verification (`--ftp-verify-ssl`).
  - **Bash 4.2 (CentOS 7) & Bash 5.2+ (Ubuntu 24.04/RHEL 10) + Zimbra Data Integrity**: Disables `patsub_replacement` for `zb_xml_escape`/`zb_curl_escape`, uses portable `$ZB_NL`/`$ZB_CR` constants, preserves indented Sieve rules / OOO `Word:` lines / DL `zimbraNotes` in `zb_ldif_unfold`, eliminates 0-signature N-JVM storms, preserves live passwords/LDAP on existing accounts during `--mode subfolder`, fixes `zb_test_ftp` `-K` config error capture, and fixes `zb_tui_logs_menu` empty-dir CWD listing + `zb_tui_pick_job_id` crash safety.
- **Intuitive 4-Step FTP/SFTP Restore Workflow (Menu 5)**:
  - Splits Menu 5 into four explicit steps: **(1) Connect** (protocol/host/port/user/password/SSL only) → **(2) Browse & Pick Folder ON FTP Server** (shows live subfolders & files immediately after connecting so you never guess or re-enter paths blindly) → **(3) Scan & Inspect Discovered Backups** (`NO.`, `JOB`, `TYPE`, `CREATED`, `USERS`, `SIZE`) → **(4) Pick Local Staging Folder ON THIS Zimbra Server & Restore**.
- **Flexible FTP/SFTP Folder Discovery, Subfolder Browser & Unpacked / Raw-`.tgz` Restore (Menu 5)**:
  - Automatically scans nested FTP/SFTP subfolders up to depth 3 (including custom job folders `/<job-id>/full/`, `/<job-id>/incremental/`, or arbitrary named folders) instead of stopping at hardcoded top-level paths.
  - Supports restoring both **unpacked backup snapshot directories** on FTP (`manifest` or legacy `accounts/active_accounts.txt` + `mailboxes/`) and **plain folders containing direct mailbox `.tgz` files** (`user@domain.com.tgz` without `manifest` / `incremental/` / `account/` folders).
  - Adds an interactive numbered **FTP Subfolder Browser** when a folder has no immediate snapshots (with `'p'` manual path entry and `'u'` parent folder navigation) plus clear hints when chrooted FTP rejects OS paths (`curl: (9)`).
- **Universal Sticky Sub-Menus Across Every Tool (Menus 1-10)**:
  - Guarantees that entering any tool or sub-menu (`Menu 1`..`Menu 10`) stays **inside that active menu** on invalid selections, validation errors, missing paths/backups, failed backups/restores, network/FTP/SFTP/SSL errors, empty catalogs/logs, cancellations, or completed runs — only returning to the Main Menu when you explicitly press `0` (or Ctrl-D / EOF).
  - Eliminates silent `clear`-wiping and unexpected `ERR` trap / `set -Eeuo pipefail` aborts across `zb_tui_jobs_menu`, `zb_tui_job_create`, `zb_tui_job_edit_loop`, `zb_tui_run_backup_menu`, `zb_tui_restore_job_wizard`, `zb_tui_restore_custom_wizard`, `zb_tui_restore_ftp_wizard`, `zb_tui_catalog_menu`, `zb_tui_settings_menu`, `zb_tui_logs_menu`, `zb_tui_update_menu`, and Doctor (`Menu 10`), including empty-state refresh loops for Menus 3 & 8 and invalid-input warnings + pauses across all sub-wizards.
  - Passes comprehensive regression suite (`22p`) testing every error and retry flow across all 10 TUI menus under `set -Eeuo pipefail` + `trap ERR`.
- **FTP/SFTP Wizard Stability & Interactive SSL/Connection Retry Fix**:
  - Replaces `trap ... RETURN` handlers in FTP discovery/chain/download helpers (`lib/restore.sh`) with deterministic cleanup wrappers so connection/SSL errors (such as `curl: (64) Requested SSL level failed`) never bypass `if !` guards under `set -Eeuo pipefail` or abort straight back to the cleared Main Menu.
  - Fixes `keep_local` / `stage_run_dir` unbound-variable error in `zb_tui_restore_ftp_wizard()`'s `EXIT` trap (`lib/tui.sh`), and adds an interactive retry menu (`Edit connection / credentials / SSL and retry`, `Change remote directory path and retry`) preserving entered host/user/password/path with clear FTPS hints.
- **Streamlined TUI Menu 4 — Restore from Disk (`4) Restore from Disk`)**:
  - Replaces the old 3-option config submenu (`configured Custom Restore Dir` / `one-time path` / `set/change path`) with a direct directory prompt so admins immediately scan any local/mounted directory (`NAS`, `USB`, `full`, `incremental`, `account`, or legacy backups) and choose **Restore Full** or **Select Specific Account(s)** (auto-selecting single-account snapshots).
- **Direct TUI Menu 5 — Restore from FTP / SFTP (`5) Restore from FTP / SFTP`)**:
  - Adds **Restore from FTP / SFTP** directly on the Main Menu (supporting saved Global FTP, per-Job FTP profiles, or manual one-time FTP/SFTP/FTPS server entry).
  - Discovers remote `.tar` / `.tar.gz` archives + `.manifest` metadata across `/`, `/full/`, `/incremental/`, `/account/`, and `chain-*/`, resolves full incremental chains before downloading, verifies disk space & tar path-traversal safety before extracting to a local staging directory, supports **Restore Full** or **Select Specific Account(s)**, and auto-cleans staging files (with optional keep-local `[y/N]`).
- **Unified Account Picker with Keyword Filtering & Ranges**:
  - Enhances snapshot account selection inside TUI restore flows to support keyword filtering, direct email entry, numeric ranges (`1-3,5`), `'r'` re-filter, and mailbox archive size display.
- **Full Production Security, Integrity & Reliability Audit**:
  - **RPM Packaging & Uninstall Security**: Fixes RPM v4 payload alignment (`build_rpm.py` removes bogus padding after main header + adds self-check), adds `diffutils` dependency, switches `.deb` tar archives to GNU format, and hardens `%preun`/`%postun` against symlink/race issues (`/tmp` temp dir, read-only `flock`, `find -delete`, balanced cron checks).
  - **Backup Integrity & Self-Healing**: Runs `gzip -t` before checking empty incremental archives (corrupted `<1024`-byte responses can no longer masquerade as `.empty`), verifies every parallel worker completion marker (OOM/signal aborts fail cleanly instead of destroying FFI/SFB archives), repairs self-healing Full promotion for `failed_accounts.txt` + FFI post-prune path tracking, and safely terminates descendant worker process trees.
  - **Restore Safety & Ubuntu `mawk 1.3.3` Compatibility**: Replaces `[[:space:]]` with `[ \t]` across `awk` scripts (fixing Ubuntu 18.04 SHA-256 restore verification & `--only mailbox` activation), enforces fail-closed SHA-256 & unbroken incremental restore chains, fixes `--mode reset` per-account tracking across multi-step chains, and catches silent `zmprov -f` errors.
  - **CLI, TUI & Notification Hardening**: Fixes `curl -w '%{{http_code}}'` (`000000` fallback bug), octal `08`/`09` crashes in selectors, `SIGPIPE` in large-account restore previews/logs, `runuser` CWD/env cleanup, lock FD 9 isolation in `tee`, crontab sync protection on `ENOSPC`, SMTP header injection & FQDN `From:` checks, and Telegram 4096-char truncation + `text@file` privacy.
- **TUI Menu 3 Stability & Pure-Bash Snapshot Counting**:
  - Fixes immediate TUI exit when pressing Menu 3 (`Restore Backup (Job/Acct)`) under `set -Eeuo pipefail` if `/home/backup/account` or any subfolder had restricted permissions for `zimbra` (replaces external `find` pipeline with a zero-fork pure-Bash counter that reports permission hints instead of crashing, and hardens all TUI menu handlers).
- **Direct Ad-hoc Account Restore inside TUI Menu 3 (`<N>) Restore Account`)**:
  - Restore ad-hoc account backups (`<DEFAULT_BACKUP_DIR>/account`) directly from Menu 3 using a clean numbered option (`Restore Account`) without manually typing paths in Menu 4; single-account snapshots auto-select their account while keeping destination-user redirect, conflict mode, and dry-run options.
- **Interactive Live Account Picker in TUI Menu 2 -> Option 3 (Ad-hoc Account Backup)**:
  - Press Enter to list all live Zimbra user accounts with numbers (automatically excluding system accounts and distribution lists), filter by keyword/domain, pick by numbers/ranges (`1,3,5` or `1-3`), re-filter (`r`), or paste email(s) directly.
- **Zero-Impact Live Mail Server Protection & Full LDAP Batching**:
  - Consolidates port configuration lookups (`gs`/`gcf`), Domain (`gd`), Distribution List (`gdl`), Account (`ga`), and Signature (`gsig`) exports into single `zmprov -l -f` batch calls (eliminating dozens to hundreds of JVM startups).
  - Batches multi-account and multi-DL LDAP restore writes via `zb_zmprov_batch`, uses zero-JVM `curl` SOAP `CreateFolderRequest` first for `--mode subfolder`, and caches Java PKIX SSL broken state (`ZB_SOAP_SSL_BROKEN`) so failing `zmsoap` JVMs are never respawned on token refreshes or SOAP faults.
  - Protects `/opt/zimbra` when backup storage shares the same filesystem (enforces a 2 GB free-space safety floor on real server disks and checks free space before every account & merge step), uses NAS/ACL-safe `zb_mkdir_secure`, and guarantees clean `$ZB_RUN_DIR` temp cleanup + deterministic `tee` log flushing.
- **Partial-Failure Tolerance & Self-Healing Chains**:
  - Gracefully skips accounts deleted mid-backup (`NO_SUCH_ACCOUNT`), preserves all healthy account backups if 1-2 individual mailboxes fail locally (e.g. `maintenance`), records failed accounts in `manifest` + sends `[WARN]` alerts, and automatically exports `Full` for failed or newly created accounts on the next Incremental / FFI / SFB run.
  - Fixes exact SHA-256 filename filtering in `zb_verify_snapshot_dir` (preventing substring collisions during selective user restore) and adds multi-mailstore `zimbraMailHost` routing support.
- **Built-in Read-Only Diagnostics (`zimbra-backup doctor` & TUI Option 10)**:
  - Runs a 100% read-only audit of runtime tools (`renice`/`ionice`), SOAP/SSL/REST connectivity, storage & `/opt/zimbra` isolation, Zimbra crontab integrity, and lock/staging hygiene.
- **Full Compatibility & Verification**:
  - 100% pure 7-bit ASCII and Unix LF line endings across all 16 packaged files; passes **457/457** automated end-to-end tests and **12/12** recovery regression groups (`A-L`) with zero errors.

### Package Checksums (SHA-256)
- `{rpm_asset}`: `{rpm_sha}`
- `{deb_asset}`: `{deb_sha}`
- Also published as `SHA256SUMS` release asset for automated verification.

### Quick Install / Upgrade Commands (Zero OS Repo / System Updates)
```bash
# On RHEL / CentOS / Rocky / AlmaLinux (7, 8, 9):
curl -fSL -o /tmp/zb.rpm https://github.com/0xAndyNew/Backup-Zimbra/releases/download/{release_tag}/{rpm_asset} && sudo rpm -Uvh /tmp/zb.rpm && rm -f /tmp/zb.rpm

# On Ubuntu 18.04 / 20.04 / 22.04 LTS (Debian):
curl -fSL -o /tmp/zb.deb https://github.com/0xAndyNew/Backup-Zimbra/releases/download/{release_tag}/{deb_asset} && sudo dpkg -i /tmp/zb.deb && rm -f /tmp/zb.deb
```

### Uninstall Commands
```bash
# RHEL / CentOS / Rocky / AlmaLinux:
sudo rpm -e zimbra-backup

# Ubuntu / Debian:
sudo dpkg -P zimbra-backup
```
"""

    recreate = "--recreate" in sys.argv
    if rel and recreate:
        print(f"[~] Deleting existing release {release_tag} (ID: {rel['id']}) for full recreation...")
        del_req = urllib.request.Request(f"https://api.github.com/repos/0xAndyNew/Backup-Zimbra/releases/{rel['id']}", headers=headers)
        del_req.get_method = lambda: 'DELETE'
        with urllib.request.urlopen(del_req, timeout=30) as del_resp:
            pass
        rel = None

    if not rel:
        print(f"[+] Creating GitHub Release {release_tag}...")
        create_payload = json.dumps({
            "tag_name": release_tag,
            "target_commitish": "main",
            "name": f"zimbra-backup {release_tag}",
            "body": body,
            "draft": False,
            "prerelease": False
        }).encode("utf-8")
        c_req = urllib.request.Request(list_url, data=create_payload, headers=headers)
        with urllib.request.urlopen(c_req, timeout=30) as c_resp:
            rel = json.loads(c_resp.read().decode("utf-8"))
    else:
        print(f"[+] Found existing GitHub Release {release_tag} (ID: {rel['id']})")
        update_payload = json.dumps({
            "name": f"zimbra-backup {release_tag}",
            "body": body,
        }).encode("utf-8")
        u_req = urllib.request.Request(f"https://api.github.com/repos/0xAndyNew/Backup-Zimbra/releases/{rel['id']}", data=update_payload, headers=headers)
        u_req.get_method = lambda: 'PATCH'
        with urllib.request.urlopen(u_req, timeout=30) as u_resp:
            print(f"[+] Updated release description for ID {rel['id']}")

    upload_url_base = rel["upload_url"].split("{")[0]
    existing_assets = {a["name"]: a["id"] for a in rel.get("assets", [])}

    with open(rpm_path, "rb") as rf:
        rpm_bytes = rf.read()
    with open(deb_path, "rb") as df:
        deb_bytes = df.read()

    assets_to_upload = [
        (rpm_asset, "application/x-rpm", rpm_bytes),
        (deb_asset, "application/vnd.debian.binary-package", deb_bytes),
        ("SHA256SUMS", "text/plain", sha256sums_bytes),
    ]

    for asset_name, ctype, payload in assets_to_upload:
        if asset_name in existing_assets:
            print(f"[~] Replacing existing asset {asset_name} (ID: {existing_assets[asset_name]})...")
            del_url = f"https://api.github.com/repos/0xAndyNew/Backup-Zimbra/releases/assets/{existing_assets[asset_name]}"
            del_req = urllib.request.Request(del_url, headers=headers)
            del_req.get_method = lambda: 'DELETE'
            try:
                with urllib.request.urlopen(del_req, timeout=30) as del_resp:
                    pass
                print(f"[OK] Deleted old asset {asset_name}")
            except Exception as e:
                print(f"[WARN] Failed to delete old asset {asset_name}: {e}")

        print(f"[+] Uploading {asset_name} ({len(payload)} bytes)...")

        u_req = urllib.request.Request(
            f"{upload_url_base}?name={asset_name}",
            data=payload,
            headers={
                "Authorization": f"token {token}",
                "Content-Type": ctype,
                "Content-Length": str(len(payload)),
                "User-Agent": "Zimbra-Backup-Release-Publisher"
            }
        )
        with urllib.request.urlopen(u_req, timeout=120) as u_resp:
            res_asset = json.loads(u_resp.read().decode("utf-8"))
            print(f"[OK] Uploaded {asset_name} -> {res_asset.get('browser_download_url')}")

    print(f"\n[DONE] Release {release_tag} ready at: {rel.get('html_url')}")


if __name__ == "__main__":
    main()
