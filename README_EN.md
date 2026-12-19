# Zimbra Backup & Restore (`zimbra-backup` v0.3.40)

[![Release](https://img.shields.io/github/v/release/0xAndyNew/Backup-Zimbra?color=brightgreen&label=Release)](https://github.com/0xAndyNew/Backup-Zimbra/releases)
[![CI](https://github.com/0xAndyNew/Backup-Zimbra/actions/workflows/ci.yml/badge.svg)](https://github.com/0xAndyNew/Backup-Zimbra/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Zimbra OSE](https://img.shields.io/badge/Zimbra_OSE-8.8.15_%7C_9_%7C_10-orange.svg)](https://www.zimbra.com/)
[![OS Support](https://img.shields.io/badge/OS-Ubuntu_%7C_RHEL_%7C_CentOS_%7C_Rocky_%7C_Alma-blue.svg)]()
[![Packages](https://img.shields.io/badge/Packages-RPM_%7C_DEB-success.svg)]()
[![Bash](https://img.shields.io/badge/Bash-4.2%2B-lightgrey.svg)]()
[![Encoding](https://img.shields.io/badge/Encoding-100%25_Pure_7--bit_ASCII-brightgreen.svg)]()
[![Tests](https://img.shields.io/badge/Tests-457%2F457_Passing-brightgreen.svg)](./KE_HOACH_KIEM_TRA_ZIMBRA.md)

> 🌐 **[English Documentation](README_EN.md)** | **[Tài liệu Tiếng Việt](README.md)** | **[Hướng dẫn sử dụng chi tiết (VI)](HUONG_DAN_SU_DUNG.md)**

### Unreleased source changes

Review the [audit and recovery plan in Vietnamese](./KE_HOACH_KIEM_TRA_ZIMBRA.md) before upgrading. Previously published packages do not include these changes.

- Retention runs after verification even with `PRUNE_TIMING=before`. A partial backup skips pruning and upload. Allow space for the previous generation and merge workspace.
- `restore --dry-run` checks the selected files locally. Mailbox-only restores require `--create-missing` to create a missing account or domain. Importing into an inactive account requires `--allow-activation`. Passing `--yes` grants neither permission.
- FTP/SFTP uses separate directories per host and job. Preserve the old store and check chain continuity at the new destination. A missing base can require a scheduled Full.
- Preserve `status-recovery.*` and `.ffi-recovery-*` for review after interruptions. Preview cleanup with `backup clean-pending --dry-run`.

A unified, production-grade backup & restore solution packaged as `.rpm` and `.deb` for **Zimbra Collaboration Open Source Edition (8.8.15, 9, 10)** on **Ubuntu 18.04, 20.04, 22.04 LTS** and **CentOS / RHEL / AlmaLinux / Rocky Linux 7, 8, 9**. Features a lightweight **100% pure 7-bit ASCII interactive TUI menu (zero font glitches on any SSH or VM console)**, comprehensive **CLI automation**, and an enterprise-grade safety confirmation mechanism (`--yes`).

---

## ⚡ Quick Install (1-Line Command)

Works for both **Fresh Installation** and **Upgrading** from an older release (automatically preserves all existing settings, jobs, and schedules).

### 1. On RHEL / CentOS / Rocky Linux / AlmaLinux (7, 8, 9):
```bash
curl -fSL -o /tmp/zb.rpm https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.40/zimbra-backup-0.3.40-1.noarch.rpm && sudo rpm -Uvh /tmp/zb.rpm && rm -f /tmp/zb.rpm
```
*(Installs only the single RPM package directly via `rpm -Uvh`; never refreshes OS repos or triggers any system-wide updates).*

### 2. On Ubuntu 18.04 / 20.04 / 22.04 LTS (Debian):
```bash
curl -fSL -o /tmp/zb.deb https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.40/zimbra-backup_0.3.40-1_all.deb && sudo dpkg -i /tmp/zb.deb && rm -f /tmp/zb.deb
```
*(Never run `apt update` or OS updates on Zimbra servers; starting from v0.3.18 the DEB depends only on `mawk | gawk`, pre-installed on Ubuntu, so `dpkg -i` succeeds immediately with zero `apt` invocations).*

### 3. Launch console, run safety diagnostics & check for updates:
```bash
zimbra-backup                # Open TUI Menu (Option 9 updates, Option 10 health doctor)
zimbra-backup doctor         # Query services and run checks using local temporary files
zimbra-backup update --check # Check whether a newer GitHub Release is available
sudo zimbra-backup update    # Check & prompt [y/N] before upgrading zimbra-backup only
```

> **Note:** Servers running `v0.3.17` or earlier require one manual upgrade to `v0.3.18` using Step 1 or 2 above; from `v0.3.18` onwards, in-app self-update works directly.

---

## 🗑️ Uninstall

Uninstallation automatically removes the binary, libraries, managed `# BEGIN zimbra-backup .. # END zimbra-backup` crontab block, and `/var/lib/zimbra-backup`, **leaving 100% untouched**: `/opt/zimbra`, running Zimbra mail services, Zimbra system cron (`# ZIMBRASTART..# ZIMBRAEND`), and all backup archives (`/home/backup`, external mounts):

```bash
# On RHEL / CentOS / Rocky Linux / AlmaLinux:
sudo rpm -e zimbra-backup

# On Ubuntu / Debian (removes package and /etc/logrotate.d/zimbra-backup):
sudo dpkg -P zimbra-backup
# (Or run 'sudo dpkg -r zimbra-backup' to keep /etc/logrotate.d/zimbra-backup)
```

*(Removal is safely blocked while `operation.lock` is held by an active backup or restore process).*

---

## 🖥️ Interactive ASCII TUI Console

```text
============================================================
  ZIMBRA BACKUP & RESTORE MANAGER (v0.3.40) - mail.domain.com
  >> MAIN MENU
============================================================
  Job Storage : /home/backup (mount: no) | Jobs: 2 | Custom Restore: (not set)
------------------------------------------------------------
  1) Jobs & Crontab Schedule   (Create, Edit, Enable/Disable, Delete)
  2) Run Backup Now            (Run Job, Force Full, Single Account)
  3) Restore Backup (Job/Acct) (Configured Jobs or Restore Account)
  4) Restore from Disk         (Select Directory: Restore Full or Account)
  5) Restore from FTP / SFTP   (Download & Restore from Remote Server)
  6) Backup Catalog & Verify   (Job Snapshots, Search Users, SHA-256)
  7) Global Settings & Alerts  (Storage Paths, Disk Limits, Telegram)
  8) View Logs
  9) Check for Updates         (Compare with latest GitHub release)
 10) System Health Check       (Read-only safety & SSL/disk doctor)
  0) Exit
============================================================
Select [0-10]:
```

---

## 📊 Feature Comparison Matrix

| Core Feature | Generic Shell Scripts | Zimbra Network Edition ($$$) | `zimbra-backup` v0.3.40 |
|---|:---:|:---:|:---:|
| **License Cost** | Free | High Annual Subscription | **100% Free & Open Source (MIT)** |
| **Native Packages** | ❌ None (scattered files) | Included | **✅ Native RPM & DEB packages** |
| **Forever Forward Incremental (FFI)** | ❌ Not supported | Supported | **✅ Auto-merge oldest delta, max disk/CPU savings** |
| **Synthetic Full Backup (SFB)** | ❌ Not supported | Supported | **✅ Local synthesis with zero Zimbra JVM load** |
| **Self-Describing Directories** | ❌ Cluttered naming | Internal fixed | **✅ Automatically reflects active strategy** |
| **Interactive TUI Console** | ❌ CLI only | Web Admin GUI | **✅ 1-touch ASCII TUI Menu** |
| **Version Check & Self-Update** | ❌ Manual overwrite | Zimbra bundle | **✅ GitHub check + `[y/N]` prompt + SHA-256** |
| **Remote Storage (FTP / SFTP)** | ❌ External script needed | ⚠️ Custom setup | **✅ Native Port 21/22 automated upload** |
| **Zero JVM Cold-Start** | ❌ Spawns Java repeatedly | Native Engine | **✅ Cached Token & In-Memory LDAP** |
| **Non-blocking Worker Pool** | ❌ Sequential execution | Supported | **✅ Concurrent multi-thread pool** |
| **Email & Telegram Alerts** | ⚠️ Basic or broken | Supported | **✅ Standardized comprehensive metrics** |
| **UTF-8 Diacritics Preservation** | ⚠️ Often corrupted | ✅ Supported | **✅ RFC 2849 Base64 decoding** |
| **Password & Global Admin Rights** | ❌ Often missed | ✅ Supported | **✅ SSHA/SHA512 hashes & Admin roles** |
| **Distribution Lists Backup** | ❌ Omitted | ✅ Supported | **✅ Attributes, Aliases & Members** |
| **Closed / Inactive Account Handling** | ❌ REST Inactive error | ✅ Supported | **✅ Deferred Account Status mechanism** |
| **Destructive Mode Safeguard** | ❌ Risky overwrites | Web Prompt | **✅ Strict `--yes` & `RESET` confirmation** |
| **Integrity Verification** | ⚠️ File size only | Supported | **✅ SHA-256 manifest per mailbox** |

---

## 🌟 Highlights in Version v0.3.40

1. **Streamlined TUI Menu 4 (Restore from Disk) & 4-Step Menu 5 (Restore from FTP / SFTP)**:
   - **Restore from Disk (`Menu 4`)**: Removes the multi-option config submenu — directly pick any local/mounted directory (`NAS`, `USB`, `full`, `incremental`, `account`, or legacy folders), then choose **Restore Full** or **Select Specific Account(s)** (with keyword filter and `1-3` range selection).
   - **Restore from FTP / SFTP (`Menu 5`)**: Guides clearly through **(1) Connect** (credentials/SSL only) → **(2) Browse & Pick Folder ON FTP Server** (shows live subfolders & files immediately after connecting) → **(3) Scan & Inspect Discovered Backups** (`.tar`/`.tar.gz` chains, `[unpacked]` snapshot dirs, and plain `files(.tgz)` mailbox folders) → **(4) Pick Local Download Folder ON THIS Zimbra Server & Restore**; keeps every menu (1-10) sticky across errors or cancels.
2. **1-Touch Ad-hoc Account Backup & Restore (`Menu 2 -> 3` & `Menu 3 -> Restore Account`)**:
   - **Ad-hoc Backup (`Menu 2 -> 3`)**: Press Enter to list all live Zimbra accounts (excluding system/DL entries), filter by keyword/domain, and select by numbers/ranges (`1,3,5` or `1-3`).
   - **Ad-hoc Restore (`Menu 3`)**: Select numbered **`<N>) Restore Account`** (`/home/backup/account`) directly inside Menu 3 with automatic single-account selection while keeping destination redirect, conflict mode, and dry-run prompts.
3. **Zero-Impact Live Mail Server Protection & Full LDAP Batching**:
   - Consolidates Domain (`gd`), Distribution List (`gdl`), Account (`ga`), Signature (`gsig`), and port configuration lookups into single `zmprov -l -f` batches; batches multi-account/multi-DL LDAP restore writes (`zb_zmprov_batch`) and uses zero-JVM `curl` SOAP `CreateFolderRequest` for `--mode subfolder`.
   - Caches Java PKIX SSL broken state across token refreshes so failing `zmsoap` JVMs are never respawned, works seamlessly on expired-SSL and HTTP-only (`8080/80`) servers, and enforces free-space safety floors when sharing `/opt/zimbra` storage.
4. **Partial-Failure Tolerance & Self-Healing Incremental Chains**:
   - If 1-2 individual mailboxes fail locally (e.g., `maintenance` mode) or are deleted mid-run (`NO_SUCH_ACCOUNT`), all healthy account backups are safely preserved, `[WARN]` alerts report the exact failed accounts, and subsequent incremental runs automatically export a `Full` archive for those accounts (as well as any newly created accounts).
5. **Built-in Non-Intrusive Health Diagnostics (`zimbra-backup doctor`)**:
   - Uses local temporary files to check runtime priority tools (`renice`/`ionice`), SOAP/SSL/REST connectivity, storage & `/opt/zimbra` partition isolation, Zimbra crontab markers, and lock/staging hygiene.
6. **Built-in Self-Update (`TUI Option 9` & `zimbra-backup update`)**:
   - Retains GitHub Releases version check & verified self-update (`[y/N]` prompt + SHA-256), Ubuntu Zero-APT (`mawk | gawk`) compatibility, and 100% pure 7-bit ASCII / Unix LF across all 16 packaged files.

---

## 🏗️ Core Architecture & Capabilities

1. **Lightweight ASCII TUI & Streamlined First Run (100% Pure 7-bit ASCII)**:
   - Automatically initializes global configuration in the background with `/home/backup` as default storage.
   - **6-Step Job Wizard**: `Job ID` -> `Mode (Full / Incremental)` -> `Storage Path & Mountpoint Check` -> `Schedule (HH:MM)` -> `Chain Cycle & Retention Policy` -> `Remote Storage (FTP/SFTP)`.
   - **1-Touch Job Editor**: Numbered fields `1..11` display current settings directly; press field number to update and `s` to save.
   - Built with **100% pure 7-bit ASCII** to guarantee zero character distortion (`□`) on remote SSH consoles, VM consoles, or `cron` environments (`LANG=C`).

2. **Automated Multi-Job & Crontab Management**:
   - Manages multiple concurrent jobs under isolated `flock` locks (`operation.lock`).
   - Automatically drops privileges to user `zimbra` (`runuser -u zimbra`) when executed as `root`.
   - Automatically synchronizes the `# BEGIN zimbra-backup ... # END zimbra-backup` crontab block without modifying Zimbra's core `# ZIMBRASTART..# ZIMBRAEND` jobs.

3. **Flexible Scheduling**:
   - Supports **Daily** (`HH:MM`), **Weekly** (select days `0-6` + `HH:MM`), **Monthly** (specific days `1-31` + `HH:MM`), custom **5-field Cron expressions**, or manual-only (`off`).

4. **Structured Shortened Storage Hierarchy**:
   - `full/full-DD-MM-YYYY/`
   - `incremental/full-DD-MM-YYYY/` & `incremental/001-incremental-DD-MM-YYYY/`
   - `account/backup-<email>-DD-MM-YYYY/` (ad-hoc single account backups)

5. **Per-Job Remote Storage (FTP / SFTP) & Automated Remote Pruning**:
   - Configured independently per job: choose whether each individual job replicates offsite (`[y/N]`), target remote server, port (21/22), credentials, and distinct remote directory (`/<job_id>`).
   - Seamless protocol support for standard FTP, explicit FTPS (SSL/TLS), and SFTP over SSH powered by native `curl`.
   - Independent remote retention (`FTP_KEEP_COUNT`), automated remote pruning via `DELE`/`rm`, and zero local snapshot deletion.
   - Anti-Safe Links URL rewriting protection: strips `://` from alerts to prevent Microsoft 365 Defender ATP from distorting email layouts.

6. **Mailbox and LDAP Backup and Restore**:
   - **LDAP & Metadata**: Domains, accounts, password hashes (`userPassword`), display names (UTF-8), account quotas, email aliases, Distribution Lists (names, aliases, members), signatures (HTML & plain text), Sieve mail filters, and global admin roles (`zimbraIsAdminAccount TRUE`).
   - **Multi-valued Attributes**: Extended attributes (such as `zimbraMailForwardingAddress`) are preserved and restored with `+` prefix to prevent overwriting existing entries.
   - During mailbox import, `--allow-activation` permits temporarily setting an inactive destination account to `active`. The tool verifies the restored status and retains the journal if verification fails.

7. **Versatile Disaster Recovery**:
   - Restore **Full Server**, **By Domain**, or **Specific Accounts**.
   - Redirect restore to an **alternate destination mailbox** (`--target-user`).
   - Restore into an **isolated subfolder** (`--mode subfolder --subfolder-name <name>`).
   - Recursive scanning from any external drive, NAS, or legacy script directory.

8. **Ultra-Fast Performance & Zero Java JVM Cold-Start**:
   - Native REST streaming via SOAP `DelegateAuthRequest`: obtains tokens in ~10ms, streams mailboxes directly from ports 8443/443 at wire speed, reducing CPU from 85%+ to <2%.
   - Batch LDAP metadata export via `zmprov -l -f` (single JVM process instead of 140+ sequential JVM invocations).
   - Skips redundant `zmprov -l gsig` calls for mailboxes without signatures (eliminates 70+ JVM cold-starts).
   - Automatically throttles background process and I/O scheduling priority (`nice -n 19`, `ionice -c 2 -n 7`), protecting production Zimbra services.

9. **Robust Safety & Verifiable Integrity**:
   - Exclusive `flock` locks prevent overlapping backup runs or concurrent restore conflicts.
   - Verifies integrity with `tar -tzf`, `gzip -t`, and SHA-256 checksums per mailbox in `.manifest`.
   - Destructive operations strictly require `--yes` flag on CLI or typing `RESET` in TUI.

---

## 📖 CLI Command Reference

Display full help:
```bash
zimbra-backup --help
```

### 1. Job Management:
```bash
# Add a Forever Forward Incremental (FFI) job keeping 7 restore points:
zimbra-backup job add daily-ffi --type forever_incremental --schedule daily --hour 1 --minute 0 --keep 7 --parallel 4

# Add a Synthetic Full Backup (SFB) job keeping 2 chains (weekly local synthetic full):
zimbra-backup job add daily-sfb --type synthetic_full --schedule daily --hour 1 --minute 30 --full-cycle weekly --full-cycle-value 0 --keep 2 --parallel 4

# Add a traditional Incremental job:
zimbra-backup job add daily-incr --type incremental --schedule daily --hour 2 --minute 0 --full-cycle max_incr --full-cycle-value 6 --keep 2 --parallel 4

# Trigger immediate execution or force an on-demand Synthetic Full:
zimbra-backup job run daily-ffi
zimbra-backup job run daily-sfb --synthetic-full
```

### 2. Ad-hoc Account Backup:
```bash
zimbra-backup backup user "ceo@domain.com,finance@domain.com"
```

### 3. Restore Scenarios:
```bash
# Restore an account with skip mode (preserves newly arrived emails):
zimbra-backup restore --from 1 --users "user@domain.com" --mode skip --yes

# Restore former employee's emails into a manager's subfolder:
zimbra-backup restore --from 1 --users "former_emp@domain.com" --target-user "manager@domain.com" --only mailbox --mode subfolder --subfolder-name "Handoff_Archive" --yes

# Full server disaster recovery from external storage (/mnt/nas):
zimbra-backup restore --dir /mnt/nas --from 1 --all --mode skip --yes
```

### 4. Alerting & Notification Testing:
```bash
# Test Email delivery through local MTA (Postfix / sendmail):
zimbra-backup notify test-email

# Test Telegram Bot alert:
zimbra-backup notify test-telegram
```

### 5. Version Check & Self-Update:
```bash
# Check for newer release (read-only, safe as any user):
zimbra-backup update --check

# Prompt [y/N] and upgrade only zimbra-backup (verifies SHA-256 + package name):
sudo zimbra-backup update
```

---

## 🛠️ Building from Source & Testing

Execute end-to-end automated test suite (`tests/run_tests.sh`):
```bash
bash tests/run_tests.sh
```

Build binary `.deb` and `.rpm` packages (requires Python 3):
```bash
python packaging/build_deb.py
python packaging/build_rpm.py
```

---

## ☕ Support the Project (Buy Me a Coffee)

If `zimbra-backup` has helped simplify your system administration tasks and protected your Zimbra mail server, consider supporting the maintenance and development of this project:

| 💎 USDT (BEP20) | 🪙 Bitcoin (BTC) |
|:---:|:---:|
| <img src="docs/images/donate-usdt-bsc.png" width="220" alt="USDT (BSC)"> | <img src="docs/images/donate-btc.png" width="220" alt="Bitcoin (BTC)"> |
| **BSC Network (BEP20)**<br>`0x1b1817cc4f6eb49adb051c25d0f82e77f66c8514` | **BTC Network**<br>`14enMJBiXgk7jLc187qXB5qucBBSfsYuVG` |

---

## 📄 License

Distributed under the [MIT License](LICENSE). Free for personal, commercial, and enterprise deployment.
