#!/usr/bin/env python3
"""Temporary user-cache experiment: show Apple Maps with the CN or KR resource manifest.

Only ResourceManifest.pbd and ActiveTileGroup.pbd in the current user's
GeoServices cache are changed. Every apply is backed up first and restored
automatically after the lease. Switching region always restores the pristine
cache first, so CN and KR never build on each other.
"""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
import struct
import subprocess
import sys
import time
import uuid
from urllib.parse import parse_qs, urlencode, urlsplit, urlunsplit

ROOT = Path(__file__).resolve().parent
STATE = ROOT / ".state"
CACHE = Path.home() / "Library/Caches/GeoServices"
FILES = ("ResourceManifest.pbd", "ActiveTileGroup.pbd")
SESSION = STATE / "cache-session.json"
GEOD = "/System/Library/PrivateFrameworks/GeoServices.framework/Versions/A/XPCServices/com.apple.geod.xpc/Contents/MacOS/com.apple.geod"
MAPS = "/System/Applications/Maps.app/Contents/MacOS/Maps"
REGIONS = {
    "CN": (b"dispatcher.is.autonavi.com", b"direction2.is.autonavi.com"),
    "KR": (b"gspe19-kr-ssl.ls.apple.com", b"gsp-ssl-kr.ls.apple.com"),
}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def varint(data, offset):
    value = 0
    for shift in range(0, 70, 7):
        if offset >= len(data):
            raise ValueError("Truncated protobuf varint")
        byte = data[offset]
        offset += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, offset
    raise ValueError("Oversized protobuf varint")


def encode_varint(value):
    result = bytearray()
    while value > 127:
        result.append((value & 127) | 128)
        value >>= 7
    result.append(value)
    return bytes(result)


def fields(data):
    offset = 0
    while offset < len(data):
        start = offset
        tag, offset = varint(data, offset)
        number, wire = tag >> 3, tag & 7
        if number == 0:
            raise ValueError("Invalid protobuf field")
        if wire == 0:
            payload_start = offset
            _, offset = varint(data, offset)
        elif wire == 2:
            length, offset = varint(data, offset)
            payload_start = offset
            offset += length
        elif wire in (1, 5):
            payload_start = offset
            offset += 8 if wire == 1 else 4
        else:
            raise ValueError("Unsupported protobuf wire type")
        if offset > len(data):
            raise ValueError("Truncated protobuf field")
        yield number, wire, data[payload_start:offset], data[start:offset]


def manifest_url(cache):
    metadata = [data for number, wire, data, _ in fields(cache) if number == 2 and wire == 2]
    urls = [data.decode() for blob in metadata for number, wire, data, _ in fields(blob) if number == 3 and wire == 2]
    if len(urls) != 1:
        raise ValueError("Unrecognized Apple cache metadata")
    parts = urlsplit(urls[0])
    if parts.scheme != "https" or parts.hostname != "gspe35-ssl.ls.apple.com" or parts.path != "/geo_manifest/dynamic/config":
        raise ValueError("Unexpected manifest endpoint")
    return urls[0]


def validate_resources(replacement, country):
    if country not in REGIONS:
        raise ValueError("Unsupported map region: " + country)
    if len(replacement) < 10000 or not all(marker in replacement for marker in REGIONS[country]):
        raise ValueError("Response does not contain the expected " + country + " resources")
    list(fields(replacement))


def refresh_timestamp(metadata):
    stamped = False
    parts = []
    for number, wire, data, raw in fields(metadata):
        if number == 1 and wire == 1:
            if stamped:
                raise ValueError("Unrecognized Apple cache metadata")
            parts.append(raw[:-8] + struct.pack("<d", time.time()))
            stamped = True
        else:
            parts.append(raw)
    if not stamped:
        raise ValueError("Apple cache metadata has no fetch timestamp")
    return b"".join(parts)


