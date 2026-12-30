#!/usr/bin/env bash
# ==============================================================================
# FinderPlus — Zero-Dependency Emergency Apple Finder Rollback Script
# Restores -g NSFileViewer, LaunchServices public.folder handler, CreateDesktop,
# and QuitMenuItem back to Apple Finder (honoring pre-activation backup if found).
# Serialized via flock with SystemIntegrationService, propagates NSWorkspace &
# lsregister errors, verifies effective handler via NSWorkspace, and deletes the
# backup snapshot ONLY after all restoration and verification steps succeed.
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
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

BACKUP_JSON="${FP_BACKUP_JSON:-${HOME}/Library/Application Support/FinderPlus/system-integration-backup.json}"
LS_PLIST="${FP_LS_PLIST:-${HOME}/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist}"
LOCK_FILE="${FP_LOCK_FILE:-$(dirname "$BACKUP_JSON")/.$(basename "$BACKUP_JSON").lock}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
APPLE_FINDER_APP="/System/Library/CoreServices/Finder.app"

echo "==> Restoring macOS file viewer & LaunchServices folder handler to Apple Finder..."

/usr/bin/python3 - "$BACKUP_JSON" "$LS_PLIST" "$LOCK_FILE" "$LSREGISTER" "$APPLE_FINDER_APP" <<'PY'
import fcntl
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import time

backup_path, ls_plist_path, lock_file_path, lsregister_path, apple_finder_app = sys.argv[1:6]

os.makedirs(os.path.dirname(lock_file_path) or ".", exist_ok=True)
lock_flags = os.O_CREAT | os.O_RDWR | os.O_CLOEXEC
if hasattr(os, "O_NOFOLLOW"):
    lock_flags |= os.O_NOFOLLOW
