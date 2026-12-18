#!/usr/bin/env bash
# Fix Cockpit Tools account switching on Linux (unified keyring sync + systemd watcher).
# Can be run directly via ./exec.sh 3 (or ./exec.sh fix) or sourced by helpers/install.sh.

deploy_sync_keyring_script() {
    local repo_dir="$1"
    local src="$repo_dir/usr/share/antigravity/sync_keyring.py"
    local dst="/usr/share/antigravity/sync_keyring.py"

    if [ ! -f "$src" ]; then
        log_error "Missing sync_keyring.py in repository: $src"
        return 1
    fi

    sudo mkdir -p "/usr/share/antigravity"
    sudo install -m 0644 "$src" "$dst"
    log_success "Installed unified keyring sync helper: $dst"
}

install_ide_keyring_hook() {
    local ide_launcher="/usr/share/antigravity-ide/bin/antigravity-ide"

    if [ ! -f "$ide_launcher" ]; then
        return 0
    fi

    if grep -q 'antigravity-install: sync_keyring' "$ide_launcher" 2>/dev/null; then
        log_info "Antigravity IDE launcher already contains sync_keyring hook."
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log_warn "python3 not found; skipping Antigravity IDE launcher hook."
        return 0
    fi

    local tmp_launcher
    tmp_launcher="$(mktemp /tmp/antigravity-ide-launcher.XXXXXX)"
    if python3 -c '
import sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src, "r", encoding="utf-8").read()
marker = "ELECTRON_RUN_AS_NODE=1"
hook = (
    "# antigravity-install: sync_keyring\n"
    "if [ -f \"/usr/share/antigravity/sync_keyring.py\" ] && command -v python3 >/dev/null 2>&1; then\n"
    "\tpython3 -B \"/usr/share/antigravity/sync_keyring.py\" >/dev/null 2>&1 || true\n"
    "fi\n"
)
if marker not in text:
    sys.exit(2)
updated = text.replace(marker, hook + marker, 1)
with open(dst, "w", encoding="utf-8") as f:
    f.write(updated)
' "$ide_launcher" "$tmp_launcher"; then
        if sh -n "$tmp_launcher" 2>/dev/null; then
            sudo install -m 0755 "$tmp_launcher" "$ide_launcher"
            log_success "Patched Antigravity IDE launcher with sync_keyring hook: $ide_launcher"
        else
            log_warn "Generated IDE launcher failed sh -n check; leaving $ide_launcher untouched."
        fi
    else
        log_warn "Could not locate launch anchor in $ide_launcher; leaving untouched."
    fi
    rm -f "$tmp_launcher"
}

configure_cockpit_tools_config() {
    local config_path="$HOME/.antigravity_cockpit/config.json"

    if ! command -v cockpit-tools >/dev/null 2>&1 && [ ! -d "$HOME/.antigravity_cockpit" ]; then
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log_warn "python3 not found; skipping Cockpit Tools config update."
        return 0
    fi

    log_info "Configuring Cockpit Tools integration ($config_path)..."
    python3 -c '
import json, os, tempfile

path = os.path.expanduser("~/.antigravity_cockpit/config.json")
os.makedirs(os.path.dirname(path), exist_ok=True)
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        data = {}
except Exception:
    data = {}

data["ws_enabled"] = True
data["ws_port"] = 19528

ide_bin = "/usr/share/antigravity-ide/antigravity-ide"
if os.path.isfile(ide_bin):
    cur_ide = str(data.get("antigravity_app_path") or "").strip()
    if not cur_ide or not os.path.exists(cur_ide):
        data["antigravity_app_path"] = ide_bin

# Cockpit Tools 1.6.x on Linux matches running Antigravity App processes against the
# canonicalized executable path (/proc/<pid>/exe == /usr/share/antigravity/antigravity-app)
# and only applies install-root fallback for "antigravity-ide". Leaving this empty (auto-detecting
# /usr/bin/antigravity -> bin/antigravity-app) or pointing to a wrapper symlink breaks PID detection
# so Cockpit fails to close and restart Antigravity App 2.42+ on switch.
app_bin = "/usr/share/antigravity/antigravity-app"
legacy_bin = "/usr/share/antigravity/antigravity"
cur_legacy = str(data.get("antigravity_legacy_app_path") or "").strip()
if os.path.isfile(app_bin):
    stale_app_paths = {
        "",
        "/usr/bin/antigravity",
        "/usr/bin/antigravity-app",
        "/usr/share/antigravity/bin/antigravity-app",
        "/usr/share/antigravity/antigravity",
        "/opt/antigravity/antigravity",
    }
    if cur_legacy in stale_app_paths or not os.path.exists(cur_legacy):
        data["antigravity_legacy_app_path"] = app_bin
elif os.path.isfile(legacy_bin):
    if not cur_legacy or not os.path.exists(cur_legacy):
        data["antigravity_legacy_app_path"] = legacy_bin

fd, tmp_path = tempfile.mkstemp(prefix=".config_", dir=os.path.dirname(path))
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
os.replace(tmp_path, path)
'
    log_success "Cockpit Tools config updated."
}

