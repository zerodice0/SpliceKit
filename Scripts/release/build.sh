# Builds the release app and tools, stages resources, and uploads symbols.

resolve_built_app() {
    local products_dir="${BUILD_DIR}/Build/Products/Release"
    local candidate=""

    while IFS= read -r app; do
        if [ -f "${app}/Contents/Info.plist" ] && [ -d "${app}/Contents/Frameworks/Sparkle.framework" ]; then
            candidate="${app}"
            break
        fi
    done < <(find "${products_dir}" -maxdepth 1 -type d -name "*.app" | sort)

    if [ -z "${candidate}" ]; then
        while IFS= read -r app; do
            if [ -f "${app}/Contents/Info.plist" ]; then
                candidate="${app}"
                break
            fi
        done < <(find "${products_dir}" -maxdepth 1 -type d -name "*.app" | sort)
    fi

    if [ -z "${candidate}" ]; then
        echo "ERROR: Could not locate built app bundle in ${products_dir}" >&2
        exit 1
    fi

    BUILT_APP="${candidate}"
}

update_version_file() {
    python3 - "$VERSION_FILE" "$VERSION" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
version = sys.argv[2]
text = path.read_text()
updated, count = re.subn(r"^SPLICEKIT_VERSION\s*=\s*.*$", f"SPLICEKIT_VERSION = {version}", text, flags=re.M)
if count != 1:
    raise SystemExit(f"ERROR: failed to update SPLICEKIT_VERSION in {path}")
path.write_text(updated)
PY
}

maybe_upload_sentry_symbols() {
    if [ -z "${SENTRY_AUTH_TOKEN:-}" ] || [ -z "${SENTRY_ORG:-}" ]; then
        echo "  Skipping Sentry symbol upload (set SENTRY_AUTH_TOKEN and SENTRY_ORG to enable)"
        return
    fi

    local sentry_cli
    sentry_cli="$(command -v sentry-cli || true)"
    if [ -z "${sentry_cli}" ]; then
        echo "ERROR: sentry-cli not found in PATH" >&2
        exit 1
    fi

    if [ -d "${RUNTIME_DSYM}" ]; then
        echo "  Uploading runtime dSYM to ${SENTRY_RUNTIME_PROJECT}..."
        "${sentry_cli}" debug-files upload \
            --org "${SENTRY_ORG}" \
            --project "${SENTRY_RUNTIME_PROJECT}" \
            "${RUNTIME_DSYM}"
    else
        echo "  WARNING: runtime dSYM missing at ${RUNTIME_DSYM}"
    fi

    if [ -d "${PATCHER_DSYM}" ]; then
        echo "  Uploading patcher dSYM to ${SENTRY_PATCHER_PROJECT}..."
        "${sentry_cli}" debug-files upload \
            --org "${SENTRY_ORG}" \
            --project "${SENTRY_PATCHER_PROJECT}" \
            "${PATCHER_DSYM}"
    else
        echo "  WARNING: patcher dSYM missing at ${PATCHER_DSYM}"
    fi
}

# ──────────────────────────────────────────────
# BUILD
# ──────────────────────────────────────────────

echo "[1/15] Bumping version to ${VERSION}..."
update_version_file

echo "[2/15] Building SpliceKit dylib + tools..."
make clean
make
make tools
make symbols

echo "[3/15] Building parakeet-transcriber..."
PARAKEET_PKG_DIR="patcher/SpliceKitPatcher.app/Contents/Resources/tools/parakeet-transcriber"
PARAKEET_BIN="${PARAKEET_PKG_DIR}/.build/release/parakeet-transcriber"
if [ -d "${PARAKEET_PKG_DIR}" ]; then
    cd "${PARAKEET_PKG_DIR}" && swift build -c release 2>&1 | tail -3 && cd "${REPO_ROOT}"
    if [ -f "$PARAKEET_BIN" ]; then
        echo "  Built: $(du -h "$PARAKEET_BIN" | cut -f1)"
    else
        echo "  WARNING: parakeet-transcriber build failed — release will not include it"
    fi
else
    echo "  Skipped: parakeet-transcriber package not found (pre-built binary will be used if available)"
fi

