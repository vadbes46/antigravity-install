# Antigravity Installer & Toolkit

A set of scripts for automated installation, updating, and synchronization of **Google Antigravity IDE**, **Antigravity App**, and **Antigravity CLI (`agy`)** in Linux environments (Ubuntu, Debian, etc., `x86_64` and `arm64/aarch64` architectures).

---

## 📋 Table of Contents

1. [Quick Start (`./exec.sh`)](#-quick-start-execsh)
2. [Features & Capabilities](#-features--capabilities)
   - [1. Installation & Updates (Installer)](#1-installation--updates-installer)
   - [2. Metadata Synchronization (Metadata Sync)](#2-metadata-synchronization-metadata-sync)
   - [3. Version Management (Version Resolver)](#3-version-management-version-resolver)
   - [4. System Integration (Desktop & Shell Integration)](#4-system-integration-desktop--shell-integration)
   - [5. Account Switching (Cockpit Tools & Keyring Sync)](#5-account-switching-cockpit-tools--keyring-sync)
3. [Environment Variables](#-environment-variables)
4. [Repository Structure](#-repository-structure)
5. [Troubleshooting](#-troubleshooting)

---

## 🚀 Quick Start (`./exec.sh`)

Run the script in your terminal:

```bash
./exec.sh
```

An interactive menu will appear:

```text
==================================================
              Antigravity Exec Menu               
==================================================
1) Install App/IDE/CLI
2) Sync conversation metadata
3) Fix Cockpit Tools switching (auto keyring sync)

Select action [1]:
```

- **1) Install App/IDE/CLI** — install or update Antigravity IDE, Antigravity App, and CLI (`agy`).
- **2) Sync conversation metadata** — synchronize conversation history between the IDE and App.
- **3) Fix Cockpit Tools switching** — one-time setup (`./exec.sh 3`) that installs `libsecret-tools`, updates launchers and `sync_keyring.py`, configures Cockpit Tools, and enables a `systemd --user` background watcher so every **Play** switch in Cockpit Tools automatically syncs `antigravity-unified` in real time.

---

## ⚙️ Features & Capabilities

### 1. Installation & Updates (Installer)

The `helpers/install.sh` script performs a full deployment lifecycle:

- **Automated Download & Extraction**:
  - Downloads official Antigravity IDE, App, and CLI archives directly from Google Cloud Storage / EdgeDL.
  - Saves archives to the local `download/` cache directory to avoid redundant downloads.
  - Automatically detects your OS architecture (`linux-x64` or `linux-arm`, plus musl/glibc for CLI).
- **Interactive Build Configuration Selection**:
  1. **Standard Stable (Recommended)** — automatically resolves and downloads the latest stable releases.
  2. **Custom Build Versions / Hashes** — allows specifying a short version (e.g. `2.5.5` for IDE, `2.8.1` for App, or `1.5.23` for CLI) or a full build hash.
  3. **Direct Download URLs** — option to provide direct URLs to custom archives.
- **Safe Process Cleanup**:
  - Gracefully terminates running Antigravity and Cockpit Tools processes (`SIGTERM` -> `SIGKILL`) before installation, avoiding file-locking conflicts without affecting parent sessions.
- **Electron Sandbox Configuration**:
  - Sets appropriate SUID permissions `chmod 4755` on `chrome-sandbox`, resolving common Electron startup errors on Linux.
- **Warmup Initialization (Optional)**:
  - Disabled by default (`WARMUP=false`). When `WARMUP=true`, launches a brief background process post-installation to initialize environment directories and `installation_id` files in `~/.gemini/`.

---

### 2. Metadata Synchronization (Metadata Sync)

The `helpers/sync.py` script (invoked via menu option 2) resolves conversation history desynchronization between clients:

- **Two-Format Merging**:
  - **Standalone Hub**: `~/.gemini/antigravity/agyhub_summaries_proto.pb` (binary Protobuf wire format).
  - **IDE Storage**: `~/.config/Antigravity IDE/User/globalStorage/state.vscdb` (SQLite database, `antigravityUnifiedStateSync.trajectorySummaries` and `unifiedStateSync.trajectorySummaries` Base64 keys).
- **Parsing & Normalization**:
  - Decodes Protobuf Varints and field tags.
  - Deduplicates conversation entries by trajectory UUID.
  - Writes the synchronized state back to both storage locations.
- **Automatic Backups**:
  - Creates `.bak` backup files for every modified file before writing changes.

---

### 3. Version Management (Version Resolver)

The `helpers/versions.sh` script:
- Maintains flat short-version lists (`IDE_VERSIONS`, `APP_VERSIONS`, `CLI_VERSIONS`) without hardcoded build hashes.
- Resolves build hashes (`<version>-<execution_id>`) dynamically from the official Antigravity auto-updater `/releases` endpoints, `https://antigravity.google/download/`, CLI manifests, and the local `download/` cache.

---

### 4. System Integration (Desktop & Shell Integration)

The installer provides comprehensive system integration:

| Component | Location | Description |
| :--- | :--- | :--- |
| **Binary Symlinks** | `/usr/bin/antigravity-app`, `/usr/bin/antigravity`, `/usr/bin/antigravity-ide`, `/usr/bin/agy` | Global terminal command access (`/usr/bin/antigravity` is kept as an alias to `antigravity-app` for Cockpit Tools; `agy` links to `~/.local/bin/agy`) |
| **Desktop Entries** | `/usr/share/applications/antigravity-app.desktop`, `antigravity-ide*.desktop` | GNOME/KDE/XFCE application menu integration and URL handler registration |
| **Icons** | `/usr/share/icons/hicolor/` | PNG (256x256) and vector SVG icons |
| **Bash Completion** | `/usr/share/bash-completion/completions/antigravity-ide` | Command-line auto-completion for bash |
| **MIME Types** | `/usr/share/mime/packages/antigravity-ide-workspace.xml` | Workspace file association with the IDE |
| **Cockpit Tools** | `~/.antigravity_cockpit/config.json` | Automatic WebSocket port (19528) and path configuration when Cockpit Tools is present |

---

### 5. Account Switching (Cockpit Tools & Keyring Sync)

Starting with **Antigravity 2.41+** / **IDE 2.6+** (`agy` hub), clients read OAuth credentials from the GNOME Keyring entry `service="gemini", username="antigravity-unified"`, while **Cockpit Tools (1.6.x)** on Linux writes the switched token only to the legacy `username="antigravity"` slot and `~/.gemini/jetski-standalone-oauth-token`.

To make account switching in Cockpit Tools work seamlessly without manual commands, run option **`3` once** (also configured automatically by option `1`):

```bash
./exec.sh 3
```

What `./exec.sh 3` (`helpers/fix_cockpit.sh`) sets up:
1. Installs `libsecret-tools` (`secret-tool`) if missing.
2. Deploys `/usr/share/antigravity/sync_keyring.py`, updates the `antigravity-app` launcher/symlinks, and adds the keyring sync hook to `/usr/share/antigravity-ide/bin/antigravity-ide`.
3. Updates `~/.antigravity_cockpit/config.json` (WebSocket port `19528`, IDE launch path, and `antigravity_legacy_app_path` -> `/usr/share/antigravity/antigravity-app` so Cockpit Tools `1.6.x` accurately detects, closes, and restarts running **Antigravity App 2.42+** processes) and reloads Cockpit Tools if it is currently running.
4. Enables a `systemd --user` path watcher (`antigravity-keyring-sync.path` -> `antigravity-keyring-sync.service`) monitoring `~/.gemini/jetski-standalone-oauth-token` and `~/.antigravity_cockpit/current_account.json`:
   - Every time you click **Play** in Cockpit Tools (for **Antigravity App**, **Antigravity IDE**, or **CLI**, whether *Switch only* or *Switch and launch*), the watcher immediately mirrors the token into `username="antigravity-unified"` (preserving `writer_id`, setting `id_token_email` / `id_token`), updates `~/.config/Antigravity/app_storage.json`, clears stale `credential-user-scope`, and restarts stale background `agy --hub` processes when the account changes.
5. Runs an immediate sync and diagnostic check (verifying active keyring slots, the OAuth `aicode` scope, and checking for broken Cockpit account records that cause `PROXY_ACCOUNT_UNSUPPORTED`).

#### Switching accounts after setup

1. Open **Cockpit Tools** -> **Antigravity** -> click **Play** on the target account.
   - Select the **Antigravity** tab to switch & restart **Antigravity App** (Cockpit Tools automatically restarts any running **Antigravity IDE** as well).
   - Select the **Antigravity IDE** tab if you only want to restart **Antigravity IDE** (Cockpit Tools does not restart an already-open App from the IDE tab).
2. That's it — the background watcher updates `antigravity-unified` automatically in real time (and both `antigravity-app` and `antigravity-ide` wrappers also sync on launch).

> **Note:** If a specific account still prompts to sign in via Google after switching, its saved token in Cockpit Tools likely lacks the `https://www.googleapis.com/auth/aicode` scope (common for accounts imported from old refresh tokens). Delete that account card in Cockpit Tools and re-add it via **OAuth** (browser login).

---

## 🔧 Environment Variables

You can customize script behavior using environment variables during execution:

```bash
# Install only Antigravity IDE
INSTALL_IDE=true INSTALL_APP=false INSTALL_CLI=false ./exec.sh

# Install only Antigravity App
INSTALL_IDE=false INSTALL_APP=true INSTALL_CLI=false ./exec.sh

# Install only Antigravity CLI
INSTALL_IDE=false INSTALL_APP=false INSTALL_CLI=true ./exec.sh

# Create zip backups of user configs before installation
BACKUP_DATA=true ./exec.sh

# Clean all user configs (clean all) before installation
CLEAN_ALL=true ./exec.sh

# Run first-run warmup launch after installation (and optionally close it)
WARMUP=true ./exec.sh
WARMUP=true WARMUP_AUTO_CLOSE=true ./exec.sh
```

| Variable | Default | Description |
| :--- | :--- | :--- |
| `INSTALL_IDE` | `true` (prompted interactively) | When `true`, installs/updates Antigravity IDE. |
| `INSTALL_APP` | `true` (prompted interactively) | When `true`, installs/updates Antigravity App. |
| `INSTALL_CLI` | `true` (prompted interactively) | When `true`, installs/updates Antigravity CLI (`agy`). |
| `CLI_BIN_DIR` | `$HOME/.local/bin` | Target directory where the Antigravity CLI binary (`agy`) is installed. |
| `BACKUP_DATA` | `false` (prompted interactively if configs exist) | When `true`, archives `~/.config/Antigravity*` and `~/.gemini` directories into the `backup/` folder. |
| `CLEAN_ALL` | `false` (prompted interactively if configs exist) | When `true`, completely cleans/removes existing user data (`~/.config/Antigravity*` and `~/.gemini`). |
| `WARMUP` | `false` | When `true`, launches installed apps briefly after installation to initialize runtime directories. |
| `WARMUP_AUTO_CLOSE` | `false` | When `true` (alongside `WARMUP=true`), forcefully terminates applications launched during the warmup phase. |

---

## 📁 Repository Structure

```text
.
├── exec.sh                   # Main interactive menu
├── README.md                 # Documentation
├── download/                 # Cache directory for downloaded tar.gz archives
├── backup/                   # Directory for backup zip archives
├── helpers/
│   ├── common.sh             # Color logging, sudo session keep-alive
│   ├── fix_cockpit.sh        # One-time Cockpit Tools switching fix & systemd watcher
│   ├── install.sh            # IDE, App, and CLI installer script
│   ├── process.sh            # Process discovery and termination logic
│   ├── sync.py               # Low-level Protobuf / SQLite synchronization
│   ├── sync.sh               # Runner wrapper for sync.py
│   └── versions.sh           # Short version lists and dynamic build-hash / release resolver
└── usr/                      # System file templates
    └── share/
        ├── applications/     # .desktop files
        ├── antigravity/      # Wrapper launcher, product.json, sync_keyring.py
        ├── bash-completion/  # Shell auto-completion scripts
        ├── icons/            # Application icons
        └── mime/             # Workspace MIME types
```

---

## ❓ Troubleshooting

1. **Antigravity App fails to launch due to sandbox error (SUID Sandbox)**:
   The installer automatically executes `chmod 4755 /usr/share/antigravity/chrome-sandbox`. If the issue persists, run `./exec.sh` and select the install option again to restore proper permissions.

2. **Recent conversations not showing up in IDE or Antigravity App**:
   Run `./exec.sh` and select option `2) Sync conversation metadata`. The script will read existing conversations and merge them into an up-to-date state.

3. **Launching Installed Applications**:
   - IDE: `antigravity-ide` (or via your desktop application menu)
   - App: `antigravity-app` (or `antigravity` alias / desktop application menu)
   - CLI: `agy`