lock_fd = os.open(lock_file_path, lock_flags, 0o600)
try:
    fcntl.flock(lock_fd, fcntl.LOCK_EX)

    # 1. Strictly validate backup JSON (if present) BEFORE mutating any system setting!
    backup = {}
    if os.path.lexists(backup_path):
        if os.path.islink(backup_path) or not os.path.isfile(backup_path):
            raise RuntimeError(f"Refusing to read non-regular backup snapshot at {backup_path}")
        with open(backup_path, "r", encoding="utf-8") as f:
            loaded_backup = json.load(f)
        if not isinstance(loaded_backup, dict):
            raise RuntimeError(f"Invalid backup format in {backup_path}")
        for str_key in ("previousNSFileViewer", "previousFolderHandlerBundleID"):
            val = loaded_backup.get(str_key)
            if val is not None and not isinstance(val, str):
                raise RuntimeError(f"Invalid {str_key} type in backup snapshot {backup_path}")
        for bool_key in ("previousFinderCreateDesktop", "previousFinderQuitMenuItem"):
            val = loaded_backup.get(bool_key)
            if val is not None and not isinstance(val, bool):
                raise RuntimeError(f"Invalid {bool_key} type in backup snapshot {backup_path}")
        backup = loaded_backup

    # 2. Fail-safe load & strict type validation of LaunchServices plist BEFORE mutating defaults!
    plist_dir = os.path.dirname(ls_plist_path) or "."
    os.makedirs(plist_dir, exist_ok=True)
    plist_data = {}
    if os.path.lexists(ls_plist_path):
        if os.path.islink(ls_plist_path) or not os.path.isfile(ls_plist_path):
            raise RuntimeError(f"Refusing to overwrite non-regular LaunchServices plist at {ls_plist_path}")
        if os.path.getsize(ls_plist_path) > 0:
            with open(ls_plist_path, "rb") as f:
                loaded = plistlib.load(f)
            if not isinstance(loaded, dict):
                raise RuntimeError(f"Refusing to overwrite non-dict LaunchServices plist at {ls_plist_path}")
            plist_data = loaded

    if "LSHandlers" in plist_data:
        existing_handlers = plist_data["LSHandlers"]
        if not isinstance(existing_handlers, list):
            raise RuntimeError(f"Refusing to overwrite malformed LSHandlers (expected list) in {ls_plist_path}")
        for idx, entry in enumerate(existing_handlers):
            if not isinstance(entry, dict):
                raise RuntimeError(
                    f"Refusing to overwrite malformed LSHandlers[{idx}] (expected dict) in {ls_plist_path}"
                )
            if "LSHandlerContentType" in entry and not isinstance(entry["LSHandlerContentType"], str):
                raise RuntimeError(
                    f"Refusing to overwrite malformed LSHandlerContentType in LSHandlers[{idx}] of {ls_plist_path}"
                )
    else:
        existing_handlers = []

    def defaults_read(domain, key):
        res = subprocess.run(
            ["/usr/bin/defaults", "read", domain, key],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            return None
        return res.stdout.strip()

    def defaults_write(args):
        subprocess.run(["/usr/bin/defaults", "write"] + args, check=True)

    def defaults_delete_if_present(domain, key):
        if defaults_read(domain, key) is not None:
            subprocess.run(["/usr/bin/defaults", "delete", domain, key], check=True)

    # 3. Restore or remove -g NSFileViewer and verify readback.
    prev_viewer = backup.get("previousNSFileViewer")
    if isinstance(prev_viewer, str) and prev_viewer and prev_viewer.lower() != "com.finderplus.app":
        defaults_write(["-g", "NSFileViewer", "-string", prev_viewer])
        if defaults_read("-g", "NSFileViewer") != prev_viewer:
            raise RuntimeError(f"Failed to verify restored -g NSFileViewer == {prev_viewer}")
    else:
        defaults_delete_if_present("-g", "NSFileViewer")
        if defaults_read("-g", "NSFileViewer") is not None:
            raise RuntimeError("Failed to verify deletion of -g NSFileViewer")

    # 4. Restore com.apple.finder CreateDesktop & QuitMenuItem and verify readback.
    prev_desktop = backup.get("previousFinderCreateDesktop")
    if isinstance(prev_desktop, bool):
        defaults_write(["com.apple.finder", "CreateDesktop", "-bool", "true" if prev_desktop else "false"])
        expected_str = "1" if prev_desktop else "0"
        if defaults_read("com.apple.finder", "CreateDesktop") != expected_str:
            raise RuntimeError("Failed to verify restored com.apple.finder CreateDesktop")
    else:
        defaults_delete_if_present("com.apple.finder", "CreateDesktop")
        if defaults_read("com.apple.finder", "CreateDesktop") is not None:
            raise RuntimeError("Failed to verify deletion of com.apple.finder CreateDesktop")

    prev_quit = backup.get("previousFinderQuitMenuItem")
    if isinstance(prev_quit, bool):
        defaults_write(["com.apple.finder", "QuitMenuItem", "-bool", "true" if prev_quit else "false"])
        expected_str = "1" if prev_quit else "0"
        if defaults_read("com.apple.finder", "QuitMenuItem") != expected_str:
            raise RuntimeError("Failed to verify restored com.apple.finder QuitMenuItem")
    else:
        defaults_delete_if_present("com.apple.finder", "QuitMenuItem")
        if defaults_read("com.apple.finder", "QuitMenuItem") is not None:
            raise RuntimeError("Failed to verify deletion of com.apple.finder QuitMenuItem")

    # 5. Determine target public.folder handler & resolve target app bundle URL.
    target_handler = backup.get("previousFolderHandlerBundleID")
    if not isinstance(target_handler, str) or not target_handler or target_handler.lower() == "com.finderplus.app":
        target_handler = "com.apple.finder"

    swift_resolve_and_set = r"""
import Foundation
import AppKit
import UniformTypeIdentifiers

let mode = CommandLine.arguments[1]
let expectedBundleID = CommandLine.arguments[2]
let defaultFinderPath = CommandLine.arguments[3]

if mode == "resolve" {
    let url: URL?
    if expectedBundleID.caseInsensitiveCompare("com.apple.finder") == .orderedSame {
        url = URL(fileURLWithPath: defaultFinderPath, isDirectory: true)
    } else {
        url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: expectedBundleID)
    }
    guard let appURL = url, FileManager.default.fileExists(atPath: appURL.path) else {
        fputs("Target bundle not found for \(expectedBundleID)\n", stderr)
        exit(2)
    }
    print(appURL.path)
    exit(0)
} else if mode == "set" {
    let appPath = CommandLine.arguments[4]
    let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
    let semaphore = DispatchSemaphore(value: 0)
    var setError: Error?
    NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: .folder) { err in
        setError = err
        semaphore.signal()
    }
    let waitResult = semaphore.wait(timeout: .now() + 30)
    if waitResult == .timedOut {
        fputs("NSWorkspace.setDefaultApplication timed out for \(expectedBundleID)\n", stderr)
        exit(3)
    }
    if let err = setError {
        fputs("NSWorkspace.setDefaultApplication failed for \(expectedBundleID): \(err.localizedDescription)\n", stderr)
        exit(4)
    }
    exit(0)
} else if mode == "verify" {
    guard let effectiveURL = NSWorkspace.shared.urlForApplication(toOpen: .folder),
          let effectiveID = Bundle(url: effectiveURL)?.bundleIdentifier else {
        fputs("Unable to resolve effective NSWorkspace folder handler\n", stderr)
        exit(5)
    }
    print(effectiveID)
    if effectiveID.caseInsensitiveCompare(expectedBundleID) != .orderedSame {
        fputs("Effective NSWorkspace folder handler mismatch: expected \(expectedBundleID), got \(effectiveID)\n", stderr)
        exit(6)
    }
    exit(0)
}
fputs("Unknown mode: \(mode)\n", stderr)
exit(1)
"""

    def run_swift_workspace(mode, extra_args=None):
        cmd = ["/usr/bin/swift", "-", mode, target_handler, apple_finder_app] + (extra_args or [])
        return subprocess.run(cmd, input=swift_resolve_and_set, text=True, capture_output=True)

    resolve_res = run_swift_workspace("resolve")
    if resolve_res.returncode != 0:
        raise RuntimeError(
            f"Failed to resolve target application bundle for {target_handler}: {resolve_res.stderr.strip()}"
        )
    target_app_path = resolve_res.stdout.strip()

    # 6. Register target app in LaunchServices (NEVER ignore errors!).
    if os.access(lsregister_path, os.X_OK):
        ls_res = subprocess.run([lsregister_path, "-f", target_app_path], capture_output=True, text=True)
        if ls_res.returncode != 0:
            raise RuntimeError(
                f"lsregister failed for {target_app_path} (exit {ls_res.returncode}): {ls_res.stderr.strip()}"
            )

    # 7. Invoke official NSWorkspace.shared.setDefaultApplication (NEVER swallow errors!).
    set_res = run_swift_workspace("set", [target_app_path])
    if set_res.returncode != 0:
        raise RuntimeError(set_res.stderr.strip() or f"NSWorkspace.setDefaultApplication failed (exit {set_res.returncode})")

    # 8. Atomically rebind public.folder in LaunchServices plist (preserving separate public.directory handler!).
    handlers = [
        h for h in existing_handlers
        if h.get("LSHandlerContentType") != "public.folder"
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
            tmp_f.flush()
            os.fsync(tmp_f.fileno())
        os.replace(tmp_plist_path, ls_plist_path)
    except Exception:
        if os.path.exists(tmp_plist_path):
            try:
                os.unlink(tmp_plist_path)
            except OSError:
                pass
        raise

    # Verify plist readback matches target_handler.
    with open(ls_plist_path, "rb") as f:
        verify_plist = plistlib.load(f)
    verified_plist_entries = [
        h.get("LSHandlerRoleAll")
        for h in verify_plist.get("LSHandlers", [])
        if isinstance(h, dict) and h.get("LSHandlerContentType") == "public.folder"
    ]
    if not any(isinstance(v, str) and v.lower() == target_handler.lower() for v in verified_plist_entries):
        raise RuntimeError(f"LaunchServices plist verification failed for {target_handler}")

    # 9. Verify actual effective OS folder handler via NSWorkspace (NOT merely reading back the plist we wrote!).
    verify_ok = False
    last_verify_err = ""
    for attempt in range(5):
        verify_res = run_swift_workspace("verify")
        if verify_res.returncode == 0:
            verify_ok = True
            break
        last_verify_err = verify_res.stderr.strip() or f"exit {verify_res.returncode}"
        if attempt < 4:
            time.sleep(0.05)

    if not verify_ok:
        raise RuntimeError(f"NSWorkspace effective handler verification failed: {last_verify_err}")

    # 10. Delete backup snapshot ONLY after ALL restoration and verification steps succeeded!
    if os.path.exists(backup_path):
        os.remove(backup_path)
finally:
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
    finally:
        os.close(lock_fd)
PY

if [[ "$RELAUNCH_FINDER" -eq 1 ]]; then
  /usr/bin/killall cfprefsd >/dev/null 2>&1 || true
  /usr/bin/killall Finder >/dev/null 2>&1 || true
  /usr/bin/open -a "$APPLE_FINDER_APP" >/dev/null 2>&1 || true
fi

echo "==> Apple Finder (com.apple.finder) has been restored as the default macOS file manager."
