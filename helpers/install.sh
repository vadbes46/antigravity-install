#!/usr/bin/env bash
# Installer action used by ./exec.sh (option: install)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Directories (keep /usr/share/antigravity so Cockpit Tools detects the installed App)
INSTALL_DIR_IDE="/usr/share/antigravity-ide"
INSTALL_DIR_APP="/usr/share/antigravity"
CLI_BIN_DIR="${CLI_BIN_DIR:-$HOME/.local/bin}"
CLI_BIN_PATH="$CLI_BIN_DIR/agy"
BIN_DIR="/usr/bin"
DESKTOP_DIR="/usr/share/applications"
ICONS_DIR="/usr/share/icons/hicolor"
BASH_COMP_DIR="/usr/share/bash-completion/completions"
MIME_DIR="/usr/share/mime/packages"
DOWNLOAD_DIR="$SCRIPT_DIR/download"
REPO_BACKUP_DIR="$SCRIPT_DIR/backup"
INSTALL_IDE="${INSTALL_IDE:-}"
INSTALL_APP="${INSTALL_APP:-}"
INSTALL_CLI="${INSTALL_CLI:-}"
BACKUP_DATA="${BACKUP_DATA:-}"
CLEAN_ALL="${CLEAN_ALL:-}"
WARMUP="${WARMUP:-false}"
WARMUP_AUTO_CLOSE="${WARMUP_AUTO_CLOSE:-false}"

IDE_VERSION="${IDE_VERSION:-}"
APP_VERSION="${APP_VERSION:-}"
CLI_VERSION="${CLI_VERSION:-}"
IDE_URL="${IDE_URL:-}"
APP_URL="${APP_URL:-}"
CLI_URL="${CLI_URL:-}"

. "$SCRIPT_DIR/helpers/common.sh"
. "$SCRIPT_DIR/helpers/versions.sh"
. "$SCRIPT_DIR/helpers/process.sh"

join_with_comma() {
    local out=""
    local item
    for item in "$@"; do
        if [ -z "$out" ]; then
            out="$item"
        else
            out="$out, $item"
        fi
    done
    printf '%s' "$out"
}

require_resolved_build() {
    local label="$1"
    local version="$2"
    local custom_url="$3"
    local archive_prefix="$4"

    if [ -n "$custom_url" ]; then
        return 0
    fi

    if [ -z "$version" ]; then
        log_error "Could not determine a downloadable build for ${label} (remote releases unavailable and no cached archive in ${DOWNLOAD_DIR})."
        exit 1
    fi

    if is_full_build_version "$version" || [ -f "${DOWNLOAD_DIR}/${archive_prefix}${version}.tar.gz" ]; then
        return 0
    fi

    log_error "Could not resolve build hash for ${label} version '${version}' (not found in remote releases or ${DOWNLOAD_DIR}). Specify a full build version (${version}-<execution_id>) or direct URL."
    exit 1
}

download_file_with_progress() {
    local url="$1"
    local dst="$2"
    local label="$3"
    local tmp_dst

    mkdir -p "$(dirname "$dst")"
    tmp_dst="$(mktemp "$(dirname "$dst")/.download.XXXXXX")"
    if command -v curl >/dev/null 2>&1; then
        if ! curl -fL --progress-bar -o "$tmp_dst" "$url"; then
            rm -f "$tmp_dst"
            log_error "Failed to download ${label} from: $url"
            exit 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if ! wget -q --show-progress -O "$tmp_dst" "$url"; then
            rm -f "$tmp_dst"
            log_error "Failed to download ${label} from: $url"
            exit 1
        fi
    else
        rm -f "$tmp_dst"
        log_error "Neither curl nor wget found! Cannot download ${label}."
        exit 1
    fi
    mv -f "$tmp_dst" "$dst"
}

# Interactive selection if run in terminal
if [ -t 0 ]; then
    if [ -z "$INSTALL_IDE" ]; then
        read -r -p "Install Antigravity IDE? [Y/n]: " ide_choice
        case "$ide_choice" in
            [nN]|[nN][oO]) INSTALL_IDE="false" ;;
            *) INSTALL_IDE="true" ;;
        esac
    fi
    if [ -z "$INSTALL_APP" ]; then
        read -r -p "Install Antigravity App? [Y/n]: " app_choice
        case "$app_choice" in
            [nN]|[nN][oO]) INSTALL_APP="false" ;;
            *) INSTALL_APP="true" ;;
        esac
    fi
    if [ -z "$INSTALL_CLI" ]; then
        read -r -p "Install Antigravity CLI? [Y/n]: " cli_choice
        case "$cli_choice" in
            [nN]|[nN][oO]) INSTALL_CLI="false" ;;
            *) INSTALL_CLI="true" ;;
        esac
    fi
