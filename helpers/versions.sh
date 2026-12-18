#!/usr/bin/env bash
# Version maps and remote discovery helpers for the Antigravity installer.

IDE_VERSIONS=(
    "2.0.1"
    "2.0.2"
    "2.0.3"
    "2.0.4"
    "2.1.1"
    "2.5.4"
    "2.5.5"
    "2.6.0"
    "2.7.0"
    "2.8.0"
    "2.9.0"
    "2.10.0"
)

APP_VERSIONS=(
    "2.0.0"
    "2.0.1"
    "2.0.2"
    "2.0.3"
    "2.0.5"
    "2.0.6"
    "2.0.7"
    "2.0.8"
    "2.0.9"
    "2.0.10"
    "2.0.11"
    "2.1.0"
    "2.1.3"
    "2.1.4"
    "2.2.1"
    "2.4.2"
    "2.6.0"
    "2.8.0"
    "2.8.1"
    "2.9.1"
    "2.10.0"
    "2.11.0"
    "2.12.0"
    "2.15.0"
    "2.16.0"
    "2.17.0"
    "2.18.1"
    "2.19.1"
    "2.21.0"
    "2.21.1"
    "2.22.0"
    "2.23.0"
    "2.23.1"
    "2.24.0"
    "2.28.0"
    "2.29.0"
    "2.30.0"
    "2.31.0"
    "2.32.1"
    "2.35.0"
    "2.35.2"
    "2.36.0"
    "2.37.0"
    "2.38.0"
    "2.39.0"
    "2.40.0"
    "2.41.1"
    "2.41.2"
    "2.42.0"
)

CLI_VERSIONS=(
    "1.5.23"
    "1.5.25"
    "1.5.28"
    "1.5.30"
    "1.5.32"
    "1.6.0"
)

# Runtime short-version -> full-build (<version>-<execution_id>) lookup maps
# populated from local download/ archives and remote release sources.
declare -gA IDE_BUILDS=()
declare -gA APP_BUILDS=()
declare -gA CLI_BUILDS=()

HUB_RELEASES_API_URL="https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/releases"
IDE_RELEASES_API_URL="https://antigravity-ide-auto-updater-974169037036.us-central1.run.app/releases"
CLI_RELEASES_API_URL="https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/releases"
CLI_MANIFEST_BASE_URL="https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests"
DOWNLOAD_PAGE_URL="https://antigravity.google/download/"
_CACHED_DOWNLOAD_PAGE_URL=""
_CACHED_DOWNLOAD_PAGE_HTML=""

is_full_build_version() {
    [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]]
}

contains_short_version() {
    local needle="${1%%-*}"
    shift
    local item

    for item in "$@"; do
        if [ "${item%%-*}" = "$needle" ]; then
            return 0
        fi
    done

    return 1
}

