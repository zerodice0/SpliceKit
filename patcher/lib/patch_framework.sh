# Builds and installs the framework and injects its load command.

# ============================================================
# Step 2: Build SpliceKit dylib
# ============================================================
step "Step 2: Building SpliceKit dylib"

BUILD_DIR="$REPO_DIR/build"
mkdir -p "$BUILD_DIR"

# Read canonical source list from Sources/SOURCES.txt
SOURCES=()
while IFS= read -r line; do
    [[ "$line" =~ ^#.*$ || -z "$line" ]] && continue
    SOURCES+=("$REPO_DIR/Sources/$line")
done < "$REPO_DIR/Sources/SOURCES.txt"

# Build Lua 5.4.7 static library if vendored sources exist
LUA_DIR="$REPO_DIR/vendor/lua-5.4.7/src"
LUA_LIB="$BUILD_DIR/liblua.a"
LUA_FLAGS=""
if [ -d "$LUA_DIR" ]; then
    info "Building Lua 5.4.7 static library..."
    mkdir -p "$BUILD_DIR/lua_obj"
    for src in "$LUA_DIR"/*.c; do
        base="$(basename "$src" .c)"
        [ "$base" = "lua" ] && continue
        [ "$base" = "luac" ] && continue
        clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
            -DLUA_USE_MACOSX -O2 -Wall -c "$src" -o "$BUILD_DIR/lua_obj/$base.o"
    done
    libtool -static -o "$LUA_LIB" "$BUILD_DIR"/lua_obj/*.o
    LUA_FLAGS="-I $LUA_DIR $LUA_LIB"
    log "Built: $LUA_LIB"
fi

info "Compiling ${#SOURCES[@]} source files..."
clang -arch arm64 -arch x86_64 \
    -mmacosx-version-min=14.0 \
    -framework Foundation -framework AppKit -framework AVFoundation -framework Speech -framework CoreServices \
    -O2 -fobjc-arc -fmodules -Wno-deprecated-declarations \
    -undefined dynamic_lookup -dynamiclib \
    -install_name @rpath/SpliceKit.framework/Versions/A/SpliceKit \
    -I "$REPO_DIR/Sources" \
    "${SOURCES[@]}" $LUA_FLAGS \
    -o "$BUILD_DIR/SpliceKit" 2>&1

log "Built: $(file "$BUILD_DIR/SpliceKit" | grep -o 'universal.*')"

# ============================================================
# Step 3: Create framework bundle
# ============================================================
step "Step 3: Installing SpliceKit framework"

FW_DIR="$MODDED_APP/Contents/Frameworks/SpliceKit.framework"
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR/Versions/A/Resources"

# Copy dylib
cp "$BUILD_DIR/SpliceKit" "$FW_DIR/Versions/A/SpliceKit"

# Create symlinks. Use -n so repeated patch runs replace the symlink itself
# instead of following it into Versions/A and creating recursive loops.
cd "$FW_DIR/Versions" && ln -sfn A Current
cd "$FW_DIR" && ln -sfn Versions/Current/SpliceKit SpliceKit
cd "$FW_DIR" && ln -sfn Versions/Current/Resources Resources

# Create Info.plist
cat > "$FW_DIR/Versions/A/Resources/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
    <key>CFBundleName</key><string>SpliceKit</string>
    <key>CFBundleVersion</key><string>2.0.0</string>
    <key>CFBundleShortVersionString</key><string>2.0.0</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleExecutable</key><string>SpliceKit</string>
</dict>
</plist>
PLIST

log "Framework installed"

# ============================================================
# Step 4: Inject LC_LOAD_DYLIB
# ============================================================
step "Step 4: Injecting dylib into FCP binary"

BINARY="$MODDED_APP/Contents/MacOS/Final Cut Pro"

# Check if already injected
if otool -L "$BINARY" 2>/dev/null | grep -q SpliceKit; then
    log "Already injected (skipping)"
else
    # Build insert_dylib if needed
    INSERT_DYLIB="/tmp/splicekit_insert_dylib"
    if [[ ! -x "$INSERT_DYLIB" ]]; then
        info "Building insert_dylib tool..."
        TMPDIR_ID=$(mktemp -d)
        if ! git clone --quiet https://github.com/tyilo/insert_dylib.git "$TMPDIR_ID/insert_dylib" 2>&1; then
            rm -rf "$TMPDIR_ID"
            err "Failed to download insert_dylib"
            exit 1
        fi
        if ! clang -o "$INSERT_DYLIB" "$TMPDIR_ID/insert_dylib/insert_dylib/main.c" -framework Foundation 2>&1; then
            rm -rf "$TMPDIR_ID"
            err "Failed to build insert_dylib"
            exit 1
        fi
        rm -rf "$TMPDIR_ID"
        log "insert_dylib built"
    fi

    if ! "$INSERT_DYLIB" --inplace --all-yes \
        "@rpath/SpliceKit.framework/Versions/A/SpliceKit" \
        "$BINARY" 2>&1; then
        err "insert_dylib failed"
        exit 1
    fi

    if ! otool -L "$BINARY" 2>/dev/null | grep -q "@rpath/SpliceKit.framework/Versions/A/SpliceKit"; then
        err "insert_dylib completed but the SpliceKit load command is still missing"
        exit 1
    fi

    log "LC_LOAD_DYLIB injected"
fi