fi
INSTALL_IDE="${INSTALL_IDE:-true}"
INSTALL_APP="${INSTALL_APP:-true}"
INSTALL_CLI="${INSTALL_CLI:-true}"

if [ "$INSTALL_IDE" != "true" ] && [ "$INSTALL_APP" != "true" ] && [ "$INSTALL_CLI" != "true" ]; then
    log_warn "Neither Antigravity IDE, App, nor CLI selected for installation. Nothing to do."
    exit 0
fi

[ "$INSTALL_IDE" = "true" ] && refresh_ide_versions_from_remote
[ "$INSTALL_APP" = "true" ] && refresh_app_versions_from_remote
[ "$INSTALL_CLI" = "true" ] && refresh_cli_versions_from_remote

# Default versions are the latest build values from the version maps above.
DEFAULT_IDE_VERSION="$(latest_build_from_map "IDE_BUILDS")"
DEFAULT_APP_VERSION="$(latest_build_from_map "APP_BUILDS")"
DEFAULT_CLI_VERSION="$(latest_build_from_map "CLI_BUILDS")"
IDE_SHORT_VERSION_LIST="$(short_versions_list "${IDE_VERSIONS[@]}")"
APP_SHORT_VERSION_LIST="$(recent_short_versions_list 12 "${APP_VERSIONS[@]}")"
CLI_SHORT_VERSION_LIST="$(recent_short_versions_list 12 "${CLI_VERSIONS[@]}")"
DEFAULT_IDE_SHORT_VERSION="${DEFAULT_IDE_VERSION%%-*}"
DEFAULT_APP_SHORT_VERSION="${DEFAULT_APP_VERSION%%-*}"
DEFAULT_CLI_SHORT_VERSION="${DEFAULT_CLI_VERSION%%-*}"

# Interactive version selection if run in terminal without any parameters
if [ -t 0 ] && [ -z "$IDE_VERSION" ] && [ -z "$APP_VERSION" ] && [ -z "$CLI_VERSION" ] && [ -z "$IDE_URL" ] && [ -z "$APP_URL" ] && [ -z "$CLI_URL" ]; then
    echo -e "${CYAN}==================================================${NC}"
    echo -e "${CYAN}      Antigravity Installation Configuration      ${NC}"
    echo -e "${CYAN}==================================================${NC}"
    label_parts=()
    [ "$INSTALL_IDE" = "true" ] && label_parts+=("IDE: ${DEFAULT_IDE_SHORT_VERSION:-unavailable}")
    [ "$INSTALL_APP" = "true" ] && label_parts+=("App: ${DEFAULT_APP_SHORT_VERSION:-unavailable}")
    [ "$INSTALL_CLI" = "true" ] && label_parts+=("CLI: ${DEFAULT_CLI_SHORT_VERSION:-unavailable}")
    joined_label="$(join_with_comma "${label_parts[@]}")"

    echo -e "1) Standard Stable ($joined_label) [Recommended]"
    echo -e "2) Custom Build Versions / Hashes"
    echo -e "3) Direct/General Download URLs"
    echo -e ""
    read -r -p "Select download configuration [1]: " config_choice
    config_choice="${config_choice:-1}"
    
    if [ "$config_choice" = "2" ]; then
        if [ "$INSTALL_IDE" = "true" ]; then
            read -r -p "Enter Antigravity IDE version or build [$IDE_SHORT_VERSION_LIST or full hash] [$DEFAULT_IDE_VERSION]: " input_ide_ver
            IDE_VERSION="${input_ide_ver:-$DEFAULT_IDE_VERSION}"
        fi
        if [ "$INSTALL_APP" = "true" ]; then
            read -r -p "Enter Antigravity App version or build [$APP_SHORT_VERSION_LIST or full hash] [$DEFAULT_APP_VERSION]: " input_app_ver
            APP_VERSION="${input_app_ver:-$DEFAULT_APP_VERSION}"
        fi
        if [ "$INSTALL_CLI" = "true" ]; then
            read -r -p "Enter Antigravity CLI version or build [$CLI_SHORT_VERSION_LIST or full hash] [$DEFAULT_CLI_VERSION]: " input_cli_ver
            CLI_VERSION="${input_cli_ver:-$DEFAULT_CLI_VERSION}"
        fi
    elif [ "$config_choice" = "3" ]; then
        if [ "$INSTALL_IDE" = "true" ]; then
            read -r -p "Enter IDE Download URL [Leave blank to use default version]: " input_ide_url
            IDE_URL="$input_ide_url"
        fi
        if [ "$INSTALL_APP" = "true" ]; then
            read -r -p "Enter Antigravity App Download URL [Leave blank to use default version]: " input_app_url
            APP_URL="$input_app_url"
        fi
        if [ "$INSTALL_CLI" = "true" ]; then
            read -r -p "Enter CLI Download URL [Leave blank to use default version]: " input_cli_url
            CLI_URL="$input_cli_url"
        fi
    fi