has_resolved_build() {
    local map_name="$1"
    local short_ver="${2%%-*}"
    local -n builds_ref="$map_name"
    local key

    if [ -z "$short_ver" ] || [ ${#builds_ref[@]} -eq 0 ]; then
        return 1
    fi

    for key in "${!builds_ref[@]}"; do
        if [ "$key" = "$short_ver" ]; then
            return 0
        fi
    done

    return 1
}

upsert_short_version() {
    local array_name="$1"
    local short_version="${2%%-*}"
    local -n versions_ref="$array_name"
    local item

    if [ -z "$short_version" ]; then
        return 0
    fi

    for item in "${versions_ref[@]}"; do
        if [ "${item%%-*}" = "$short_version" ]; then
            return 0
        fi
    done

    versions_ref+=("$short_version")
}

register_version_build() {
    local array_name="$1"
    local map_name="$2"
    local full_version="$3"
    local -n builds_ref="$map_name"
    local short_version="${full_version%%-*}"

    if [ -z "$short_version" ] || ! is_full_build_version "$full_version"; then
        return 0
    fi

    builds_ref["$short_version"]="$full_version"
    upsert_short_version "$array_name" "$short_version"
}

version_gt() {
    local a="${1%%-*}"
    local b="${2%%-*}"

    [ -n "$a" ] || return 1
    [ -n "$b" ] || return 0
    [ "$a" != "$b" ] || return 1
    [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1)" = "$a" ]
}

latest_short_version() {
    local -a versions=("$@")

    if [ ${#versions[@]} -eq 0 ]; then
        return 0
    fi

    printf '%s\n' "${versions[@]}" | sed -E 's/-.*$//' | sort -Vu | tail -n 1
}

sort_version_list() {
    local array_name="$1"
    local -n versions_ref="$array_name"
    local -a sorted_versions=()
    local ver

    if [ ${#versions_ref[@]} -eq 0 ]; then
        return 0
    fi

    while IFS= read -r ver; do
        if [ -n "$ver" ]; then
            sorted_versions+=("$ver")
        fi
    done < <(printf '%s\n' "${versions_ref[@]}" | sed -E 's/-.*$//' | sort -Vu)

    if [ ${#sorted_versions[@]} -gt 0 ]; then
        versions_ref=("${sorted_versions[@]}")
    else
        versions_ref=()
    fi
}

fetch_local_cached_builds() {
    local prefix="$1"
    local download_dir="${DOWNLOAD_DIR:-${SCRIPT_DIR:-$(pwd)}/download}"

    if [ ! -d "$download_dir" ]; then
        return 0
    fi

    find "$download_dir" -maxdepth 1 -type f -name "${prefix}[0-9]*.tar.gz" -printf '%f\n' 2>/dev/null \
        | sed -nE "s/^${prefix}([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)\.tar\.gz$/\1/p" \
        | sort -Vu || true
}

seed_builds_from_local_cache() {
    local array_name="$1"
    local map_name="$2"
    local archive_prefix="$3"
    local -n _seed_versions_ref="$array_name"
    local -n _seed_builds_ref="$map_name"
    local entry build

    for entry in "${_seed_versions_ref[@]}"; do
        if is_full_build_version "$entry"; then
            _seed_builds_ref["${entry%%-*}"]="$entry"
        fi
    done

    while IFS= read -r build; do
        if [ -n "$build" ]; then
            register_version_build "$array_name" "$map_name" "$build"
        fi
    done < <(fetch_local_cached_builds "$archive_prefix")

    sort_version_list "$array_name"
}

parse_releases_json() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json, re, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
items = data if isinstance(data, list) else data.get("versions", []) if isinstance(data, dict) else []
for item in items:
    if isinstance(item, dict):
        ver = str(item.get("version", "")).strip()
        exec_id = str(item.get("execution_id", "")).strip()
        if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", ver) and re.fullmatch(r"[0-9]+", exec_id):
            print(f"{ver}-{exec_id}")'
        return 0
    fi

    tr -d '\r\n' | grep -Eo '\{[^{}]*\}' | while IFS= read -r obj; do
        local ver eid
        ver="$(printf '%s\n' "$obj" | sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p')"
        eid="$(printf '%s\n' "$obj" | sed -nE 's/.*"execution_id"[[:space:]]*:[[:space:]]*"([0-9]+)".*/\1/p')"
        if [ -n "$ver" ] && [ -n "$eid" ]; then
            printf '%s-%s\n' "$ver" "$eid"
        fi
    done || true
}

merge_build_lists() {
    local list_a="${1:-}"
    local list_b="${2:-}"

    {
        [ -n "$list_a" ] && printf '%s\n' "$list_a"
        [ -n "$list_b" ] && printf '%s\n' "$list_b"
    } | sort -Vu || true
}

fetch_download_page_html() {
    if ! command -v curl >/dev/null 2>&1; then
        return 1
    fi

    if [ "$_CACHED_DOWNLOAD_PAGE_URL" != "$DOWNLOAD_PAGE_URL" ] || [ -z "$_CACHED_DOWNLOAD_PAGE_HTML" ]; then
        _CACHED_DOWNLOAD_PAGE_URL="$DOWNLOAD_PAGE_URL"
        _CACHED_DOWNLOAD_PAGE_HTML="$(curl -fsSL --compressed --connect-timeout 8 --max-time 20 "$DOWNLOAD_PAGE_URL" 2>/dev/null || true)"
    fi

    if [ -n "$_CACHED_DOWNLOAD_PAGE_HTML" ]; then
        printf '%s' "$_CACHED_DOWNLOAD_PAGE_HTML"
    fi
}

fetch_builds_from_releases_api() {
    local api_url="$1"
    local payload

    if ! command -v curl >/dev/null 2>&1; then
        return 1
    fi

    payload="$(curl -fsSL --compressed --connect-timeout 8 --max-time 20 "$api_url" 2>/dev/null || true)"
    if [ -z "$payload" ]; then
        return 0
    fi

    printf '%s' "$payload" | parse_releases_json | sort -Vu
}

fetch_merged_builds_with_download_page() {
    local api_url="$1"
    local page_regex="$2"
    local strip_prefix="$3"
    local api_builds page_html page_builds merged_builds

    if ! command -v curl >/dev/null 2>&1; then
        return 1
    fi

    api_builds="$(fetch_builds_from_releases_api "$api_url" || true)"
    page_html="$(fetch_download_page_html || true)"
    page_builds=""
    if [ -n "$page_html" ]; then
        page_builds="$(printf '%s' "$page_html" | grep -Eo "$page_regex" | sed -E "s#^.*${strip_prefix}##" || true)"
    fi

    merged_builds="$(merge_build_lists "$api_builds" "$page_builds")"
    if [ -n "$merged_builds" ]; then
        printf '%s\n' "$merged_builds"
    fi
}

fetch_all_app_builds_from_bucket() {
    fetch_merged_builds_with_download_page "$HUB_RELEASES_API_URL" 'antigravity-hub/[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' 'antigravity-hub/'
}

fetch_latest_app_build_from_bucket() {
    fetch_all_app_builds_from_bucket | tail -n 1
}

ide_build_exists_for_any_arch() {
    local ide_build="$1"
    local ide_url
    local arch

    for arch in linux-x64 linux-arm; do
        ide_url="https://edgedl.me.gvt1.com/edgedl/release2/j0qc3/antigravity/stable/${ide_build}/${arch}/Antigravity%20IDE.tar.gz"
        if curl -fsSLI --connect-timeout 8 --max-time 15 "$ide_url" >/dev/null 2>&1; then
            return 0
        fi
    done

    return 1
}

fetch_all_ide_builds_from_api() {
    fetch_merged_builds_with_download_page "$IDE_RELEASES_API_URL" 'edgedl/release2/j0qc3/antigravity/stable/[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' 'stable/'
}

fetch_candidate_ide_builds() {
    local pre_fetched_api_builds="${1:-}"
    local version_source="${ANTIGRAVITY_VERSION_SOURCE:-}"
    local short_ver

    if [ ${#IDE_BUILDS[@]} -gt 0 ]; then
        for short_ver in "${!IDE_BUILDS[@]}"; do
            printf '%s\n' "${IDE_BUILDS[$short_ver]}"
        done
    fi

    if [ -n "$version_source" ] && [ -f "$version_source" ]; then
        if grep -q '^IDE_VERSIONS=(' "$version_source" 2>/dev/null; then
            sed -n '/^IDE_VERSIONS=(/,/^)/p' "$version_source" 2>/dev/null
        else
            cat "$version_source" 2>/dev/null
        fi | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' || true
    fi

    fetch_local_cached_builds "Antigravity_IDE_"

    if [ -n "$pre_fetched_api_builds" ]; then
        printf '%s\n' "$pre_fetched_api_builds"
    else
        fetch_all_ide_builds_from_api || true
    fi
}

refresh_ide_versions_from_remote() {
    local -a local_declared_versions=("${IDE_VERSIONS[@]}")
    local current_latest_short latest_verified_ide_build short_ide_version candidate_build api_builds build

    current_latest_short="$(latest_short_version "${local_declared_versions[@]}")"
    seed_builds_from_local_cache "IDE_VERSIONS" "IDE_BUILDS" "Antigravity_IDE_"

    api_builds="$(fetch_all_ide_builds_from_api || true)"
    if [ -z "$api_builds" ]; then
        log_warn "Failed to fetch remote IDE versions; using local version list."
        return 0
    fi
    latest_verified_ide_build=""

    while IFS= read -r candidate_build; do
        if [ -n "$candidate_build" ] && ide_build_exists_for_any_arch "$candidate_build"; then
            latest_verified_ide_build="$candidate_build"
            break
        fi
    done < <(fetch_candidate_ide_builds "$api_builds" | sort -rVu)

    if [ -z "$latest_verified_ide_build" ]; then
        return 0
    fi

    short_ide_version="${latest_verified_ide_build%%-*}"
    if ! contains_short_version "$short_ide_version" "${local_declared_versions[@]}"; then
        if version_gt "$short_ide_version" "$current_latest_short"; then
            log_warn "Found newer IDE version in repository: ${latest_verified_ide_build}"
        else
            log_warn "Found IDE build in repository not present in local IDE_VERSIONS: ${latest_verified_ide_build}"
        fi
    fi

    while IFS= read -r build; do
        if [ -n "$build" ] && ! version_gt "$build" "$latest_verified_ide_build"; then
            register_version_build "IDE_VERSIONS" "IDE_BUILDS" "$build"
        fi
    done < <(printf '%s\n' "$api_builds")

    register_version_build "IDE_VERSIONS" "IDE_BUILDS" "$latest_verified_ide_build"
    sort_version_list "IDE_VERSIONS"

    if [ -n "$current_latest_short" ] && ! has_resolved_build "IDE_BUILDS" "$current_latest_short"; then
        log_warn "Declared IDE version ${current_latest_short} was not found in remote releases or local download/ cache."
    fi
}

is_musl_libc() {
    [ -f /lib/libc.musl-x86_64.so.1 ] || [ -f /lib/libc.musl-aarch64.so.1 ] || ldd /bin/ls 2>&1 | grep -q musl
}

fetch_all_cli_builds_from_api() {
    local api_builds manifest_builds manifest_json arch manifest_arch manifest_libc manifest_url merged_builds

    if ! command -v curl >/dev/null 2>&1; then
        return 1
    fi

    api_builds="$(fetch_builds_from_releases_api "$CLI_RELEASES_API_URL" || true)"
    arch="$(uname -m 2>/dev/null || echo "x86_64")"
    case "$arch" in
        x86_64|amd64) manifest_arch="amd64" ;;
        arm64|aarch64|*arm*) manifest_arch="arm64" ;;
        *) manifest_arch="amd64" ;;
    esac
    manifest_libc=""
    if is_musl_libc; then
        manifest_libc="_musl"
    fi
    manifest_url="${CLI_MANIFEST_BASE_URL}/linux_${manifest_arch}${manifest_libc}.json"
    manifest_json="$(curl -fsSL --compressed --connect-timeout 8 --max-time 20 "$manifest_url" 2>/dev/null || true)"
    manifest_builds=""
    if [ -n "$manifest_json" ]; then
        manifest_builds="$(printf '%s' "$manifest_json" | grep -Eo 'antigravity-cli/[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' | sed -E 's#antigravity-cli/##' || true)"
    fi

    merged_builds="$(merge_build_lists "$api_builds" "$manifest_builds")"
    if [ -n "$merged_builds" ]; then
        printf '%s\n' "$merged_builds"
    fi
}

refresh_versions_from_builds() {
    local array_name="$1"
    local map_name="$2"
    local archive_prefix="$3"
    local label="$4"
    local builds="$5"
    local -n _refresh_versions_ref="$array_name"
    local current_short remote_latest_build remote_short build

    current_short="$(latest_short_version "${_refresh_versions_ref[@]}")"
    seed_builds_from_local_cache "$array_name" "$map_name" "$archive_prefix"

    if [ -z "$builds" ]; then
        log_warn "Failed to fetch remote ${label} versions; using local version list."
        return 0
    fi

    remote_latest_build="$(printf '%s\n' "$builds" | tail -n 1)"
    remote_short="${remote_latest_build%%-*}"

    # 1. Identify and log warnings for newer versions
    if [ -n "$remote_latest_build" ]; then
        if version_gt "$remote_short" "$current_short"; then
            log_warn "Found newer ${label} version in repository: ${remote_latest_build}"
        fi
    fi

    # 2. Update target versions array
    while IFS= read -r build; do
        if [ -n "$build" ]; then
            register_version_build "$array_name" "$map_name" "$build"
        fi
    done < <(printf '%s\n' "$builds")

    sort_version_list "$array_name"

    if [ -n "$current_short" ] && ! has_resolved_build "$map_name" "$current_short"; then
        log_warn "Declared ${label} version ${current_short} was not found in remote releases or local download/ cache."
    fi
}

refresh_app_versions_from_remote() {
    local builds
    builds="$(fetch_all_app_builds_from_bucket || true)"
    refresh_versions_from_builds "APP_VERSIONS" "APP_BUILDS" "Antigravity_" "Antigravity App" "$builds"
}

refresh_cli_versions_from_remote() {
    local builds
    builds="$(fetch_all_cli_builds_from_api || true)"
    refresh_versions_from_builds "CLI_VERSIONS" "CLI_BUILDS" "Antigravity_CLI_" "CLI" "$builds"
}

latest_build_from_map() {
    local map_name="$1"
    local -n builds_ref="$map_name"
    local short_ver

    if [ ${#builds_ref[@]} -eq 0 ]; then
        return 0
    fi

    for short_ver in "${!builds_ref[@]}"; do
        printf '%s %s\n' "$short_ver" "${builds_ref[$short_ver]}"
    done | sort -k1,1V -k2,2V | tail -n 1 | awk '{print $2}'
}

resolve_version_from_map() {
    local input="$1"
    local map_name="$2"
    local -n builds_ref="$map_name"
    local short_ver

    if [ -z "$input" ]; then
        return 0
    fi

    if is_full_build_version "$input"; then
        printf '%s\n' "$input"
        return 0
    fi

    if [ ${#builds_ref[@]} -gt 0 ]; then
        for short_ver in "${!builds_ref[@]}"; do
            if [ "$input" = "$short_ver" ] || [ "$input" = "${builds_ref[$short_ver]}" ]; then
                printf '%s\n' "${builds_ref[$short_ver]}"
                return 0
            fi
        done
    fi

    printf '%s\n' "$input"
}

short_versions_list() {
    local -a versions=("$@")
    local ver
    local out=""

    for ver in "${versions[@]}"; do
        ver="${ver%%-*}"
        if [ -z "$out" ]; then
            out="$ver"
        else
            out="$out/$ver"
        fi
    done

    echo "$out"
}

recent_short_versions_list() {
    local max_items="$1"
    shift
    local -a versions=("$@")
    local total_items=${#versions[@]}
    local start_idx=0
    local i ver
    local out=""

    if [ "$total_items" -gt "$max_items" ]; then
        start_idx=$(( total_items - max_items ))
        out="..."
    fi

    for ((i=start_idx; i<total_items; i++)); do
        ver="${versions[$i]%%-*}"
        if [ -z "$out" ]; then
            out="$ver"
        else
            out="$out/$ver"
        fi
    done

    echo "$out"
}
