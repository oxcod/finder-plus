#!/usr/bin/env bash
# ==============================================================================
# FinderPlus — Zero-Dependency Emergency Apple Finder Rollback Script
# Restores -g NSFileViewer, LaunchServices public.folder handler, CreateDesktop,
# and QuitMenuItem back to Apple Finder (honoring pre-activation backup if found).
# ==============================================================================
set -euo pipefail

RELAUNCH_FINDER=1
for arg in "$@"; do
  case "$arg" in
    --no-relaunch|--quiet)
      RELAUNCH_FINDER=0
      ;;
    -h|--help)
      echo "Usage: $(basename "$0") [--no-relaunch]"
      echo "Atomically restores Apple Finder (com.apple.finder) as the default macOS file manager."
      exit 0
      ;;
  esac
done

BACKUP_JSON="${HOME}/Library/Application Support/FinderPlus/system-integration-backup.json"
LS_PLIST="${HOME}/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
APPLE_FINDER_APP="/System/Library/CoreServices/Finder.app"

echo "==> Restoring macOS file viewer & LaunchServices folder handler to Apple Finder..."

/usr/bin/python3 - "$BACKUP_JSON" "$LS_PLIST" <<'PY'
import json
import os
import plistlib
import subprocess
import sys
import tempfile

backup_path = sys.argv[1]
ls_plist_path = sys.argv[2]

backup = {}
if os.path.exists(backup_path):
    with open(backup_path, "r", encoding="utf-8") as f:
        loaded_backup = json.load(f)
        if not isinstance(loaded_backup, dict):
            raise RuntimeError(f"Invalid backup format in {backup_path}")
        backup = loaded_backup

def defaults_exists(domain, key):
    res = subprocess.run(
        ["/usr/bin/defaults", "read", domain, key],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return res.returncode == 0

def defaults_write(args):
    subprocess.run(["/usr/bin/defaults", "write"] + args, check=True)

def defaults_delete_if_present(domain, key):
    if defaults_exists(domain, key):
        subprocess.run(["/usr/bin/defaults", "delete", domain, key], check=True)

# 1. Fail-safe load of LaunchServices plist BEFORE mutating defaults so we never clobber an unreadable plist!
plist_dir = os.path.dirname(ls_plist_path)
os.makedirs(plist_dir, exist_ok=True)
plist_data = {}
if os.path.exists(ls_plist_path) and os.path.getsize(ls_plist_path) > 0:
    with open(ls_plist_path, "rb") as f:
        loaded = plistlib.load(f)
        if not isinstance(loaded, dict):
            raise RuntimeError(f"Refusing to overwrite non-dict LaunchServices plist at {ls_plist_path}")
        plist_data = loaded

# 2. Restore or remove -g NSFileViewer
prev_viewer = backup.get("previousNSFileViewer")
if isinstance(prev_viewer, str) and prev_viewer and prev_viewer != "com.finderplus.app":
    defaults_write(["-g", "NSFileViewer", "-string", prev_viewer])
else:
    defaults_delete_if_present("-g", "NSFileViewer")

# 3. Restore com.apple.finder CreateDesktop & QuitMenuItem
prev_desktop = backup.get("previousFinderCreateDesktop")
if isinstance(prev_desktop, bool):
    defaults_write(["com.apple.finder", "CreateDesktop", "-bool", "true" if prev_desktop else "false"])
else:
    defaults_delete_if_present("com.apple.finder", "CreateDesktop")

prev_quit = backup.get("previousFinderQuitMenuItem")
if isinstance(prev_quit, bool):
    defaults_write(["com.apple.finder", "QuitMenuItem", "-bool", "true" if prev_quit else "false"])
else:
    defaults_delete_if_present("com.apple.finder", "QuitMenuItem")

# 4. Rebind public.folder in LaunchServices (preserving any separate public.directory handler!)
target_handler = backup.get("previousFolderHandlerBundleID")
if not isinstance(target_handler, str) or not target_handler or target_handler.lower() == "com.finderplus.app":
    target_handler = "com.apple.finder"

existing_handlers = plist_data.get("LSHandlers", [])
if not isinstance(existing_handlers, list):
    raise RuntimeError(f"Refusing to overwrite malformed LSHandlers in {ls_plist_path}")

handlers = [
    h for h in existing_handlers
    if isinstance(h, dict) and h.get("LSHandlerContentType") != "public.folder"
]
handlers.append({
    "LSHandlerContentType": "public.folder",
    "LSHandlerRoleAll": target_handler,
})
plist_data["LSHandlers"] = handlers

tmp_fd, tmp_plist_path = tempfile.mkstemp(prefix=".launchservices-", suffix=".plist", dir=plist_dir)
try:
    with os.fdopen(tmp_fd, "wb") as tmp_f:
        plistlib.dump(plist_data, tmp_f, fmt=plistlib.FMT_BINARY)
    os.replace(tmp_plist_path, ls_plist_path)
except Exception:
    if os.path.exists(tmp_plist_path):
        try:
            os.unlink(tmp_plist_path)
        except OSError:
            pass
    raise

# 5. Remove backup snapshot ONLY after all restore steps above succeeded!
if os.path.exists(backup_path):
    os.remove(backup_path)
PY

# 6. Flush LaunchServices registration for Apple Finder
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$APPLE_FINDER_APP" >/dev/null 2>&1 || true
fi

if [[ "$RELAUNCH_FINDER" -eq 1 ]]; then
  /usr/bin/killall cfprefsd >/dev/null 2>&1 || true
  /usr/bin/killall Finder >/dev/null 2>&1 || true
  /usr/bin/open -a "$APPLE_FINDER_APP" >/dev/null 2>&1 || true
fi

echo "==> Apple Finder (com.apple.finder) has been restored as the default macOS file manager."