fi

if [ -t 0 ]; then
    if [ -e "$HOME/.config/Antigravity" ] || [ -e "$HOME/.config/Antigravity IDE" ] || [ -e "$HOME/.gemini" ]; then
        if [ -z "$BACKUP_DATA" ]; then
            echo ""
            read -r -p "Create backup of existing user data (~/.config/Antigravity*, ~/.gemini)? [y/N]: " backup_choice
            case "$backup_choice" in
                [yY]|[yY][eE][sS]) BACKUP_DATA="true" ;;
                *) BACKUP_DATA="false" ;;
            esac
        fi
        if [ -z "$CLEAN_ALL" ]; then
            read -r -p "Clean all user data (clean all)? [y/N]: " clean_choice
            case "$clean_choice" in
                [yY]|[yY][eE][sS]) CLEAN_ALL="true" ;;
                *) CLEAN_ALL="false" ;;
            esac
        fi
    fi
fi
BACKUP_DATA="${BACKUP_DATA:-false}"
CLEAN_ALL="${CLEAN_ALL:-false}"

# Fall back to default versions if not customized
IDE_VERSION="${IDE_VERSION:-$DEFAULT_IDE_VERSION}"
APP_VERSION="${APP_VERSION:-$DEFAULT_APP_VERSION}"
CLI_VERSION="${CLI_VERSION:-$DEFAULT_CLI_VERSION}"
IDE_VERSION="$(resolve_version_from_map "$IDE_VERSION" "IDE_BUILDS")"
APP_VERSION="$(resolve_version_from_map "$APP_VERSION" "APP_BUILDS")"
CLI_VERSION="$(resolve_version_from_map "$CLI_VERSION" "CLI_BUILDS")"

if [ "$INSTALL_IDE" = "true" ]; then
    require_resolved_build "Antigravity IDE" "$IDE_VERSION" "$IDE_URL" "Antigravity_IDE_"
fi
if [ "$INSTALL_APP" = "true" ]; then
    require_resolved_build "Antigravity App" "$APP_VERSION" "$APP_URL" "Antigravity_"
fi
if [ "$INSTALL_CLI" = "true" ]; then
    require_resolved_build "Antigravity CLI" "$CLI_VERSION" "$CLI_URL" "Antigravity_CLI_"
fi

selected_names=()
[ "$INSTALL_IDE" = "true" ] && selected_names+=("Antigravity IDE")
[ "$INSTALL_APP" = "true" ] && selected_names+=("Antigravity App")
[ "$INSTALL_CLI" = "true" ] && selected_names+=("Antigravity CLI")
log_info "Starting $(join_with_comma "${selected_names[@]}") installation..."
ensure_sudo_session

if [ "$INSTALL_IDE" = "true" ] || [ "$INSTALL_APP" = "true" ]; then
    # 1. Terminate running processes to avoid file lock issues
    log_info "Checking for running instances of Antigravity and Cockpit Tools..."
    terminate_antigravity_processes "installation pre-cleanup" "1.5" "false"

    # 2. Ensure required system dependencies for keyrings (secret-tool for Cockpit Tools)
    if ! command -v secret-tool >/dev/null 2>&1; then
        log_info "Installing missing dependency: libsecret-tools (for secret-tool)..."
        if command -v apt-get >/dev/null 2>&1; then
            sudo apt-get update -qq && sudo apt-get install -y libsecret-tools || log_warn "Failed to install libsecret-tools automatically."
        fi
    fi
fi