install_systemd_keyring_watcher() {
    local unit_dir="$HOME/.config/systemd/user"
    local service_file="$unit_dir/antigravity-keyring-sync.service"
    local path_file="$unit_dir/antigravity-keyring-sync.path"
    local python_bin systemd_ver

    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn "systemctl not found; skipping automatic background keyring watcher."
        return 0
    fi

    if ! systemctl --user show-environment >/dev/null 2>&1; then
        log_warn "systemd --user session is unavailable; skipping background keyring watcher."
        return 0
    fi

    python_bin="$(command -v python3 2>/dev/null || echo "/usr/bin/python3")"
    systemd_ver="$(systemctl --version 2>/dev/null | awk 'NR==1 {print $2}' || echo "0")"
    case "$systemd_ver" in
        ''|*[!0-9]*) systemd_ver=0 ;;
    esac

    mkdir -p "$unit_dir" "$HOME/.gemini" "$HOME/.antigravity_cockpit"

    printf '%s\n' \
        "[Unit]" \
        "Description=Sync Antigravity unified GNOME Keyring entry after Cockpit Tools switch" \
        "StartLimitIntervalSec=0" \
        "" \
        "[Service]" \
        "Type=oneshot" \
        "ExecStart=${python_bin} -B /usr/share/antigravity/sync_keyring.py --on-switch" \
        > "$service_file"

    if [ "$systemd_ver" -ge 250 ]; then
        printf '%s\n' \
            "[Unit]" \
            "Description=Watch Cockpit Tools account switches and sync Antigravity unified keyring" \
            "" \
            "[Path]" \
            "PathChanged=%h/.gemini/jetski-standalone-oauth-token" \
            "PathChanged=%h/.antigravity_cockpit/current_account.json" \
            "TriggerLimitIntervalSec=0" \
            "" \
            "[Install]" \
            "WantedBy=default.target" \
            > "$path_file"
    else
        printf '%s\n' \
            "[Unit]" \
            "Description=Watch Cockpit Tools account switches and sync Antigravity unified keyring" \
            "" \
            "[Path]" \
            "PathChanged=%h/.gemini/jetski-standalone-oauth-token" \
            "PathChanged=%h/.antigravity_cockpit/current_account.json" \
            "" \
            "[Install]" \
            "WantedBy=default.target" \
            > "$path_file"
    fi

    systemctl --user daemon-reload
    systemctl --user enable --now antigravity-keyring-sync.path
    log_success "Enabled automatic systemd --user keyring watcher (antigravity-keyring-sync.path)."
}