def wrap_manifest(original, replacement, country):
    items = list(fields(original))
    if sum(number == 1 and wire == 2 for number, wire, _, _ in items) != 1:
        raise ValueError("Unrecognized Apple cache envelope")
    validate_resources(replacement, country)  # Validate before touching a live file.
    manifest_url(original)  # Reject an unexpected local cache format.
    parts = []
    for number, wire, data, raw in items:
        if number == 1 and wire == 2:
            parts.append(b"\x0a" + encode_varint(len(replacement)) + replacement)
        elif number == 2 and wire == 2:
            # Stamp the envelope as just-fetched; geod re-downloads stale manifests at launch.
            metadata = refresh_timestamp(data)
            parts.append(b"\x12" + encode_varint(len(metadata)) + metadata)
        else:
            parts.append(raw)
    return b"".join(parts)


def download(country, original):
    parts = urlsplit(manifest_url(original))
    query = parse_qs(parts.query, keep_blank_values=True)
    query["country_code"] = [country]
    url = urlunsplit((parts.scheme, parts.netloc, parts.path, urlencode(query, doseq=True), ""))
    command = ["/usr/bin/curl", "--noproxy", "*", "--fail", "--silent", "--show-error", "--compressed", "--connect-timeout", "10", "--max-time", "25", url]
    data = subprocess.run(command, check=True, capture_output=True).stdout
    validate_resources(data, country)
    return data


def private_state():
    STATE.mkdir(mode=0o700, exist_ok=True)
    STATE.chmod(0o700)


def atomic_write(path, data, mode=0o600):
    if path.is_symlink():
        raise ValueError("Refusing a symlink: " + str(path))
    temporary = path.with_name(".AppleMapsProxy-" + uuid.uuid4().hex + ".tmp")
    try:
        with temporary.open("xb") as stream:
            os.chmod(temporary, mode)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def load_session():
    return json.loads(SESSION.read_text()) if SESSION.exists() else {}


def save_session(session):
    atomic_write(SESSION, (json.dumps(session, indent=2) + "\n").encode())


def processes(executable):
    result = subprocess.run(["/bin/ps", "-axo", "pid=,uid=,comm="], capture_output=True, text=True, check=True)
    matches = []
    for line in result.stdout.splitlines():
        row = line.strip().split(None, 2)
        if len(row) == 3 and int(row[1]) == os.getuid() and row[2] == executable:
            matches.append(int(row[0]))
    return matches


def stop_processes(executable):
    pids = processes(executable)
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if not any(pid in processes(executable) for pid in pids):
            return
        time.sleep(0.1)
    raise RuntimeError("Process did not exit normally; no force-kill attempted")


def set_immutable(path, on):
    if path.exists() and not path.is_symlink():
        flags = path.stat().st_flags
        target = flags | stat.UF_IMMUTABLE if on else flags & ~stat.UF_IMMUTABLE
        if target != flags:
            os.chflags(path, target)


def restore(session_id=None):
    session = load_session()
    if not session.get("active") or (session_id and session["id"] != session_id):
        return
    # Validate ALL backups before interrupting geod or overwriting any cache.
    for name, entry in session["files"].items():
        if name not in FILES:
            raise ValueError("Unexpected recovery filename")
        backup = STATE / session["id"] / name
        if entry["existed"] and digest(backup.read_bytes()) != entry["sha256"]:
            raise RuntimeError("Backup validation failed: " + name)
    stop_processes(GEOD)
    for name in FILES:
        set_immutable(CACHE / name, False)  # Release the lease lock before writing anything back.
    for name, entry in session["files"].items():
        target = CACHE / name
        if entry["existed"]:
            atomic_write(target, (STATE / session["id"] / name).read_bytes(), entry["mode"])
            os.utime(target, ns=(entry["atime_ns"], entry["mtime_ns"]))
        elif target.exists():
            # Preserve files generated by Apple during this experiment.
            os.replace(target, STATE / session["id"] / (name + ".generated"))
    session["active"] = False
    session["restored_at"] = time.time()
    session["verified_restore"] = all(not entry["existed"] or digest((CACHE / name).read_bytes()) == entry["sha256"] for name, entry in session["files"].items())
    save_session(session)
    print(json.dumps({"restored": session["verified_restore"]}))