# 3. Remove previous install directories for selected components
if [ "$INSTALL_APP" = "true" ]; then
    log_info "Removing existing antigravity package (if installed)..."
    if dpkg -s antigravity >/dev/null 2>&1; then
        sudo apt purge -y antigravity >/dev/null
        log_success "Removed antigravity package."
    else
        log_info "Antigravity package is not installed, skipping package removal."
    fi
    log_info "Removing previous Antigravity App install directory: /usr/share/antigravity"
    sudo rm -rf /usr/share/antigravity "$HOME/.local/share/antigravity"
    sudo rm -f "$BIN_DIR/antigravity" "$BIN_DIR/antigravity-app" "$DESKTOP_DIR/antigravity.desktop" "$DESKTOP_DIR/antigravity-app.desktop" "$BASH_COMP_DIR/antigravity"
    sudo rm -f "$ICONS_DIR/256x256/apps/antigravity.png" "$ICONS_DIR/scalable/apps/antigravity.svg" "$ICONS_DIR/256x256/apps/antigravity-app.png" "$ICONS_DIR/scalable/apps/antigravity-app.svg"
fi

if [ "$INSTALL_IDE" = "true" ]; then
    log_info "Removing previous IDE install directory: /usr/share/antigravity-ide"
    sudo rm -rf /usr/share/antigravity-ide "$HOME/.local/share/antigravity-ide"
    sudo rm -f "$BIN_DIR/antigravity-ide"
    sudo rm -f "$DESKTOP_DIR/antigravity-ide.desktop" "$DESKTOP_DIR/antigravity-ide-url-handler.desktop"
    sudo rm -f "$ICONS_DIR/256x256/apps/antigravity-ide.png" "$ICONS_DIR/scalable/apps/antigravity-ide.svg"
    sudo rm -f "$BASH_COMP_DIR/antigravity-ide"
    sudo rm -f "$MIME_DIR/antigravity-workspace.xml" "$MIME_DIR/antigravity-ide-workspace.xml"
fi

if [ "$INSTALL_CLI" = "true" ]; then
    log_info "Removing previous Antigravity CLI binary (if installed)..."
    rm -f "$CLI_BIN_PATH"
    sudo rm -rf /usr/share/antigravity-cli
    sudo rm -f "$BIN_DIR/agy"
fi

if [ "$BACKUP_DATA" = "true" ]; then
    log_info "Creating backup of user configuration state..."
    mkdir -p "$REPO_BACKUP_DIR"

    archive_backup_dir() {
        local source_dir="$1"
        local zip_name="$2"
        local zip_path="$REPO_BACKUP_DIR/$zip_name"

        rm -f "$zip_path"
        if command -v zip >/dev/null 2>&1; then
            (
                cd "$(dirname "$source_dir")"
                zip -qry "$zip_path" "$(basename "$source_dir")"
            )
            log_info "Archived backup to: $zip_path"
        elif command -v tar >/dev/null 2>&1; then
            local tar_path="$REPO_BACKUP_DIR/${zip_name%.zip}.tar.gz"
            (
                cd "$(dirname "$source_dir")"
                tar -czf "$tar_path" "$(basename "$source_dir")"
            )
            log_info "Archived backup to: $tar_path"
        else
            log_warn "Neither zip nor tar is available; skipping backup for: $source_dir"
        fi
    }

    ts="$(date +%y%b%d'('%H:%M')' | tr '[:upper:]' '[:lower:]')"
    if [ -e "$HOME/.config/Antigravity" ] && [ ! -L "$HOME/.config/Antigravity" ]; then
        archive_backup_dir "$HOME/.config/Antigravity" "Antigravity.backup.$ts.zip"
    fi
    if [ -e "$HOME/.config/Antigravity IDE" ] && [ ! -L "$HOME/.config/Antigravity IDE" ]; then
        archive_backup_dir "$HOME/.config/Antigravity IDE" "Antigravity IDE.backup.$ts.zip"
    fi
    if [ -e "$HOME/.gemini" ] && [ ! -L "$HOME/.gemini" ]; then
        archive_backup_dir "$HOME/.gemini" "gemini.backup.$ts.zip"
    fi
else
    log_info "BACKUP_DATA=false, skipping backup creation."
fi

if [ "$CLEAN_ALL" = "true" ]; then
    log_info "Cleaning all user data directories (~/.config/Antigravity*, ~/.gemini)..."
    rm -rf "$HOME/.config/Antigravity" "$HOME/.config/Antigravity IDE" "$HOME/.gemini"
    log_success "Cleaned all user data directories."
else
    log_info "CLEAN_ALL=false, preserving existing user data."
