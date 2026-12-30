#!/usr/bin/env bash
# ==============================================================================
# FinderPlus — Release .app Bundle Builder, CoreGraphics Icon Renderer & Installer
# Usage:
#   ./scripts/build-app-bundle.sh            # Builds signed build/FinderPlus.app
#   ./scripts/build-app-bundle.sh --install  # Installs to /Applications & installs `fp` CLI
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_NAME="FinderPlus"
BUNDLE_ID="com.finderplus.app"

INSTALL_APP=0
INSTALL_BUNDLE_ONLY=0
CUSTOM_SRC_BUNDLE=""
CUSTOM_DEST_APP=""
CUSTOM_CLI_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install)
      INSTALL_APP=1
      shift
      ;;
    --install-bundle)
      if [[ $# -lt 3 ]]; then
        echo "Usage: $(basename "$0") --install-bundle <src_bundle> <dest_app> [cli_dir]" >&2
        exit 1
      fi
      INSTALL_BUNDLE_ONLY=1
      CUSTOM_SRC_BUNDLE="$2"
      CUSTOM_DEST_APP="$3"
      shift 3
      if [[ $# -gt 0 && "$1" != -* ]]; then
        CUSTOM_CLI_DIR="$1"
        shift
      fi
      ;;
    -h|--help)
      echo "Usage: $(basename "$0") [--install]"
      echo "  Builds release FinderPlus binary, renders AppIcon.icns via CoreGraphics,"
      echo "  packages build/FinderPlus.app, signs with ad-hoc codesign, and optionally"
      echo "  installs to /Applications/FinderPlus.app + installs 'fp' CLI launcher."
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

is_managed_fp_launcher() {
  local candidate="$1"
  if [[ -L "$candidate" ]]; then
    local link_target
    link_target="$(readlink "$candidate" 2>/dev/null || true)"
    case "$link_target" in
      *FinderPlus.app*|*/FinderPlus)
        return 0
        ;;
      *)
        return 1
        ;;
    esac
  elif [[ -f "$candidate" ]]; then
    if head -c 512 "$candidate" 2>/dev/null | grep -q "# FinderPlus CLI Launcher"; then
      return 0
    fi
    return 1
  fi
  return 1
}

write_fp_launcher() {
  local dest_path="$1"
  local installed_bin="$2"
  local single_quoted_bin="'${installed_bin//\'/\'\\\'\'}'"
  local dest_dir
  dest_dir="$(dirname "$dest_path")"
  mkdir -p "$dest_dir"

  local existed_managed=0
  if [[ -e "$dest_path" || -L "$dest_path" ]]; then
    if ! is_managed_fp_launcher "$dest_path"; then
      echo "    Warning: Skipping ${dest_path} (unrelated third-party binary detected)" >&2
      return 0
    fi
    existed_managed=1
  fi

  # Create an exclusive temp file via mktemp (never predictable PID-based temp names) and NEVER remove the existing
  # launcher before the new launcher is completely written, chmod'd, and syntax-verified.
  local tmp_path
  tmp_path="$(/usr/bin/mktemp "${dest_dir}/.fp-launcher.XXXXXX")"

  if ! cat > "$tmp_path" <<EOF
#!/bin/bash
# FinderPlus CLI Launcher (managed by com.finderplus.app)
set -euo pipefail

TARGET_EXEC=${single_quoted_bin}

SCAN_ARGS=("\$@")
SCAN_IDX=0
while [[ \$SCAN_IDX -lt \${#SCAN_ARGS[@]} ]]; do
  arg="\${SCAN_ARGS[\$SCAN_IDX]}"
  if [[ "\$arg" == "--" ]]; then
    break
  fi
  case "\$arg" in
    --window-size|--search)
      SCAN_IDX=\$((SCAN_IDX + 2))
      continue
      ;;
    -h|--help|-v|--version|--activate-default|--restore-finder)
      exec "\$TARGET_EXEC" "\$@"
      ;;
  esac
  SCAN_IDX=\$((SCAN_IDX + 1))
done

APP_BUNDLE=""
case "\$TARGET_EXEC" in
  *.app/Contents/MacOS/*)
    APP_BUNDLE="\${TARGET_EXEC%%/Contents/MacOS/*}"
    ;;
esac

if [[ -z "\$APP_BUNDLE" || ! -d "\$APP_BUNDLE" ]]; then
  exec "\$TARGET_EXEC" "\$@"
fi

resolve_abs_path() {
  local p="\$1"
  if [[ "\$p" != /* ]]; then
    p="\${PWD}/\${p}"
  fi
  if [[ -d "\$p" ]]; then
    (cd "\$p" 2>/dev/null && pwd) || printf '%s\n' "\$p"
  elif [[ -e "\$p" || -L "\$p" ]]; then
    local dir base
    dir="\$(cd "\$(dirname "\$p")" 2>/dev/null && pwd)" || dir="\$(dirname "\$p")"
    base="\$(basename "\$p")"
    if [[ "\$dir" == "/" ]]; then
      printf '/%s\n' "\$base"
    else
      printf '%s/%s\n' "\$dir" "\$base"
    fi
  else
    printf '%s\n' "\$p"
  fi
}

RESOLVED_PATHS=()
EXTRA_ARGS=()
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -d|--dual)
      shift
      ;;
    --window-size|--search)
      EXTRA_ARGS+=("\$1")
      if [[ \$# -gt 1 ]]; then
        EXTRA_ARGS+=("\$2")
        shift 2
      else
        shift
      fi
      ;;
    --window-size=*|--search=*)
      EXTRA_ARGS+=("\$1")
      shift
      ;;
    --)
      shift
      while [[ \$# -gt 0 ]]; do
        RESOLVED_PATHS+=("\$(resolve_abs_path "\$1")")
        shift
      done
      ;;
    -*)
      EXTRA_ARGS+=("\$1")
      shift
      ;;
    *)
      RESOLVED_PATHS+=("\$(resolve_abs_path "\$1")")
      shift
      ;;
  esac
done

if [[ \${#RESOLVED_PATHS[@]} -eq 0 ]]; then
  RESOLVED_PATHS+=("\$PWD")
fi

if [[ \${#EXTRA_ARGS[@]} -gt 0 ]]; then
  exec /usr/bin/open -a "\$APP_BUNDLE" "\${RESOLVED_PATHS[@]}" --args "\${EXTRA_ARGS[@]}"
else
  exec /usr/bin/open -a "\$APP_BUNDLE" "\${RESOLVED_PATHS[@]}"
fi
EOF
  then
    rm -f "$tmp_path"
    return 1
  fi

  if ! chmod 755 "$tmp_path" || ! /bin/bash -n "$tmp_path"; then
    rm -f "$tmp_path"
    echo "    Error: Failed to verify generated CLI launcher at ${tmp_path}" >&2
    return 1
  fi

  if [[ "$existed_managed" -eq 1 ]]; then
    if ! mv -f "$tmp_path" "$dest_path"; then
      rm -f "$tmp_path"
      return 1
    fi
  else
    # Publish exclusively via RENAME_EXCL so a third-party binary racing into place is never overwritten.
    if ! /usr/bin/python3 - "$tmp_path" "$dest_path" <<'PY'
import ctypes
import errno
import os
import sys

src_path = os.fsencode(sys.argv[1])
dst_path = os.fsencode(sys.argv[2])

libc = ctypes.CDLL("libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int

AT_FDCWD = -2
RENAME_EXCL = 0x00000004

rc = libc.renameatx_np(AT_FDCWD, src_path, AT_FDCWD, dst_path, RENAME_EXCL)
if rc != 0:
    err = ctypes.get_errno()
    if err == errno.ENOTSUP:
        try:
            os.link(src_path, dst_path)
            os.unlink(src_path)
        except OSError as exc:
            sys.exit(exc.errno or 1)
    else:
        sys.exit(err or 1)
PY
    then
      # Re-check whether a managed launcher appeared concurrently; otherwise protect foreign binary!
      if is_managed_fp_launcher "$dest_path"; then
        mv -f "$tmp_path" "$dest_path"
      else
        rm -f "$tmp_path"
        echo "    Warning: Skipping ${dest_path} (concurrent third-party binary detected)" >&2
        return 0
      fi
    fi
  fi

  echo "    Installed CLI launcher: ${dest_path} -> $(dirname "$(dirname "$(dirname "$installed_bin")")")"
}

verify_app_bundle() {
  local bundle_path="$1"
  local expected_bundle_id="$2"
  local expected_exec_name="$3"

  if [[ ! -d "$bundle_path" ]]; then
    echo "Error: Bundle directory missing at ${bundle_path}" >&2
    return 1
  fi
  if [[ ! -x "${bundle_path}/Contents/MacOS/${expected_exec_name}" ]]; then
    echo "Error: Bundle executable missing or not executable at ${bundle_path}/Contents/MacOS/${expected_exec_name}" >&2
    return 1
  fi
  if [[ ! -f "${bundle_path}/Contents/Info.plist" ]]; then
    echo "Error: Info.plist missing in ${bundle_path}" >&2
    return 1
  fi

  /usr/bin/python3 - "${bundle_path}/Contents/Info.plist" "$expected_bundle_id" "$expected_exec_name" <<'PY'
import plistlib
import sys

plist_path, expected_id, expected_exec = sys.argv[1], sys.argv[2], sys.argv[3]
with open(plist_path, "rb") as f:
    data = plistlib.load(f)
if not isinstance(data, dict):
    raise SystemExit("Info.plist root is not a dictionary")
actual_id = data.get("CFBundleIdentifier")
actual_exec = data.get("CFBundleExecutable")
if actual_id != expected_id:
    raise SystemExit(f"CFBundleIdentifier mismatch: expected {expected_id!r}, got {actual_id!r}")
if actual_exec != expected_exec:
    raise SystemExit(f"CFBundleExecutable mismatch: expected {expected_exec!r}, got {actual_exec!r}")
PY

  /usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle_path"
}

install_app_bundle_atomically() {
  local src_bundle="$1"
  local dest_app="$2"
  local expected_bundle_id="$3"
  local expected_exec_name="$4"

  local dest_dir
  dest_dir="$(dirname "$dest_app")"
  mkdir -p "$dest_dir"

  # 1. Stage into an exclusive temp directory inside the target directory BEFORE touching $dest_app.
  local stage_dir
  stage_dir="$(/usr/bin/mktemp -d "${dest_dir}/.${expected_exec_name}.stage.XXXXXX")"
  local stage_app="${stage_dir}/${expected_exec_name}.app"

  cleanup_stage() {
    if [[ -n "${stage_dir:-}" && -d "$stage_dir" ]]; then
      rm -rf "$stage_dir" || true
    fi
  }

  # 2. Copy new bundle into exclusive staging path and verify bundle ID, executable, and codesign.
  if ! /usr/bin/ditto "$src_bundle" "$stage_app"; then
    cleanup_stage
    echo "Error: Failed to copy bundle into staging directory ${stage_app}" >&2
    return 1
  fi

  if ! verify_app_bundle "$stage_app" "$expected_bundle_id" "$expected_exec_name"; then
    cleanup_stage
    echo "Error: Staged bundle verification failed; existing ${dest_app} left untouched." >&2
    return 1
  fi

  # 3. Atomically publish/swap $stage_app <-> $dest_app, preserving previous version for rollback on failure.
  local lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  if [[ "${FP_SKIP_LSREGISTER:-0}" == "1" ]]; then
    lsregister=""
  fi

  if ! /usr/bin/python3 - "$stage_app" "$dest_app" "$dest_dir" "$expected_exec_name" "$lsregister" <<'PY'
import ctypes
import errno
import os
import shutil
import subprocess
import sys
import tempfile

stage_app, dest_app, dest_dir, app_name, lsregister = sys.argv[1:6]
stage_app_b = os.fsencode(stage_app)
dest_app_b = os.fsencode(dest_app)

libc = ctypes.CDLL("libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int

AT_FDCWD = -2
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004

def post_swap_check():
    if not os.path.isdir(dest_app):
        raise RuntimeError(f"Installed app missing at {dest_app} after swap")
    if os.environ.get("FP_TEST_FAIL_POST_SWAP") == "1":
        raise RuntimeError("Injected post-swap failure for rollback verification")
    if lsregister and os.access(lsregister, os.X_OK):
        res = subprocess.run([lsregister, "-f", dest_app], capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"lsregister failed (exit {res.returncode}): {res.stderr.strip()}")

if os.path.lexists(dest_app):
    # Preferred path on APFS/HFS+: single kernel-atomic RENAME_SWAP (zero window where dest_app is absent!).
    rc = libc.renameatx_np(AT_FDCWD, stage_app_b, AT_FDCWD, dest_app_b, RENAME_SWAP)
    if rc == 0:
        # After swap: dest_app = NEW verified bundle, stage_app = OLD working bundle backup.
        try:
            post_swap_check()
        except Exception as exc:
            # Atomic rollback: swap OLD bundle back into dest_app!
            rb_rc = libc.renameatx_np(AT_FDCWD, stage_app_b, AT_FDCWD, dest_app_b, RENAME_SWAP)
            if rb_rc != 0:
                rb_err = ctypes.get_errno()
                raise RuntimeError(f"Post-swap failed ({exc}) AND rollback swap failed: {os.strerror(rb_err)}")
            raise
    else:
        err = ctypes.get_errno()
        if err != errno.ENOTSUP and err != errno.EINVAL:
            raise OSError(err, os.strerror(err), dest_app)

        # Filesystem fallback without RENAME_SWAP: move old app to exclusive backup dir, move new in, rollback on error.
        backup_dir = tempfile.mkdtemp(prefix=f".{app_name}.backup.", dir=dest_dir)
        backup_app = os.path.join(backup_dir, f"{app_name}.app")
        try:
            os.rename(dest_app, backup_app)
            try:
                os.rename(stage_app, dest_app)
                post_swap_check()
            except Exception:
                if os.path.lexists(dest_app):
                    try:
                        os.rename(dest_app, stage_app)
                    except OSError:
                        shutil.rmtree(dest_app, ignore_errors=True)
                os.rename(backup_app, dest_app)
                raise
        finally:
            shutil.rmtree(backup_dir, ignore_errors=True)
else:
    # Fresh install: publish exclusively via RENAME_EXCL so we never overwrite an unexpected target.
    rc = libc.renameatx_np(AT_FDCWD, stage_app_b, AT_FDCWD, dest_app_b, RENAME_EXCL)
    if rc != 0:
        err = ctypes.get_errno()
        if err == errno.ENOTSUP:
            if os.path.lexists(dest_app):
                raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), dest_app)
            os.rename(stage_app, dest_app)
        else:
            raise OSError(err, os.strerror(err), dest_app)
    try:
        post_swap_check()
    except Exception:
        shutil.rmtree(dest_app, ignore_errors=True)
        raise
PY
  then
    cleanup_stage
    return 1
  fi

  # 4. Clean up staging directory (including swapped-out old bundle backup) ONLY after swap & verification succeeded.
  cleanup_stage
}

if [[ "$INSTALL_BUNDLE_ONLY" -eq 1 ]]; then
  install_app_bundle_atomically "$CUSTOM_SRC_BUNDLE" "$CUSTOM_DEST_APP" "$BUNDLE_ID" "$APP_NAME"
  if [[ -n "$CUSTOM_CLI_DIR" ]]; then
    write_fp_launcher "${CUSTOM_CLI_DIR}/fp" "${CUSTOM_DEST_APP}/Contents/MacOS/${APP_NAME}"
  fi
  exit 0
fi

cd "$REPO_ROOT"

BUILD_ROOT="${REPO_ROOT}/build"
APP_BUNDLE="${BUILD_ROOT}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICONSET_DIR="${BUILD_ROOT}/AppIcon.iconset"
ICNS_PATH="${RESOURCES_DIR}/AppIcon.icns"

echo "==> [1/5] Building ${APP_NAME} in release configuration..."
SWIFT_BUILD_ARGS=(-c release)
if [[ -n "${FP_SCRATCH_PATH:-}" ]]; then
  SWIFT_BUILD_ARGS+=(--scratch-path "$FP_SCRATCH_PATH")
fi

swift build "${SWIFT_BUILD_ARGS[@]}" --product "${APP_NAME}"
BIN_DIR="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
RELEASE_BIN="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "$RELEASE_BIN" ]]; then
  echo "Error: Release executable not found at ${RELEASE_BIN}" >&2
  exit 1
fi

echo "==> [2/5] Rendering high-craft macOS AppIcon.icns via CoreGraphics..."
rm -rf "$ICONSET_DIR" "$APP_BUNDLE"
mkdir -p "$ICONSET_DIR" "$MACOS_DIR" "$RESOURCES_DIR"

/usr/bin/swift - "$ICONSET_DIR" <<'SWIFT'
import Foundation
import AppKit
import CoreGraphics

let iconsetPath = CommandLine.arguments[1]
let iconsetURL = URL(fileURLWithPath: iconsetPath, isDirectory: true)

func renderIcon(pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil,
              width: pixelSize,
              height: pixelSize,
              bitsPerComponent: 8,
              bytesPerRow: 0,
              space: colorSpace,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        return nil
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let pad = size * 0.092
    let cardRect = CGRect(x: pad, y: pad, width: size - pad * 2.0, height: size - pad * 2.0)
    let cornerRadius = cardRect.width * 0.225
    let squircle = CGPath(
        roundedRect: cardRect,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    )

    // 1. Obsidian Blue-Cool Deep Base Gradient (#171A22 -> #0B0C0E)
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let bgColors = [
        CGColor(srgbRed: 0.11, green: 0.125, blue: 0.165, alpha: 1.0),
        CGColor(srgbRed: 0.043, green: 0.047, blue: 0.058, alpha: 1.0)
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.midX, y: cardRect.minY),
            options: []
        )
    }

    let glowColors = [
        CGColor(srgbRed: 0.431, green: 0.471, blue: 1.0, alpha: 0.30),
        CGColor(srgbRed: 0.431, green: 0.471, blue: 1.0, alpha: 0.0)
    ] as CFArray
    if let glowGrad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glowGrad,
            startCenter: CGPoint(x: cardRect.minX + cardRect.width * 0.34, y: cardRect.maxY - cardRect.height * 0.22),
            startRadius: 0,
            endCenter: CGPoint(x: cardRect.minX + cardRect.width * 0.34, y: cardRect.maxY - cardRect.height * 0.22),
            endRadius: cardRect.width * 0.72,
            options: []
        )
    }

    // 2. Folder Back Tab Silhouette
    let folderInsetX = cardRect.width * 0.155
    let folderBottom = cardRect.minY + cardRect.height * 0.19
    let folderWidth = cardRect.width - folderInsetX * 2.0
    let folderBodyHeight = cardRect.height * 0.54
    let tabHeight = cardRect.height * 0.075
    let tabWidth = folderWidth * 0.38

    let tabRect = CGRect(
        x: cardRect.minX + folderInsetX,
        y: folderBottom + folderBodyHeight - tabHeight * 0.45,
        width: tabWidth,
        height: tabHeight * 1.45
    )
    let tabPath = CGPath(
        roundedRect: tabRect,
        cornerWidth: size * 0.032,
        cornerHeight: size * 0.032,
        transform: nil
    )
    ctx.addPath(tabPath)
    ctx.setFillColor(CGColor(srgbRed: 0.35, green: 0.39, blue: 0.88, alpha: 0.85))
    ctx.fillPath()

    // 3. Dual-Pane Precision Split Workspace Body inside Folder
    let bodyRect = CGRect(
        x: cardRect.minX + folderInsetX,
        y: folderBottom,
        width: folderWidth,
        height: folderBodyHeight
    )
    let bodyRadius = size * 0.048
    let bodyPath = CGPath(
        roundedRect: bodyRect,
        cornerWidth: bodyRadius,
        cornerHeight: bodyRadius,
        transform: nil
    )

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    let panelColors = [
        CGColor(srgbRed: 0.125, green: 0.141, blue: 0.188, alpha: 0.98),
        CGColor(srgbRed: 0.075, green: 0.084, blue: 0.112, alpha: 0.98)
    ] as CFArray
    if let panelGrad = CGGradient(colorsSpace: colorSpace, colors: panelColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            panelGrad,
            start: CGPoint(x: bodyRect.midX, y: bodyRect.maxY),
            end: CGPoint(x: bodyRect.midX, y: bodyRect.minY),
            options: []
        )
    }

    let splitGap = max(1.0, size * 0.012)
    let panePad = size * 0.028
    let leftPaneWidth = (bodyRect.width - panePad * 2.0 - splitGap) * 0.54
    let rightPaneWidth = bodyRect.width - panePad * 2.0 - splitGap - leftPaneWidth

    let leftPaneRect = CGRect(
        x: bodyRect.minX + panePad,
        y: bodyRect.minY + panePad,
        width: leftPaneWidth,
        height: bodyRect.height - panePad * 2.0
    )
    let rightPaneRect = CGRect(
        x: leftPaneRect.maxX + splitGap,
        y: bodyRect.minY + panePad,
        width: rightPaneWidth,
        height: bodyRect.height - panePad * 2.0
    )

    let innerRadius = size * 0.026
    let leftPath = CGPath(roundedRect: leftPaneRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
    ctx.addPath(leftPath)
    ctx.setFillColor(CGColor(srgbRed: 0.431, green: 0.471, blue: 1.0, alpha: 0.18))
    ctx.fillPath()

    ctx.addPath(leftPath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.48, green: 0.52, blue: 1.0, alpha: 0.78))
    ctx.setLineWidth(max(1.0, size * 0.011))
    ctx.strokePath()

    let rightPath = CGPath(roundedRect: rightPaneRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
    ctx.addPath(rightPath)
    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.045))
    ctx.fillPath()

    let barFactorsLeft: [CGFloat] = [0.76, 0.54, 0.86]
    let rowHeight = max(1.5, leftPaneRect.height * 0.115)
    for (idx, factor) in barFactorsLeft.enumerated() {
        let y = leftPaneRect.maxY - leftPaneRect.height * (0.24 + CGFloat(idx) * 0.24)
        let barRect = CGRect(
            x: leftPaneRect.minX + leftPaneRect.width * 0.12,
            y: y,
            width: leftPaneRect.width * factor * 0.76,
            height: rowHeight
        )
        let barPath = CGPath(roundedRect: barRect, cornerWidth: rowHeight * 0.5, cornerHeight: rowHeight * 0.5, transform: nil)
        ctx.addPath(barPath)
        ctx.setFillColor(idx == 0
            ? CGColor(srgbRed: 0.58, green: 0.62, blue: 1.0, alpha: 0.95)
            : CGColor(srgbRed: 0.89, green: 0.91, blue: 0.95, alpha: 0.52))
        ctx.fillPath()
    }

    let plusCenter = CGPoint(x: rightPaneRect.midX, y: rightPaneRect.midY)
    let armLength = rightPaneRect.width * 0.42
    let armThickness = max(1.5, size * 0.026)
    let hBar = CGRect(x: plusCenter.x - armLength * 0.5, y: plusCenter.y - armThickness * 0.5, width: armLength, height: armThickness)
    let vBar = CGRect(x: plusCenter.x - armThickness * 0.5, y: plusCenter.y - armLength * 0.5, width: armThickness, height: armLength)
    ctx.addPath(CGPath(roundedRect: hBar, cornerWidth: armThickness * 0.5, cornerHeight: armThickness * 0.5, transform: nil))
    ctx.addPath(CGPath(roundedRect: vBar, cornerWidth: armThickness * 0.5, cornerHeight: armThickness * 0.5, transform: nil))
    ctx.setFillColor(CGColor(srgbRed: 0.45, green: 0.50, blue: 1.0, alpha: 0.92))
    ctx.fillPath()

    ctx.restoreGState()

    ctx.addPath(bodyPath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.56, green: 0.60, blue: 1.0, alpha: 0.42))
    ctx.setLineWidth(max(1.0, size * 0.011))
    ctx.strokePath()

    ctx.restoreGState()

    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(max(1.0, size * 0.010))
    ctx.strokePath()

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    guard let png = renderIcon(pixelSize: px) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetURL.appendingPathComponent(filename))
}
SWIFT

/usr/bin/iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"
rm -rf "$ICONSET_DIR"

echo "==> [3/5] Packaging ${APP_BUNDLE}..."
cp "$RELEASE_BIN" "${MACOS_DIR}/${APP_NAME}"
chmod 755 "${MACOS_DIR}/${APP_NAME}"
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

cat > "${CONTENTS_DIR}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>FinderPlus</string>
    <key>CFBundleExecutable</key>
    <string>FinderPlus</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>FinderPlus</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>FinderPlus uses AppleEvents to reveal files in Apple Finder and open terminal sessions.</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
                <string>public.directory</string>
                <string>public.volume</string>
            </array>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>com.finderplus.app.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>finderplus</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> [4/5] Signing ${APP_BUNDLE} with ad-hoc codesign..."
/usr/bin/codesign --force --deep --sign - "$APP_BUNDLE"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

if [[ "$INSTALL_APP" -eq 1 ]]; then
  echo "==> [5/5] Installing to /Applications/FinderPlus.app & installing 'fp' CLI launcher..."
  DEST_APP="/Applications/${APP_NAME}.app"
  if [[ ! -w "/Applications" ]]; then
    DEST_APP="${HOME}/Applications/${APP_NAME}.app"
    mkdir -p "${HOME}/Applications"
  fi

  install_app_bundle_atomically "$APP_BUNDLE" "$DEST_APP" "$BUNDLE_ID" "$APP_NAME"

  INSTALLED_BIN="${DEST_APP}/Contents/MacOS/${APP_NAME}"
  mkdir -p "${HOME}/.local/bin"
  write_fp_launcher "${HOME}/.local/bin/fp" "$INSTALLED_BIN"

  if [[ -d "/opt/homebrew/bin" && -w "/opt/homebrew/bin" ]]; then
    write_fp_launcher "/opt/homebrew/bin/fp" "$INSTALLED_BIN"
  fi

  echo "==> Installed successfully at ${DEST_APP}"
else
  echo "==> [5/5] Bundle ready at ${APP_BUNDLE} (pass --install to install into /Applications & install 'fp')."
fi