run_fix_cockpit() {
    local repo_dir="$1"

    log_info "Applying Cockpit Tools Linux account-switching fix..."
    ensure_sudo_session

    # 1. Ensure required system dependencies
    if ! command -v secret-tool >/dev/null 2>&1; then
        log_info "Installing missing dependency: libsecret-tools (required by Cockpit Tools for GNOME Keyring)..."
        if command -v apt-get >/dev/null 2>&1; then
            sudo apt-get update -qq && sudo apt-get install -y libsecret-tools || log_warn "Failed to install libsecret-tools automatically."
        else
            log_warn "secret-tool not found and apt-get is unavailable. Install libsecret-tools manually."
        fi
    else
        log_info "Dependency check: secret-tool is installed."
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log_error "python3 is required for keyring synchronization."
        exit 1
    fi

    # 2. Deploy sync_keyring.py (needed for App, IDE, and agy CLI)
    deploy_sync_keyring_script "$repo_dir"

    # 3. Update Antigravity App wrapper, symlinks, sandbox permissions, and .desktop if App is installed
    if [ -f "/usr/share/antigravity/antigravity-app" ]; then
        log_info "Updating Antigravity App launcher and symlinks..."
        sudo mkdir -p "/usr/share/antigravity/bin"
        sudo install -m 0755 "$repo_dir/usr/share/antigravity/bin/antigravity-app" "/usr/share/antigravity/bin/antigravity-app"
        sudo ln -sf "/usr/share/antigravity/bin/antigravity-app" "/usr/bin/antigravity-app"
        sudo ln -sf "/usr/share/antigravity/bin/antigravity-app" "/usr/bin/antigravity"
        if [ -f "/usr/share/antigravity/chrome-sandbox" ]; then
            sudo chmod 4755 "/usr/share/antigravity/chrome-sandbox" || log_warn "Could not set SUID permissions on chrome-sandbox."
        fi
        if [ -f "$repo_dir/usr/share/applications/antigravity-app.desktop" ]; then
            sudo cp "$repo_dir/usr/share/applications/antigravity-app.desktop" "/usr/share/applications/antigravity-app.desktop"
            sudo rm -f "/usr/share/applications/antigravity.desktop"
            sudo update-desktop-database "/usr/share/applications" 2>/dev/null || true
        fi
        log_success "Updated Antigravity App wrapper (/usr/bin/antigravity-app and /usr/bin/antigravity)."
    elif [ -f "/usr/share/antigravity/antigravity" ]; then
        log_warn "Detected older Antigravity App (< 2.42) in /usr/share/antigravity; run './exec.sh 1' to update to 2.42+."
    fi

    # 4. Patch Antigravity IDE launcher if IDE is installed
    if [ -f "/usr/share/antigravity-ide/bin/antigravity-ide" ]; then
        install_ide_keyring_hook
        sudo ln -sf "/usr/share/antigravity-ide/bin/antigravity-ide" "/usr/bin/antigravity-ide"
    fi

    # 5. Update Cockpit Tools config.json (restart running Cockpit Tools so its in-memory config reloads)
    local cockpit_was_running="false"
    local cockpit_still_running="false"
    local cockpit_pids=""
    if command -v pgrep >/dev/null 2>&1; then
        cockpit_pids="$(pgrep -u "$(id -u)" -x cockpit-tools 2>/dev/null || true)"
    fi
    if [ -n "$cockpit_pids" ]; then
        cockpit_was_running="true"
        log_info "Stopping running Cockpit Tools so updated config.json is loaded cleanly..."
        kill -TERM $cockpit_pids 2>/dev/null || true
        cockpit_still_running="true"
        for _ in $(seq 1 50); do
            if ! pgrep -u "$(id -u)" -x cockpit-tools >/dev/null 2>&1; then
                cockpit_still_running="false"
                break
            fi
            sleep 0.1
        done
        if [ "$cockpit_still_running" = "true" ]; then
            log_warn "Cockpit Tools did not exit within 5s; please restart Cockpit Tools manually after this script finishes."
        fi
    fi

    configure_cockpit_tools_config

    # 6. Enable automatic systemd --user watcher so every Play click in Cockpit syncs immediately
    install_systemd_keyring_watcher

    # 7. Run immediate sync + diagnostics
    log_info "Running immediate keyring sync and diagnostics..."
    python3 -B "/usr/share/antigravity/sync_keyring.py" --on-switch --diagnose || true

    if [ "$cockpit_was_running" = "true" ] && [ "$cockpit_still_running" = "false" ] && command -v cockpit-tools >/dev/null 2>&1; then
        if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
            log_info "Relaunching Cockpit Tools with updated configuration..."
            if command -v setsid >/dev/null 2>&1; then
                setsid -f cockpit-tools >/dev/null 2>&1 </dev/null || true
            else
                nohup cockpit-tools >/dev/null 2>&1 </dev/null &
            fi
        else
            log_info "Cockpit Tools was stopped to apply config.json; start it again from your desktop session."
        fi
    fi

    echo ""
    log_success "Cockpit Tools switching fix applied!"
    echo -e "${GREEN}How to switch accounts now:${NC}"
    echo -e "• In ${CYAN}Cockpit Tools${NC}, click ${CYAN}Play${NC} on the target account:"
    echo -e "  - Choose the ${CYAN}Antigravity${NC} tab to switch & restart ${CYAN}Antigravity App${NC} (and any running ${CYAN}Antigravity IDE${NC} together)."
    echo -e "  - Choose the ${CYAN}Antigravity IDE${NC} tab to restart only ${CYAN}Antigravity IDE${NC} (Cockpit does not restart an open App from the IDE tab)."
    echo -e "• The background watcher (${YELLOW}antigravity-keyring-sync.path${NC}) mirrors the token to ${YELLOW}antigravity-unified${NC} automatically."
    echo -e "• If an account still asks to sign in via Google, re-add that account in Cockpit Tools via ${YELLOW}OAuth${NC} (browser login) so the token includes the ${YELLOW}aicode${NC} scope."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    . "$SCRIPT_DIR/helpers/common.sh"
    run_fix_cockpit "$SCRIPT_DIR"
fi