fi
if [ "$INSTALL_IDE" = "true" ] || [ "$INSTALL_APP" = "true" ]; then
    sleep 5
fi
# 4. Setup folders
mkdir -p "$DOWNLOAD_DIR"
sudo mkdir -p "$BIN_DIR"
if [ "$INSTALL_IDE" = "true" ] || [ "$INSTALL_APP" = "true" ]; then
    sudo mkdir -p "$DESKTOP_DIR"
fi
if [ "$INSTALL_IDE" = "true" ]; then
    sudo mkdir -p "$INSTALL_DIR_IDE"
    sudo mkdir -p "$BASH_COMP_DIR"
    sudo mkdir -p "$MIME_DIR"
fi
if [ "$INSTALL_APP" = "true" ]; then
    sudo mkdir -p "$INSTALL_DIR_APP"
fi
if [ "$INSTALL_CLI" = "true" ]; then
    mkdir -p "$CLI_BIN_DIR"
fi

# Detect architecture
ARCH=$(uname -m)
if [ "$ARCH" = "x86_64" ] || [ "$ARCH" = "amd64" ]; then
    ARCH_DIR="linux-x64"
    CLI_ARCH_NAME="x64"
elif [[ "$ARCH" == *arm* || "$ARCH" == "aarch64" ]]; then
    ARCH_DIR="linux-arm"
    CLI_ARCH_NAME="arm64"
else
    log_error "Unsupported architecture: $ARCH"
    exit 1
fi

# 5. Install Antigravity IDE
if [ "$INSTALL_IDE" = "true" ]; then
    log_info "Installing Antigravity IDE..."
    IDE_ARCHIVE="$DOWNLOAD_DIR/Antigravity_IDE_${IDE_VERSION}.tar.gz"
    IDE_CLEANUP_ARCHIVE=""
    if [ -n "$IDE_URL" ]; then
        IDE_ARCHIVE="$(mktemp "$DOWNLOAD_DIR/.Antigravity_IDE_custom.XXXXXX.tar.gz")"
        IDE_CLEANUP_ARCHIVE="$IDE_ARCHIVE"
        log_info "Downloading IDE from: $IDE_URL"
        download_file_with_progress "$IDE_URL" "$IDE_ARCHIVE" "Antigravity IDE"
    elif [ ! -f "$IDE_ARCHIVE" ]; then
        log_info "Antigravity IDE version $IDE_VERSION not found in $DOWNLOAD_DIR. Downloading..."
        IDE_URL="https://edgedl.me.gvt1.com/edgedl/release2/j0qc3/antigravity/stable/${IDE_VERSION}/${ARCH_DIR}/Antigravity%20IDE.tar.gz"
        log_info "Downloading IDE from: $IDE_URL"
        download_file_with_progress "$IDE_URL" "$IDE_ARCHIVE" "Antigravity IDE"
    fi

    if [ -f "$IDE_ARCHIVE" ]; then
        log_info "Extracting Antigravity IDE archive..."
        sudo tar --no-same-owner --owner=0 --group=0 -xzf "$IDE_ARCHIVE" -C "$INSTALL_DIR_IDE" --strip-components=1
    fi
    if [ -n "$IDE_CLEANUP_ARCHIVE" ]; then
        rm -f "$IDE_CLEANUP_ARCHIVE"
    fi
fi