def apply(country, lease_seconds):
    private_state()
    # Download and validate before closing any app or touching any cache.
    replacement = download(country, (CACHE / FILES[0]).read_bytes())
    stop_processes(MAPS)
    restore()  # Switching region: start from the pristine cache, never from another region's.
    stop_processes(GEOD)
    for name in FILES:
        set_immutable(CACHE / name, False)  # Clear a stale lock left by a crashed lease.
    # Read and snapshot only after the existing geod has exited.
    original = (CACHE / FILES[0]).read_bytes()
    patched = wrap_manifest(original, replacement, country)
    session_id = "cache-" + time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
    backup_dir = STATE / session_id
    backup_dir.mkdir(mode=0o700)
    entries = {}
    for name in FILES:
        target = CACHE / name
        if target.is_symlink():
            raise ValueError("Refusing a symlink")
        if target.exists():
            info = target.stat()
            data = target.read_bytes()
            atomic_write(backup_dir / name, data)
            entries[name] = {"existed": True, "sha256": digest(data), "mode": stat.S_IMODE(info.st_mode), "atime_ns": info.st_atime_ns, "mtime_ns": info.st_mtime_ns}
        else:
            entries[name] = {"existed": False}
    session = {"id": session_id, "country": country, "active": True, "expires_at": time.time() + lease_seconds, "files": entries}
    save_session(session)  # Recovery exists BEFORE the first live write.
    try:
        atomic_write(CACHE / FILES[0], patched, entries[FILES[0]]["mode"])
        set_immutable(CACHE / FILES[0], True)  # macOS 27.3+: geod rewrites the manifest at every launch otherwise.
        (CACHE / FILES[1]).unlink(missing_ok=True)  # Already backed up above; let geod regenerate it.
        with (backup_dir / "watchdog.log").open("a") as log:
            subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "watchdog", session_id], stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    except BaseException:
        restore(session_id)
        raise
    print(json.dumps({"applied": True, "country": country, "session": session_id, "expires_in_seconds": lease_seconds}))


def watchdog(session_id):
    while True:
        session = load_session()
        if session.get("id") != session_id or not session.get("active"):
            return  # Restored manually, or superseded by a newer region switch.
        if time.time() >= session["expires_at"]:
            with (STATE / "cache.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                restore(session_id)
            return
        time.sleep(1)


def status():
    manifest = CACHE / FILES[0]
    original = manifest.read_bytes() if manifest.exists() else b""
    session = load_session()
    print(json.dumps({"active": session.get("active", False), "session_country": session.get("country"), "cache_regions": [country for country, markers in REGIONS.items() if all(m in original for m in markers)]}))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("apply", "restore", "status", "watchdog"))
    parser.add_argument("target", nargs="?", help="apply: " + "/".join(REGIONS) + "; watchdog: session id")
    parser.add_argument("--lease-seconds", type=int, default=300)
    args = parser.parse_args()
    if os.getuid() == 0:
        parser.error("Run as your normal user, never sudo")
    if not 15 <= args.lease_seconds <= 1800:
        parser.error("Lease must be between 15 and 1800 seconds")
    if args.command == "apply" and args.target not in REGIONS:
        parser.error("apply requires one of: " + ", ".join(REGIONS))
    if args.command == "watchdog" and not args.target:
        parser.error("watchdog requires a session id")
    private_state()
    if args.command == "watchdog":
        watchdog(args.target)
        return
    with (STATE / "cache.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.command == "apply":
            apply(args.target, args.lease_seconds)
        elif args.command == "restore":
            stop_processes(MAPS)
            restore()
        else:
            status()


if __name__ == "__main__":
    main()
