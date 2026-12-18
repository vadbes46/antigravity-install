#!/usr/bin/env python3
"""Synchronize the active Cockpit Tools OAuth token into GNOME Keyring.

Antigravity 2.41+ reads credentials from the `antigravity-unified` keyring
entry (service="gemini"), while Cockpit Tools 1.6.x writes to the `antigravity`
keyring entry. This script reads the active token from `antigravity` and mirrors
it into `antigravity-unified`.
"""

import base64
import json
import os
import secrets
import time
from datetime import datetime, timedelta, timezone

import dbus

KEYRING_SERVICE = "gemini"
SOURCE_USERNAME = "antigravity"
UNIFIED_USERNAME = "antigravity-unified"
UNIFIED_LABEL = "Password for 'antigravity-unified' on 'gemini'"
LOGIN_COLLECTION_PATH = "/org/freedesktop/secrets/collection/login"


def _decode_jwt_email(id_token):
    if not id_token or "." not in id_token:
        return None
    parts = id_token.split(".")
    if len(parts) < 2:
        return None
    try:
        padded = parts[1] + "=" * (-len(parts[1]) % 4)
        claims = json.loads(base64.urlsafe_b64decode(padded).decode("utf-8"))
        return claims.get("email")
    except Exception:
        return None


def _read_current_cockpit_email(cockpit_dir):
    current_file = os.path.join(cockpit_dir, "current_account.json")
    if not os.path.exists(current_file):
        return None
    try:
        with open(current_file, "r", encoding="utf-8") as f:
            return json.load(f).get("email")
    except Exception:
        return None


def _format_expiry(expiry_timestamp):
    tz_offset = -time.timezone if time.daylight == 0 else -time.altzone
    tz = timezone(timedelta(seconds=tz_offset))
    return datetime.fromtimestamp(expiry_timestamp, tz).isoformat()


def _read_keyring_json(bus, collection_iface, session_path, username):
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


def _write_keyring_json(collection_iface, session_path, label, username, payload):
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
    return item_path


def _extract_token_payload(source_data):
    token = (source_data or {}).get("token") or {}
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


def sync_keyring():
    cockpit_dir = os.path.expanduser("~/.antigravity_cockpit")
    current_email = _read_current_cockpit_email(cockpit_dir)

    try:
        bus = dbus.SessionBus()
        service = bus.get_object("org.freedesktop.secrets", "/org/freedesktop/secrets")
        service_iface = dbus.Interface(service, "org.freedesktop.Secret.Service")
        _, session_path = service_iface.OpenSession("plain", dbus.String("", variant_level=1))

        login_collection = bus.get_object("org.freedesktop.secrets", LOGIN_COLLECTION_PATH)
        collection_iface = dbus.Interface(login_collection, "org.freedesktop.Secret.Collection")

        source_data = _read_keyring_json(bus, collection_iface, session_path, SOURCE_USERNAME)
        token_payload = _extract_token_payload(source_data)
        if not token_payload:
            print("Error: No valid OAuth token found in keyring entry 'antigravity'.")
            return False

        email = _decode_jwt_email((source_data or {}).get("id_token")) or current_email
        existing_unified = _read_keyring_json(bus, collection_iface, session_path, UNIFIED_USERNAME)
        writer_id = (existing_unified or {}).get("writer_id") or secrets.token_urlsafe(32)

        unified_payload = {
            "token": token_payload,
            "auth_method": "consumer",
            "unified": True,
            "writer_id": writer_id,
        }
        if email:
            unified_payload["id_token_email"] = email

        item_path = _write_keyring_json(
            collection_iface, session_path, UNIFIED_LABEL, UNIFIED_USERNAME, unified_payload
        )
        print(f"Successfully synchronized unified keyring: {item_path} for {email or 'unknown'}")
        return True
    except Exception as e:
        print(f"Error synchronizing keyring: {e}")
        return False


if __name__ == "__main__":
    raise SystemExit(0 if sync_keyring() else 1)