# 6. Install Antigravity App
if [ "$INSTALL_APP" = "true" ]; then
    log_info "Installing Antigravity App..."
    APP_ARCHIVE="$DOWNLOAD_DIR/Antigravity_${APP_VERSION}.tar.gz"
    APP_CLEANUP_ARCHIVE=""
    if [ -n "$APP_URL" ]; then
        APP_ARCHIVE="$(mktemp "$DOWNLOAD_DIR/.Antigravity_custom.XXXXXX.tar.gz")"
        APP_CLEANUP_ARCHIVE="$APP_ARCHIVE"
        log_info "Downloading Antigravity App from: $APP_URL"
        download_file_with_progress "$APP_URL" "$APP_ARCHIVE" "Antigravity App"
    elif [ ! -f "$APP_ARCHIVE" ]; then
        log_info "Antigravity App version $APP_VERSION not found in $DOWNLOAD_DIR. Downloading..."
        APP_URL="https://storage.googleapis.com/antigravity-public/antigravity-hub/${APP_VERSION}/${ARCH_DIR}/Antigravity.tar.gz"
        log_info "Downloading Antigravity App from: $APP_URL"
        download_file_with_progress "$APP_URL" "$APP_ARCHIVE" "Antigravity App"
    fi

    if [ -f "$APP_ARCHIVE" ]; then
        log_info "Extracting Antigravity App archive..."
        sudo tar --no-same-owner --owner=0 --group=0 -xzf "$APP_ARCHIVE" -C "$INSTALL_DIR_APP" --strip-components=1

        log_info "Installing Antigravity App launcher into $INSTALL_DIR_APP/bin..."
        sudo mkdir -p "$INSTALL_DIR_APP/bin"
        sudo cp "$SCRIPT_DIR/usr/share/antigravity/bin/antigravity-app" "$INSTALL_DIR_APP/bin/antigravity-app"
        sudo chmod 0755 "$INSTALL_DIR_APP/bin/antigravity-app"
        sudo cp "$SCRIPT_DIR/usr/share/antigravity/sync_keyring.py" "$INSTALL_DIR_APP/sync_keyring.py"

        # Cockpit Tools detects the Antigravity version from resources/app/product.json.
        log_info "Writing version metadata for Cockpit Tools detection..."
        APP_SHORT_VERSION="${APP_VERSION%%-*}"
        sudo mkdir -p "$INSTALL_DIR_APP/resources/app"
        sudo cp "$SCRIPT_DIR/usr/share/antigravity/resources/app/product.json" "$INSTALL_DIR_APP/resources/app/product.json"
        sudo sed -i "s/__APP_SHORT_VERSION__/$APP_SHORT_VERSION/g" "$INSTALL_DIR_APP/resources/app/product.json"

        # Fix Electron SUID sandbox permission issue for Antigravity App
        log_info "Configuring SUID sandbox for Antigravity App..."
        sudo chmod 4755 "$INSTALL_DIR_APP/chrome-sandbox" || log_warn "Could not change permissions of chrome-sandbox."
    fi
    if [ -n "$APP_CLEANUP_ARCHIVE" ]; then
        rm -f "$APP_CLEANUP_ARCHIVE"
    fi
fi

