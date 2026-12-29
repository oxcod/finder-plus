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

backup_path = sys.argv[1]
ls_plist_path = sys.argv[2]

backup = {}
if os.path.exists(backup_path):
    try:
        with open(backup_path, "r", encoding="utf-8") as f:
            backup = json.load(f)
    except Exception:
        backup = {}

def run_defaults(args):
    subprocess.run(["/usr/bin/defaults"] + args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# 1. Restore or remove -g NSFileViewer
prev_viewer = backup.get("previousNSFileViewer")
if isinstance(prev_viewer, str) and prev_viewer and prev_viewer != "com.finderplus.app":
    run_defaults(["write", "-g", "NSFileViewer", "-string", prev_viewer])
else:
    run_defaults(["delete", "-g", "NSFileViewer"])

# 2. Restore com.apple.finder CreateDesktop & QuitMenuItem
prev_desktop = backup.get("previousFinderCreateDesktop")
if isinstance(prev_desktop, bool):
    run_defaults(["write", "com.apple.finder", "CreateDesktop", "-bool", "true" if prev_desktop else "false"])
else:
    run_defaults(["delete", "com.apple.finder", "CreateDesktop"])

prev_quit = backup.get("previousFinderQuitMenuItem")
if isinstance(prev_quit, bool):
    run_defaults(["write", "com.apple.finder", "QuitMenuItem", "-bool", "true" if prev_quit else "false"])
else:
    run_defaults(["delete", "com.apple.finder", "QuitMenuItem"])

# 3. Rebind public.folder in LaunchServices back to com.apple.finder (or pre-activation non-FinderPlus handler)
target_handler = backup.get("previousFolderHandlerBundleID")
if not isinstance(target_handler, str) or not target_handler or target_handler.lower() == "com.finderplus.app":
    target_handler = "com.apple.finder"

os.makedirs(os.path.dirname(ls_plist_path), exist_ok=True)
plist_data = {}
if os.path.exists(ls_plist_path):
    try:
        with open(ls_plist_path, "rb") as f:
            loaded = plistlib.load(f)
            if isinstance(loaded, dict):
                plist_data = loaded
    except Exception:
        plist_data = {}

handlers = [
    h for h in plist_data.get("LSHandlers", [])
    if isinstance(h, dict) and h.get("LSHandlerContentType") not in ("public.folder", "public.directory")
]
handlers.append({
    "LSHandlerContentType": "public.folder",
    "LSHandlerRoleAll": target_handler,
})
plist_data["LSHandlers"] = handlers

with open(ls_plist_path, "wb") as f:
    plistlib.dump(plist_data, f, fmt=plistlib.FMT_BINARY)

# 4. Remove consumed backup file
if os.path.exists(backup_path):
    try:
        os.remove(backup_path)
    except OSError:
        pass
PY

# 5. Flush LaunchServices registration for Apple Finder
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$APPLE_FINDER_APP" >/dev/null 2>&1 || true
fi

if [[ "$RELAUNCH_FINDER" -eq 1 ]]; then
  /usr/bin/killall cfprefsd >/dev/null 2>&1 || true
  /usr/bin/killall Finder >/dev/null 2>&1 || true
  /usr/bin/open -a "$APPLE_FINDER_APP" >/dev/null 2>&1 || true
fi

echo "==> Apple Finder (com.apple.finder) has been restored as the default macOS file manager."
