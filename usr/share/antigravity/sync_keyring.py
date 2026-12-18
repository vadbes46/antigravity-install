#!/usr/bin/env python3
"""Synchronize the active Cockpit Tools OAuth token into GNOME Keyring.

Antigravity 2.41+ / IDE 2.6+ (`agy` hub) read credentials from the
`antigravity-unified` keyring entry (service="gemini"), while Cockpit Tools
1.6.x on Linux writes to the legacy `antigravity` keyring entry and
`~/.gemini/jetski-standalone-oauth-token`.

This script mirrors a new Cockpit Tools switch into `antigravity-unified`,
keeps fallback/CLI token files and Antigravity App desktop metadata in sync,
and (with `--on-switch`) restarts stale background `agy --hub` processes when
the active account changes.
"""

import argparse
import base64
import fcntl
import hashlib
import json
import os
import secrets
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

KEYRING_SERVICE = "gemini"
SOURCE_USERNAME = "antigravity"
UNIFIED_USERNAME = "antigravity-unified"
UNIFIED_LABEL = "Password for 'antigravity-unified' on 'gemini'"
DEFAULT_COLLECTION_PATH = "/org/freedesktop/secrets/aliases/default"
LOGIN_COLLECTION_PATH = "/org/freedesktop/secrets/collection/login"
AICODE_SCOPE = "https://www.googleapis.com/auth/aicode"