# 7. Install Antigravity CLI
if [ "$INSTALL_CLI" = "true" ]; then
    log_info "Installing Antigravity CLI..."
    CLI_ARCHIVE="$DOWNLOAD_DIR/Antigravity_CLI_${CLI_VERSION}.tar.gz"
    CLI_CLEANUP_ARCHIVE=""
    if [ -n "$CLI_URL" ]; then
        CLI_ARCHIVE="$(mktemp "$DOWNLOAD_DIR/.Antigravity_CLI_custom.XXXXXX")"
        CLI_CLEANUP_ARCHIVE="$CLI_ARCHIVE"
        log_info "Downloading Antigravity CLI from: $CLI_URL"
        download_file_with_progress "$CLI_URL" "$CLI_ARCHIVE" "Antigravity CLI"
    elif [ ! -f "$CLI_ARCHIVE" ]; then
        log_info "Antigravity CLI version $CLI_VERSION not found in $DOWNLOAD_DIR. Downloading..."
        cli_dir_suffix=""
        cli_libc_suffix=""
        if is_musl_libc; then
            cli_dir_suffix="-musl"
            cli_libc_suffix="_musl"
        fi
        CLI_URL="https://storage.googleapis.com/antigravity-public/antigravity-cli/${CLI_VERSION}/${ARCH_DIR}${cli_dir_suffix}/cli_linux_${CLI_ARCH_NAME}${cli_libc_suffix}.tar.gz"
        log_info "Downloading Antigravity CLI from: $CLI_URL"
        download_file_with_progress "$CLI_URL" "$CLI_ARCHIVE" "Antigravity CLI"
    fi

    if [ -f "$CLI_ARCHIVE" ]; then
        log_info "Installing Antigravity CLI binary into $CLI_BIN_PATH..."
        cli_extract_dir="$(mktemp -d)"
        if tar -xzf "$CLI_ARCHIVE" -C "$cli_extract_dir" 2>/dev/null; then
            cli_extracted_bin=""
            if [ -f "$cli_extract_dir/antigravity" ]; then
                cli_extracted_bin="$cli_extract_dir/antigravity"
            elif [ -f "$cli_extract_dir/agy" ]; then
                cli_extracted_bin="$cli_extract_dir/agy"
            else
                cli_extracted_bin="$(find "$cli_extract_dir" -maxdepth 2 -type f | head -n 1 || true)"
            fi
            if [ -z "$cli_extracted_bin" ] || [ ! -f "$cli_extracted_bin" ]; then
                rm -rf "$cli_extract_dir"
                [ -n "$CLI_CLEANUP_ARCHIVE" ] && rm -f "$CLI_CLEANUP_ARCHIVE"
                log_error "Failed to locate Antigravity CLI binary inside $CLI_ARCHIVE."
                exit 1
            fi
            install -m 0755 "$cli_extracted_bin" "$CLI_BIN_PATH"
            rm -rf "$cli_extract_dir"
        else
            rm -rf "$cli_extract_dir"
            if [ "$(dd if="$CLI_ARCHIVE" bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
                install -m 0755 "$CLI_ARCHIVE" "$CLI_BIN_PATH"
            else
                [ -n "$CLI_CLEANUP_ARCHIVE" ] && rm -f "$CLI_CLEANUP_ARCHIVE"
                log_error "Failed to extract Antigravity CLI archive: $CLI_ARCHIVE"
                exit 1
            fi
        fi
    fi
    if [ -n "$CLI_CLEANUP_ARCHIVE" ]; then
        rm -f "$CLI_CLEANUP_ARCHIVE"
    fi
fi

# 8. Create Launch Wrappers (bypassing Electron SUID sandbox issue)
log_info "Creating executable launch wrappers..."
if [ "$INSTALL_IDE" = "true" ]; then
    sudo ln -sf "$INSTALL_DIR_IDE/bin/antigravity-ide" /usr/bin/antigravity-ide || log_warn "Could not create /usr/bin/antigravity-ide symlink."
fi
if [ "$INSTALL_APP" = "true" ]; then
    sudo ln -sf "$INSTALL_DIR_APP/bin/antigravity-app" /usr/bin/antigravity-app || log_warn "Could not create /usr/bin/antigravity-app symlink."
    # Keep /usr/bin/antigravity alias because Cockpit Tools launches Antigravity App via /usr/bin/antigravity.
    sudo ln -sf "$INSTALL_DIR_APP/bin/antigravity-app" /usr/bin/antigravity || log_warn "Could not create /usr/bin/antigravity symlink."
fi
if [ "$INSTALL_CLI" = "true" ]; then
    sudo ln -sf "$CLI_BIN_PATH" /usr/bin/agy || log_warn "Could not create /usr/bin/agy symlink."
fi

# 9. Install Icons
apps_to_icon=()
[ "$INSTALL_IDE" = "true" ] && apps_to_icon+=("antigravity-ide")
[ "$INSTALL_APP" = "true" ] && apps_to_icon+=("antigravity-app")

if [ ${#apps_to_icon[@]} -gt 0 ]; then
    log_info "Installing desktop icons..."
    sudo mkdir -p "$ICONS_DIR/256x256/apps"
    sudo mkdir -p "$ICONS_DIR/scalable/apps"

    for app in "${apps_to_icon[@]}"; do
        sudo cp "$SCRIPT_DIR/usr/share/icons/hicolor/256x256/apps/antigravity.png" "$ICONS_DIR/256x256/apps/${app}.png"
        sudo cp "$SCRIPT_DIR/usr/share/icons/hicolor/scalable/apps/antigravity.svg" "$ICONS_DIR/scalable/apps/${app}.svg"
    done
fi

# 10. Create Desktop Launchers
if [ "$INSTALL_IDE" = "true" ] || [ "$INSTALL_APP" = "true" ]; then
    log_info "Creating .desktop launcher files..."
    if [ "$INSTALL_IDE" = "true" ]; then
        sudo cp "$SCRIPT_DIR/usr/share/applications/antigravity-ide.desktop" "$DESKTOP_DIR/antigravity-ide.desktop"
        sudo cp "$SCRIPT_DIR/usr/share/applications/antigravity-ide-url-handler.desktop" "$DESKTOP_DIR/antigravity-ide-url-handler.desktop"
    fi
    if [ "$INSTALL_APP" = "true" ]; then
        sudo cp "$SCRIPT_DIR/usr/share/applications/antigravity-app.desktop" "$DESKTOP_DIR/antigravity-app.desktop"
    fi

    # Update desktop database and icon cache
    sudo update-desktop-database "$DESKTOP_DIR" || true
    sudo gtk-update-icon-cache -f -t "$ICONS_DIR" 2>/dev/null || true
fi

# 11. Install Bash Completions
if [ "$INSTALL_IDE" = "true" ]; then
    log_info "Installing bash completion files..."
    sudo cp "$SCRIPT_DIR/usr/share/bash-completion/completions/antigravity-ide" "$BASH_COMP_DIR/antigravity-ide"
fi

# 12. Install MIME Packages
if [ "$INSTALL_IDE" = "true" ]; then
    log_info "Installing MIME workspace package..."
    sudo cp "$SCRIPT_DIR/usr/share/mime/packages/antigravity-ide-workspace.xml" "$MIME_DIR/antigravity-ide-workspace.xml"
    sudo update-mime-database /usr/share/mime || true
fi

# 13. Configure Cockpit Tools Integration
if [ "$INSTALL_IDE" = "true" ] && command -v cockpit-tools >/dev/null 2>&1; then
    log_info "Configuring Cockpit Tools integration..."
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, textwrap; exec(textwrap.dedent("""
            import json, os
            path = os.path.expanduser("~/.antigravity_cockpit/config.json")
            os.makedirs(os.path.dirname(path), exist_ok=True)
            try:
                with open(path) as f: data = json.load(f)
            except Exception:
                data = {}
            data.update({"ws_enabled": True, "ws_port": 19528, "antigravity_app_path": "/usr/share/antigravity-ide/antigravity-ide"})
            with open(path, "w") as f: json.dump(data, f, indent=2)
        """))'
    else
        log_warn "python3 not found. Skipping Cockpit Tools auto-configuration."
    fi
fi

# 14. Initialize runtime data directories (first-run warmup)
if [ "$WARMUP" = "true" ] && { [ "$INSTALL_IDE" = "true" ] || [ "$INSTALL_APP" = "true" ]; }; then
    log_info "Starting installed application(s) briefly to initialize runtime directories..."
    warmup_app_pid=""
    warmup_ide_pid=""

    if [ "$INSTALL_APP" = "true" ]; then
        if command -v antigravity-app >/dev/null 2>&1; then
            antigravity-app >/dev/null 2>&1 &
            warmup_app_pid=$!
        else
            log_warn "antigravity-app command not found for warmup."
        fi
    fi

    if [ "$INSTALL_IDE" = "true" ]; then
        if command -v antigravity-ide >/dev/null 2>&1; then
            antigravity-ide >/dev/null 2>&1 &
            warmup_ide_pid=$!
        else
            log_warn "antigravity-ide command not found for warmup."
        fi
    fi

    # Wait until installation_id files are created for selected applications (max 10s).
    app_installation_id="$HOME/.gemini/antigravity/installation_id"
    ide_installation_id="$HOME/.gemini/antigravity-ide/installation_id"
    for _ in $(seq 1 20); do
        ready=true
        if [ "$INSTALL_APP" = "true" ] && [ ! -f "$app_installation_id" ]; then
            ready=false
        fi
        if [ "$INSTALL_IDE" = "true" ] && [ ! -f "$ide_installation_id" ]; then
            ready=false
        fi
        if [ "$ready" = "true" ]; then
            break
        fi
        sleep 0.5
    done

    if [ "$WARMUP_AUTO_CLOSE" = "true" ]; then
        warmup_pids="$(echo "$warmup_app_pid $warmup_ide_pid" | xargs)"
        if [ -n "$warmup_pids" ]; then
            kill -15 $warmup_pids 2>/dev/null || true
            sleep 1
            still_running=""
            for pid in $warmup_pids; do
                if kill -0 "$pid" 2>/dev/null; then
                    still_running="$still_running $pid"
                fi
            done
            still_running="$(echo "$still_running" | xargs)"
            if [ -n "$still_running" ]; then
                kill -9 $still_running 2>/dev/null || true
            fi
        fi

        terminate_antigravity_processes "warmup cleanup" "1" "true"
    else
        log_info "WARMUP_AUTO_CLOSE=false, leaving warmup-started apps running."
    fi
fi

# 15. Final success output
log_success "Installation completed successfully!"
echo -e "\n${GREEN}You can now launch the applications:${NC}"
if [ "$INSTALL_IDE" = "true" ]; then
    echo -e "• ${CYAN}Antigravity IDE${NC} (via application menu or by running: ${YELLOW}antigravity-ide${NC})"
fi
if [ "$INSTALL_APP" = "true" ]; then
    echo -e "• ${CYAN}Antigravity App${NC} (via application menu or by running: ${YELLOW}antigravity-app${NC})"
fi
if [ "$INSTALL_CLI" = "true" ]; then
    echo -e "• ${CYAN}Antigravity CLI${NC} (by running: ${YELLOW}agy${NC})"
fi
