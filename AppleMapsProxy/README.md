# Apple Maps CN/KR Cache Lab

Verified on an Apple Silicon Mac — originally on macOS 27.0.1 / 26A434, re-verified on macOS 27.3 / 26C62: fetching the China resource manifest from a network Apple identifies as Japan, then applying it temporarily to the stock Apple Maps app, returns results for place search, base map, driving routes, and transit routes.

This approach switches the current user's cache only — no system proxy, DNS, VPN, certificate, or administrator rights. Experiments are time-limited (5 minutes by default) with nothing installed at login.

The scripts in this project are MIT-licensed and live in this directory. The cache experiment itself uses only the Python standard library.

Double-click **maps-cn.command** or **maps-kr.command** to download the configuration and reopen Maps. To end early, double-click **maps-restore.command**. The automatic restore at lease expiry puts the original cache back and restarts the current user's geod; if the Maps window still shows the old view, use the restore button to reopen Maps.

The scripts use the machine's existing `/usr/bin/python3` and `/usr/bin/curl`. Another Mac without the Command Line Tools may need to install them first. A failed download or an unrecognized cache format stops the tool before anything is modified.

## Scope of changes

The tool writes only two files in the current user's `~/Library/Caches/GeoServices/`:

- `ResourceManifest.pbd`: keeps Apple's original cache envelope and metadata, temporarily replacing the resource manifest inside it with the CN or KR content returned by Apple. Since macOS 27.3, geod re-downloads this file at every launch, so the envelope's fetch timestamp is restamped and the patched file is locked with the user-immutable flag (`chflags uchg`) for the duration of the lease. Every restore path (`restore`, the watchdog, and the next `apply`) clears the flag before writing anything back.
- `ActiveTileGroup.pbd`: the original file is moved to the project backup directory so geod regenerates an active configuration consistent with the manifest.

Before switching, Maps and the current user's geod are quit normally; the system geod and other users are never touched. Both original files are backed up first with their SHA-256 recorded; restore validates every backup, then writes back the original bytes, file modes, and timestamps. Backups live in `.state/` and are not committed to version control. Map favorites and search history are out of scope; normal use of Maps still produces its usual history and cache.

**geod is the shared MapKit service, so during an experiment, map views in other apps of the same user may also adopt this configuration.** This is not sandboxed to the Maps app alone. While the CN configuration is active, overseas map features and rendering may also change.

This is an experiment that depends on a private macOS cache format. A system manifest refresh, OS update, or cache format change may revert Maps to the international version or break the tool. Do not treat it as a verified long-running service; it is time-limited by design.

**The watchdog restore only runs while its process is alive.** If the Mac sleeps or reboots during a lease, the cache stays modified (and the manifest stays locked) until the next `apply` (which always restores first) or a manual `restore`. In a pinch, the lock can also be released by hand: `chflags nouchg ~/Library/Caches/GeoServices/ResourceManifest.pbd`.

## CN and KR switching

CN and KR share the same cache envelope, and only one region can be active at a time: the manifest carries exactly one endpoint per service class (AutoNavi for China, Apple's Korean servers for KR) and one source per base-map tile style, so they cannot be merged.

The two regions never contaminate each other: every `apply` first restores the previous modification, then patches the pristine cache. Switching CN → KR or KR → CN is just a double-click on the corresponding **.command** — no manual restore in between.

## Command line

```sh
/usr/bin/python3 cache_lab.py apply CN   # or KR; auto-restores after 300 s by default
/usr/bin/python3 cache_lab.py status
/usr/bin/python3 cache_lab.py restore
```

`apply` downloads and validates first, and only then quits Maps and modifies the cache. Never use sudo.

## Tests

```sh
python3 -m unittest discover -s tests -v
```