def _ensure_dbus_env():
    if os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        return
    runtime_dir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    bus_path = os.path.join(runtime_dir, "bus")
    if os.path.exists(bus_path):
        os.environ["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={bus_path}"


def _decode_jwt_email(id_token):
    if not id_token or "." not in id_token:
        return None
    parts = id_token.split(".")
    if len(parts) < 2:
        return None
    try:
        padded = parts[1] + "=" * (-len(parts[1]) % 4)
        claims = json.loads(base64.urlsafe_b64decode(padded).decode("utf-8"))
        email = claims.get("email")
        return email.strip() if isinstance(email, str) and email.strip() else None
    except Exception:
        return None


def _read_json_file(path):
    if not os.path.isfile(path) or os.path.islink(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def _atomic_write_text(path, text, mode=0o600):
    if os.path.islink(path):
        return False
    parent = os.path.dirname(path)
    if parent:
        if os.path.islink(parent):
            return False
        os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".sync_", dir=parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp_path, path)
        return True
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        return False


def _read_current_cockpit_meta(cockpit_dir):
    data = _read_json_file(os.path.join(cockpit_dir, "current_account.json")) or {}
    email = data.get("email")
    email = email.strip() if isinstance(email, str) and email.strip() else None
    updated_at = data.get("updated_at")
    return email, updated_at


def _format_expiry(expiry_timestamp):
    tz_offset = -time.timezone if time.daylight == 0 else -time.altzone
    tz = timezone(timedelta(seconds=tz_offset))
    return datetime.fromtimestamp(expiry_timestamp, tz).isoformat()


def _secret_tool_lookup(username):
    if not shutil.which("secret-tool"):
        return None, False
    try:
        res = subprocess.run(
            ["secret-tool", "lookup", "service", KEYRING_SERVICE, "username", username],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except Exception:
        return None, False
    if res.returncode == 0 and res.stdout.strip():
        try:
            return json.loads(res.stdout), True
        except Exception:
            return None, True
    if res.returncode == 1 and not res.stderr.strip():
        return None, True
    return None, False


def _secret_tool_store(label, username, payload):
    if not shutil.which("secret-tool"):
        return False
    try:
        res = subprocess.run(
            [
                "secret-tool",
                "store",
                f"--label={label}",
                "service",
                KEYRING_SERVICE,
                "username",
                username,
            ],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        return res.returncode == 0
    except Exception:
        return False


def _open_dbus_collection():
    import dbus

    bus = dbus.SessionBus()
    service = bus.get_object("org.freedesktop.secrets", "/org/freedesktop/secrets")
    service_iface = dbus.Interface(service, "org.freedesktop.Secret.Service")
    _, session_path = service_iface.OpenSession("plain", dbus.String("", variant_level=1))

    last_err = None
    for col_path in (DEFAULT_COLLECTION_PATH, LOGIN_COLLECTION_PATH):
        try:
            col = bus.get_object("org.freedesktop.secrets", col_path)
            col_iface = dbus.Interface(col, "org.freedesktop.Secret.Collection")
            props = dbus.Interface(col, "org.freedesktop.DBus.Properties")
            _ = props.Get("org.freedesktop.Secret.Collection", "Label")
            return bus, col_iface, session_path
        except Exception as exc:
            last_err = exc
    raise RuntimeError(f"Unable to open Secret Service collection: {last_err}")


def _dbus_read_keyring_json(bus, collection_iface, session_path, username):
    import dbus

    attrs = dbus.Dictionary(
        {
            dbus.String("service"): dbus.String(KEYRING_SERVICE),
            dbus.String("username"): dbus.String(username),
        },
        signature="ss",
    )
    item_paths = collection_iface.SearchItems(attrs)
    if not item_paths:
        return None
    item = bus.get_object("org.freedesktop.secrets", item_paths[0])
    item_iface = dbus.Interface(item, "org.freedesktop.Secret.Item")
    secret = item_iface.GetSecret(session_path)
    return json.loads(bytes(secret[2]).decode("utf-8"))


def _dbus_write_keyring_json(collection_iface, session_path, label, username, payload):
    import dbus

    secret_value = json.dumps(payload).encode("utf-8")
    properties = dbus.Dictionary(
        {
            dbus.String("org.freedesktop.Secret.Item.Label"): dbus.String(label),
            dbus.String("org.freedesktop.Secret.Item.Attributes"): dbus.Dictionary(
                {
                    dbus.String("service"): dbus.String(KEYRING_SERVICE),
                    dbus.String("username"): dbus.String(username),
                    dbus.String("xdg:schema"): dbus.String("org.freedesktop.Secret.Generic"),
                },
                signature="ss",
            ),
        },
        signature="sv",
    )
    secret_struct = dbus.Struct(
        (
            dbus.ObjectPath(session_path),
            dbus.ByteArray(b""),
            dbus.ByteArray(secret_value),
            dbus.String("text/plain"),
        ),
        signature="oayays",
    )
    item_path, _ = collection_iface.CreateItem(properties, secret_struct, True)
    return str(item_path)


class KeyringBackend:
    def __init__(self):
        self._dbus_ctx = None

    def _ensure_dbus(self):
        if self._dbus_ctx is None:
            self._dbus_ctx = _open_dbus_collection()
        return self._dbus_ctx

    def read(self, username):
        data, ok = _secret_tool_lookup(username)
        if ok:
            return data
        bus, col_iface, session_path = self._ensure_dbus()
        return _dbus_read_keyring_json(bus, col_iface, session_path, username)

    def write(self, label, username, payload):
        if _secret_tool_store(label, username, payload):
            return f"secret-tool:{KEYRING_SERVICE}/{username}"
        bus, col_iface, session_path = self._ensure_dbus()
        return _dbus_write_keyring_json(col_iface, session_path, label, username, payload)


def _extract_token_payload(source_data):
    token = (source_data or {}).get("token") or {}
    if not isinstance(token, dict):
        return None
    access_token = token.get("access_token")
    refresh_token = token.get("refresh_token")
    expiry = token.get("expiry")
    if not expiry and token.get("expiry_timestamp"):
        expiry = _format_expiry(token["expiry_timestamp"])
    if not access_token or not refresh_token or not expiry:
        return None
    return {
        "access_token": access_token,
        "token_type": token.get("token_type", "Bearer"),
        "refresh_token": refresh_token,
        "expiry": expiry,
    }


def _compute_source_fingerprint(token_payload, email, cockpit_updated_at, fallback_mtime):
    raw = "|".join(
        [
            token_payload.get("refresh_token") or "",
            token_payload.get("access_token") or "",
            str(token_payload.get("expiry") or ""),
            (email or "").lower(),
            str(cockpit_updated_at or ""),
            str(fallback_mtime or ""),
        ]
    )
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def _sync_desktop_profile_state(email):
    if not email:
        return
    profile_dir = os.path.expanduser("~/.config/Antigravity")
    if not os.path.isdir(profile_dir) or os.path.islink(profile_dir):
        return

    # Remove stale credential-user-scope file (matching Cockpit PR #3715).
    scope_path = os.path.join(profile_dir, "credential-user-scope")
    if os.path.isfile(scope_path) and not os.path.islink(scope_path):
        try:
            os.unlink(scope_path)
        except OSError:
            pass

    app_storage_path = os.path.join(profile_dir, "app_storage.json")
    storage = _read_json_file(app_storage_path)
    if storage is not None and storage.get("agy.onboarding.lastLoginUsername") != email:
        storage["agy.onboarding.lastLoginUsername"] = email
        _atomic_write_text(app_storage_path, json.dumps(storage, indent=2), mode=0o600)


def _sync_optional_token_files(gemini_dir, unified_payload, legacy_payload):
    unified_fallback = os.path.join(gemini_dir, "jetski-standalone-oauth-token-unified")
    if os.path.isfile(unified_fallback) and not os.path.islink(unified_fallback):
        _atomic_write_text(unified_fallback, json.dumps(unified_payload), mode=0o600)

    cli_dir = os.path.join(gemini_dir, "antigravity-cli")
    if os.path.isdir(cli_dir) and not os.path.islink(cli_dir):
        cli_token_file = os.path.join(cli_dir, "antigravity-oauth-token")
        if os.path.isfile(cli_token_file) and not os.path.islink(cli_token_file):
            _atomic_write_text(cli_token_file, json.dumps(legacy_payload), mode=0o600)


def _stop_stale_agy_hubs():
    """Stop background `agy --hub` processes so IDE/CLI spawns a fresh hub with the new token."""
    stopped = []
    my_uid = os.getuid()
    my_pid = os.getpid()
    try:
        entries = os.listdir("/proc")
    except OSError:
        return stopped

    for entry in entries:
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid == my_pid:
            continue
        proc_dir = f"/proc/{pid}"
        try:
            if os.stat(proc_dir).st_uid != my_uid:
                continue
            with open(f"{proc_dir}/cmdline", "rb") as f:
                argv = [arg.decode("utf-8", "replace") for arg in f.read().split(b"\0") if arg]
        except OSError:
            continue
        if not argv:
            continue
        exe_name = os.path.basename(argv[0])
        if exe_name == "agy" and "--hub" in argv[1:]:
            try:
                os.kill(pid, signal.SIGTERM)
                stopped.append(pid)
            except OSError:
                pass
    return stopped


def _run_diagnostics(cockpit_dir, unified_data, legacy_data, cockpit_email):
    print("\n--- Cockpit Tools & Keyring Diagnostics ---")
    unified_email = None
    if isinstance(unified_data, dict):
        unified_email = unified_data.get("id_token_email") or _decode_jwt_email(unified_data.get("id_token"))
    legacy_email = None
    if isinstance(legacy_data, dict):
        legacy_email = legacy_data.get("id_token_email") or _decode_jwt_email(legacy_data.get("id_token"))

    print(f"Cockpit current_account.json : {cockpit_email or '(not set)'}")
    print(f"Keyring 'antigravity'        : {legacy_email or ('present (no email)' if legacy_data else '(absent)')}")
    print(f"Keyring 'antigravity-unified': {unified_email or ('present (no email)' if unified_data else '(absent)')}")

    # Check Cockpit Tools configured launch paths (App 2.42+ requires direct ELF binary path for PID matching).
    cockpit_cfg = _read_json_file(os.path.join(cockpit_dir, "config.json"))
    if cockpit_cfg is not None:
        cfg_app = str(cockpit_cfg.get("antigravity_legacy_app_path") or "").strip()
        cfg_ide = str(cockpit_cfg.get("antigravity_app_path") or "").strip()
        print(f"Cockpit App launch path      : {cfg_app or '(auto-detect)'}")
        print(f"Cockpit IDE launch path      : {cfg_ide or '(auto-detect)'}")
        app_bin = "/usr/share/antigravity/antigravity-app"
        if os.path.isfile(app_bin) and cfg_app != app_bin:
            print(
                f"[WARNING] Antigravity App 2.42+ is installed at {app_bin}, "
                f"but Cockpit Tools antigravity_legacy_app_path is {cfg_app or '(empty)'}. "
                "Cockpit Tools will not detect or restart a running App until this is set to "
                f"{app_bin} (run './exec.sh 3')."
            )

    # Check active OAuth access_token scopes via Google tokeninfo (non-fatal).
    active_data = unified_data or legacy_data
    access_token = ((active_data or {}).get("token") or {}).get("access_token")
    if access_token:
        url = "https://oauth2.googleapis.com/tokeninfo?access_token=" + urllib.parse.quote(access_token, safe="")
        try:
            with urllib.request.urlopen(url, timeout=4) as resp:
                info = json.loads(resp.read().decode("utf-8"))
            scopes = str(info.get("scope") or "").split()
            has_aicode = any(s.lower() == AICODE_SCOPE for s in scopes)
            print(f"Active token email (Google)  : {info.get('email') or '(unknown)'}")
            print(f"OAuth scope 'aicode'         : {'OK' if has_aicode else 'MISSING'}")
            if not has_aicode:
                print(
                    "[WARNING] Active OAuth token lacks 'https://www.googleapis.com/auth/aicode'. "
                    "Antigravity App/IDE will keep asking for Google login until you remove this account "
                    "from Cockpit Tools and re-add it via OAuth (browser login)."
                )
        except urllib.error.HTTPError as err:
            if err.code == 400:
                print("Active token scope check     : skipped (access_token expired; will refresh on next launch/switch)")
            else:
                print(f"Active token scope check     : skipped (HTTP {err.code})")
        except Exception as exc:
            print(f"Active token scope check     : skipped ({exc})")

    # Check Cockpit sqlite index vs accounts/*.json for PROXY_ACCOUNT_UNSUPPORTED causes.
    db_path = os.path.join(cockpit_dir, "antigravity_accounts.sqlite")
    accounts_dir = os.path.join(cockpit_dir, "accounts")
    if os.path.isfile(db_path):
        broken = []
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
            for account_id, email in conn.execute("SELECT account_id, email FROM summaries"):
                invalid_chars = any(ch in account_id for ch in ("/", "\\", ":"))
                acct_file = os.path.join(accounts_dir, f"{account_id}.json")
                if invalid_chars:
                    broken.append((email, f"invalid account_id '{account_id}'"))
                elif not os.path.isfile(acct_file):
                    broken.append((email, f"missing detail file '{account_id}.json'"))
            conn.close()
        except Exception as exc:
            print(f"Cockpit account index check  : skipped ({exc})")
        else:
            if broken:
                print("[WARNING] Found broken Cockpit account record(s) that trigger PROXY_ACCOUNT_UNSUPPORTED:")
                for email, reason in broken:
                    print(f"  - {email}: {reason}")
                print("  Fix: delete those card(s) in Cockpit Tools and add them again via OAuth or Export/Import JSON.")
            else:
                print("Cockpit account index check  : OK")


def sync_keyring(on_switch=False, force=False, diagnose=False):
    _ensure_dbus_env()
    cockpit_dir = os.path.expanduser("~/.antigravity_cockpit")
    gemini_dir = os.path.expanduser("~/.gemini")
    state_path = os.path.join(gemini_dir, ".antigravity-sync-state.json")
    fallback_path = os.path.join(gemini_dir, "jetski-standalone-oauth-token")
    lock_path = f"/tmp/antigravity-keyring-sync-{os.getuid()}.lock"

    lock_fd = None
    try:
        lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
    except OSError:
        lock_fd = None

    try:
        backend = KeyringBackend()
        cockpit_email, cockpit_updated_at = _read_current_cockpit_meta(cockpit_dir)

        legacy_keyring = backend.read(SOURCE_USERNAME)
        existing_unified = backend.read(UNIFIED_USERNAME)

        fallback_data = _read_json_file(fallback_path)
        fallback_mtime = None
        if fallback_data is not None:
            try:
                fallback_mtime = int(os.stat(fallback_path).st_mtime_ns)
            except OSError:
                fallback_mtime = None

        source_data = legacy_keyring if _extract_token_payload(legacy_keyring) else None
        if source_data is None and _extract_token_payload(fallback_data):
            source_data = fallback_data

        token_payload = _extract_token_payload(source_data)
        if not token_payload:
            if _extract_token_payload(existing_unified):
                active_email = existing_unified.get("id_token_email") or _decode_jwt_email(
                    existing_unified.get("id_token")
                )
                print(
                    f"Unified keyring already active for {active_email or 'unknown'} "
                    "(no pending legacy Cockpit switch)."
                )
                if diagnose:
                    _run_diagnostics(cockpit_dir, existing_unified, legacy_keyring, cockpit_email)
                return True
            print("No valid OAuth token found in keyring ('antigravity' or 'antigravity-unified').")
            if diagnose:
                _run_diagnostics(cockpit_dir, existing_unified, legacy_keyring, cockpit_email)
            return False

        source_id_token = (source_data or {}).get("id_token")
        email = (
            _decode_jwt_email(source_id_token)
            or ((source_data or {}).get("id_token_email") or "").strip()
            or cockpit_email
        )

        fingerprint = _compute_source_fingerprint(
            token_payload, email, cockpit_updated_at, fallback_mtime
        )
        prev_state = _read_json_file(state_path) or {}
        if (
            not force
            and _extract_token_payload(existing_unified)
            and prev_state.get("source_fingerprint") == fingerprint
        ):
            active_email = existing_unified.get("id_token_email") or _decode_jwt_email(
                existing_unified.get("id_token")
            )
            print(f"Keyring sync up to date (active unified account: {active_email or 'unknown'}).")
            if diagnose:
                _run_diagnostics(cockpit_dir, existing_unified, legacy_keyring, cockpit_email)
            return True

        existing_token = (existing_unified or {}).get("token") or {}
        existing_email = (
            (existing_unified or {}).get("id_token_email")
            or _decode_jwt_email((existing_unified or {}).get("id_token"))
        )
        account_changed = (
            existing_token.get("refresh_token") != token_payload.get("refresh_token")
            or (bool(email) and bool(existing_email) and email.lower() != existing_email.lower())
        )

        # Preserve client-owned fields from existing unified entry, never leaking previous id_token.
        unified_payload = dict(existing_unified) if isinstance(existing_unified, dict) else {}
        writer_id = unified_payload.get("writer_id") or secrets.token_urlsafe(32)
        unified_payload["token"] = token_payload
        unified_payload["auth_method"] = "consumer"
        unified_payload["unified"] = True
        unified_payload["writer_id"] = writer_id
        if email:
            unified_payload["id_token_email"] = email
        else:
            unified_payload.pop("id_token_email", None)
        if source_id_token:
            unified_payload["id_token"] = source_id_token
        else:
            unified_payload.pop("id_token", None)

        legacy_payload = {
            "token": token_payload,
            "auth_method": "consumer",
        }
        if email:
            legacy_payload["id_token_email"] = email
        if source_id_token:
            legacy_payload["id_token"] = source_id_token

        need_write = force or (existing_unified != unified_payload)
        if need_write:
            target_ref = backend.write(UNIFIED_LABEL, UNIFIED_USERNAME, unified_payload)
            print(f"Synchronized unified keyring ({target_ref}) for {email or 'unknown'}")
        else:
            print(f"Unified keyring already matches {email or 'unknown'}")

        _sync_optional_token_files(gemini_dir, unified_payload, legacy_payload)
        _sync_desktop_profile_state(email)

        if os.path.isdir(gemini_dir) and not os.path.islink(gemini_dir):
            _atomic_write_text(
                state_path,
                json.dumps(
                    {
                        "source_fingerprint": fingerprint,
                        "email": email,
                        "synced_at": int(time.time()),
                    }
                ),
                mode=0o600,
            )

        if on_switch and account_changed:
            stopped = _stop_stale_agy_hubs()
            if stopped:
                print(f"Restarted stale agy --hub process(es): {', '.join(str(p) for p in stopped)}")

        if diagnose:
            _run_diagnostics(cockpit_dir, unified_payload, legacy_keyring, cockpit_email)
        return True
    except Exception as exc:
        print(f"Error synchronizing keyring: {exc}", file=sys.stderr)
        return False
    finally:
        if lock_fd is not None:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                os.close(lock_fd)
            except OSError:
                pass


def main():
    parser = argparse.ArgumentParser(description="Synchronize Antigravity unified keyring entry.")
    parser.add_argument(
        "--on-switch",
        action="store_true",
        help="Restart stale background `agy --hub` processes when the active account changes.",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="Rewrite `antigravity-unified` from the Cockpit legacy slot even if already synced.",
    )
    parser.add_argument(
        "--diagnose",
        action="store_true",
        help="Print diagnostic summary (keyring state, OAuth aicode scope, Cockpit account index).",
    )
    args = parser.parse_args()
    return 0 if sync_keyring(on_switch=args.on_switch, force=args.force, diagnose=args.diagnose) else 1


if __name__ == "__main__":
    raise SystemExit(main())