echo "[3b/15] Building whisper-transcriber..."
WHISPER_PKG_DIR="patcher/SpliceKitPatcher.app/Contents/Resources/tools/whisper-transcriber"
WHISPER_BIN="${WHISPER_PKG_DIR}/.build/release/whisper-transcriber"
if [ -d "${WHISPER_PKG_DIR}" ]; then
    cd "${WHISPER_PKG_DIR}" && swift build -c release 2>&1 | tail -3 && cd "${REPO_ROOT}"
    if [ -f "$WHISPER_BIN" ]; then
        echo "  Built: $(du -h "$WHISPER_BIN" | cut -f1)"
    else
        echo "  WARNING: whisper-transcriber build failed — release will not include it"
    fi
else
    echo "  Skipped: whisper-transcriber package not found (pre-built binary will be used if available)"
fi

echo "[4/15] Building SpliceKit app via Xcode..."
xcodebuild -project "${XCODE_PROJECT}" \
    -scheme SpliceKit \
    -configuration Release \
    -derivedDataPath "${BUILD_DIR}" \
    ONLY_ACTIVE_ARCH=NO \
    clean build

resolve_built_app
PATCHER_DSYM="$(find "${BUILD_DIR}/Build/Products/Release" -maxdepth 1 -name "*.app.dSYM" | head -n 1)"
echo "  Using app bundle: ${BUILT_APP}"

echo "[4b/15] Building insert_dylib helper..."
INSERT_DYLIB_BUILD_DIR="${BUILD_DIR}/insert_dylib-src"
INSERT_DYLIB_BIN="${BUILD_DIR}/insert_dylib"
rm -rf "${INSERT_DYLIB_BUILD_DIR}"
mkdir -p "${INSERT_DYLIB_BUILD_DIR}"
curl -fLsS https://github.com/tyilo/insert_dylib/archive/refs/heads/master.zip \
    -o "${INSERT_DYLIB_BUILD_DIR}/insert_dylib.zip"
unzip -qo "${INSERT_DYLIB_BUILD_DIR}/insert_dylib.zip" -d "${INSERT_DYLIB_BUILD_DIR}"
clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -o "${INSERT_DYLIB_BIN}" \
    "${INSERT_DYLIB_BUILD_DIR}/insert_dylib-master/insert_dylib/main.c" \
    -framework Foundation
rm -rf "${INSERT_DYLIB_BUILD_DIR}"
if [ ! -x "${INSERT_DYLIB_BIN}" ]; then
    echo "ERROR: insert_dylib helper was not built at ${INSERT_DYLIB_BIN}" >&2
    exit 1
fi
echo "  Built: $(lipo -info "${INSERT_DYLIB_BIN}")"

echo "[5/15] Syncing bundled resources into app..."
APP_RES="${BUILT_APP}/Contents/Resources"
mkdir -p "${APP_RES}/mcp"
mkdir -p "${APP_RES}/tools"
cp build/SpliceKit "${APP_RES}/SpliceKit"
cp build/silence-detector "${APP_RES}/tools/silence-detector"
cp mcp/server.py "${APP_RES}/mcp/server.py"
rsync -a --delete --delete-excluded --exclude='__pycache__/' \
    mcp/splicekit_mcp/ "${APP_RES}/mcp/splicekit_mcp/"
# Bundle Lua scripts
if [ -d "Scripts/lua" ]; then
    mkdir -p "${APP_RES}/Scripts/lua"
    rsync -a --delete Scripts/lua/ "${APP_RES}/Scripts/lua/"
    echo "  Bundled Scripts/lua/"
fi
# Bundle pre-built parakeet binary (no source build needed on user's machine)
if [ -f "$PARAKEET_BIN" ]; then
    cp "$PARAKEET_BIN" "${APP_RES}/tools/parakeet-transcriber"
    echo "  Bundled parakeet-transcriber binary"
fi
# Bundle pre-built whisper binary (no source build needed on user's machine)
if [ -f "$WHISPER_BIN" ]; then
    cp "$WHISPER_BIN" "${APP_RES}/tools/whisper-transcriber"
    echo "  Bundled whisper-transcriber binary"
fi
cp "${INSERT_DYLIB_BIN}" "${APP_RES}/tools/insert_dylib"
chmod +x "${APP_RES}/tools/insert_dylib"
echo "  Bundled insert_dylib helper"

echo "[6/15] Uploading Sentry symbols..."
maybe_upload_sentry_symbols
