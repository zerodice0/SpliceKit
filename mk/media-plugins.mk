# Final Cut Pro media plug-ins: BRAW import and decoder bundles, BRAW RAW processor
# extension, BRAW command line decoder, VP9 decoder and MKV/WebM format reader.

BRAW_SOURCE_DIR = Plugins/BRAW/Sources
BRAW_PRIVATE_DIR = $(BRAW_SOURCE_DIR)/Private
BRAW_BUILD_DIR = $(BUILD_DIR)/braw-prototype
BRAW_SDK_FRAMEWORK_DIR = /Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries
BRAW_SDK_FRAMEWORK = $(BRAW_SDK_FRAMEWORK_DIR)/BlackmagicRawAPI.framework
BRAW_IMPORT_BUNDLE = $(BRAW_BUILD_DIR)/FormatReaders/SpliceKitBRAWImport.bundle
BRAW_IMPORT_EXEC = $(BRAW_IMPORT_BUNDLE)/Contents/MacOS/SpliceKitBRAWImport
BRAW_IMPORT_INFO = Plugins/BRAW/FormatReaders/SpliceKitBRAWImport.bundle/Contents/Info.plist
BRAW_DECODER_BUNDLE = $(BRAW_BUILD_DIR)/Codecs/SpliceKitBRAWDecoder.bundle
BRAW_DECODER_EXEC = $(BRAW_DECODER_BUNDLE)/Contents/MacOS/SpliceKitBRAWDecoder
BRAW_DECODER_INFO = Plugins/BRAW/Codecs/SpliceKitBRAWDecoder.bundle/Contents/Info.plist
BRAW_COMMON_SOURCES = $(BRAW_SOURCE_DIR)/BRAWCommon.mm
BRAW_IMPORT_SOURCES = $(BRAW_COMMON_SOURCES) $(wildcard $(BRAW_SOURCE_DIR)/BRAWFormatReader*.mm)
BRAW_DECODER_SOURCES = $(BRAW_COMMON_SOURCES) $(wildcard $(BRAW_SOURCE_DIR)/BRAWVideoDecoder*.mm)
BRAW_FRAMEWORKS = -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework MediaToolbox -framework Accelerate
BRAW_CFLAGS = $(ARCHS) $(MIN_VERSION) $(OBJCXX_FLAGS) $(DEBUG_FLAGS) -fvisibility=hidden -I $(BRAW_SOURCE_DIR) -I $(BRAW_PRIVATE_DIR)
BRAW_LDFLAGS = -bundle $(CPP_LIBS)
BRAW_RAWPROC_DIR = MediaExtensions/BRAWRAWProcessor
BRAW_RAWPROC_BUNDLE = $(BRAW_BUILD_DIR)/Extensions/SpliceKitBRAWRAWProcessor.appex
BRAW_RAWPROC_EXEC = $(BRAW_RAWPROC_BUNDLE)/Contents/MacOS/SpliceKitBRAWRAWProcessor
BRAW_RAWPROC_INFO = $(BRAW_RAWPROC_DIR)/Info.plist
BRAW_RAWPROC_ENTITLEMENTS = $(BRAW_RAWPROC_DIR)/BRAWRAWProcessor.entitlements
BRAW_RAWPROC_PROFILE = $(BRAW_RAWPROC_DIR)/embedded.provisionprofile
BRAW_RAWPROC_SOURCES = $(BRAW_COMMON_SOURCES) $(wildcard $(BRAW_RAWPROC_DIR)/Sources/*.mm)
BRAW_RAWPROC_FRAMEWORK_DEST = $(BRAW_RAWPROC_BUNDLE)/Contents/Frameworks/BlackmagicRawAPI.framework
BRAW_RAWPROC_SIGN_ID = $(shell security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application:/ { print $$2; exit }')
BRAW_RAWPROC_FRAMEWORKS = -F "$(BRAW_SDK_FRAMEWORK_DIR)" -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework MediaExtension -framework MediaToolbox -framework VideoToolbox -framework BlackmagicRawAPI
BRAW_RAWPROC_MIN_VERSION = -mmacosx-version-min=15.0
BRAW_RAWPROC_CFLAGS = $(ARCHS) $(BRAW_RAWPROC_MIN_VERSION) $(OBJCXX_FLAGS) $(DEBUG_FLAGS) -fvisibility=hidden -fapplication-extension -I $(BRAW_SOURCE_DIR) -I $(BRAW_PRIVATE_DIR)
BRAW_RAWPROC_LDFLAGS = $(CPP_LIBS) -Wl,-rpath,@executable_path/../Frameworks

# --- VP9 codec bundle (Plugins/VP9 → FCP.app/Contents/PlugIns/Codecs) --------
VP9_SOURCE_DIR = Plugins/VP9/Sources
VP9_PRIVATE_DIR = $(VP9_SOURCE_DIR)/Private
VP9_BUILD_DIR = $(BUILD_DIR)/vp9
VP9_DECODER_BUNDLE = $(VP9_BUILD_DIR)/Codecs/SpliceKitVP9Decoder.bundle
VP9_DECODER_EXEC = $(VP9_DECODER_BUNDLE)/Contents/MacOS/SpliceKitVP9Decoder
VP9_DECODER_INFO = Plugins/VP9/Codecs/SpliceKitVP9Decoder.bundle/Contents/Info.plist
VP9_DECODER_SOURCES = $(VP9_SOURCE_DIR)/VP9VideoDecoder.mm
VP9_FRAMEWORKS = -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox
VP9_CFLAGS = $(ARCHS) $(MIN_VERSION) $(OBJCXX_FLAGS) $(DEBUG_FLAGS) -fvisibility=hidden -I $(VP9_SOURCE_DIR) -I $(VP9_PRIVATE_DIR)
VP9_LDFLAGS = -bundle $(CPP_LIBS)

# --- MKV/WebM format reader (Plugins/MKV → FCP.app/Contents/PlugIns/FormatReaders) ---
MKV_SOURCE_DIR = Plugins/MKV/Sources
MKV_PRIVATE_DIR = $(MKV_SOURCE_DIR)/Private
MKV_LIBWEBM_DIR = $(MKV_SOURCE_DIR)/libwebm
MKV_BUILD_DIR = $(BUILD_DIR)/mkv
MKV_IMPORT_BUNDLE = $(MKV_BUILD_DIR)/FormatReaders/SpliceKitMKVImport.bundle
MKV_IMPORT_EXEC = $(MKV_IMPORT_BUNDLE)/Contents/MacOS/SpliceKitMKVImport
MKV_IMPORT_INFO = Plugins/MKV/FormatReaders/SpliceKitMKVImport.bundle/Contents/Info.plist
MKV_IMPORT_SOURCES = $(MKV_SOURCE_DIR)/MKVCommon.mm \
                      $(MKV_SOURCE_DIR)/MKVFormatReader.mm \
                      $(MKV_SOURCE_DIR)/MKVFormatReaderCursors.mm \
                      $(MKV_LIBWEBM_DIR)/mkvparser/mkvparser.cc \
                      $(MKV_LIBWEBM_DIR)/mkvparser/mkvreader.cc
MKV_FRAMEWORKS = -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework MediaToolbox -framework AudioToolbox
# libwebm uses its own exceptions/assert flow; keep default C++ settings but
# disable ObjC ARC for the .mm so we can freely mix with C++ heap types.
MKV_CFLAGS = $(ARCHS) $(MIN_VERSION) -fno-objc-arc -fmodules -fmodules-cache-path=$(abspath $(MODULE_CACHE_DIR)) -std=c++17 $(DEBUG_FLAGS) -fvisibility=hidden -Wno-deprecated-declarations -I $(MKV_SOURCE_DIR) -I $(MKV_PRIVATE_DIR) -I $(MKV_LIBWEBM_DIR)
MKV_LDFLAGS = -bundle $(CPP_LIBS)

$(BRAW_BUILD_DIR): | $(BUILD_DIR)
	@mkdir -p "$(BRAW_BUILD_DIR)"

$(BRAW_IMPORT_EXEC): $(BRAW_IMPORT_SOURCES) $(BRAW_SOURCE_DIR)/BRAWFormatReaderInternal.h $(BRAW_IMPORT_INFO) | $(BRAW_BUILD_DIR)
	@mkdir -p "$(BRAW_IMPORT_BUNDLE)/Contents/MacOS"
	@cp "$(BRAW_IMPORT_INFO)" "$(BRAW_IMPORT_BUNDLE)/Contents/Info.plist"
	$(CC) $(BRAW_CFLAGS) $(BRAW_FRAMEWORKS) $(BRAW_IMPORT_SOURCES) $(BRAW_LDFLAGS) -o "$(BRAW_IMPORT_EXEC)"
	@codesign --force --sign - "$(BRAW_IMPORT_BUNDLE)" >/dev/null
	@echo "Built: $(BRAW_IMPORT_BUNDLE)"

$(BRAW_DECODER_EXEC): $(BRAW_DECODER_SOURCES) $(BRAW_SOURCE_DIR)/BRAWVideoDecoderInternal.h $(BRAW_DECODER_INFO) | $(BRAW_BUILD_DIR)
	@mkdir -p "$(BRAW_DECODER_BUNDLE)/Contents/MacOS"
	@cp "$(BRAW_DECODER_INFO)" "$(BRAW_DECODER_BUNDLE)/Contents/Info.plist"
	$(CC) $(BRAW_CFLAGS) $(BRAW_FRAMEWORKS) $(BRAW_DECODER_SOURCES) $(BRAW_LDFLAGS) -o "$(BRAW_DECODER_EXEC)"
	@codesign --force --sign - "$(BRAW_DECODER_BUNDLE)" >/dev/null
	@echo "Built: $(BRAW_DECODER_BUNDLE)"

$(VP9_DECODER_EXEC): $(VP9_DECODER_SOURCES) $(VP9_DECODER_INFO) | $(BUILD_DIR)
	@mkdir -p "$(VP9_DECODER_BUNDLE)/Contents/MacOS"
	@cp "$(VP9_DECODER_INFO)" "$(VP9_DECODER_BUNDLE)/Contents/Info.plist"
	$(CC) $(VP9_CFLAGS) $(VP9_FRAMEWORKS) $(VP9_DECODER_SOURCES) $(VP9_LDFLAGS) -o "$(VP9_DECODER_EXEC)"
	@codesign --force --sign - "$(VP9_DECODER_BUNDLE)" >/dev/null
	@echo "Built: $(VP9_DECODER_BUNDLE)"

vp9-prototype: $(VP9_DECODER_EXEC)
	@echo "Staged: $(VP9_BUILD_DIR)"

$(MKV_IMPORT_EXEC): $(MKV_IMPORT_SOURCES) $(MKV_SOURCE_DIR)/MKVFormatReaderInternal.h $(MKV_IMPORT_INFO) | $(BUILD_DIR)
	@mkdir -p "$(MKV_IMPORT_BUNDLE)/Contents/MacOS"
	@cp "$(MKV_IMPORT_INFO)" "$(MKV_IMPORT_BUNDLE)/Contents/Info.plist"
	$(CC) $(MKV_CFLAGS) $(MKV_FRAMEWORKS) $(MKV_IMPORT_SOURCES) $(MKV_LDFLAGS) -o "$(MKV_IMPORT_EXEC)"
	@codesign --force --sign - "$(MKV_IMPORT_BUNDLE)" >/dev/null
	@echo "Built: $(MKV_IMPORT_BUNDLE)"

mkv-prototype: $(MKV_IMPORT_EXEC)
	@echo "Staged: $(MKV_BUILD_DIR)"

$(BRAW_RAWPROC_EXEC): $(BRAW_RAWPROC_SOURCES) $(BRAW_RAWPROC_DIR)/Sources/BRAWMERAWProcessorInternal.h $(BRAW_RAWPROC_INFO) $(BRAW_RAWPROC_ENTITLEMENTS) $(BRAW_RAWPROC_PROFILE) | $(BRAW_BUILD_DIR)
	@mkdir -p "$(BRAW_RAWPROC_BUNDLE)/Contents/MacOS"
	@test -d "$(BRAW_SDK_FRAMEWORK)" || { echo "Missing BRAW SDK framework at $(BRAW_SDK_FRAMEWORK)"; exit 1; }
	@cp "$(BRAW_RAWPROC_INFO)" "$(BRAW_RAWPROC_BUNDLE)/Contents/Info.plist"
	@cp "$(BRAW_RAWPROC_PROFILE)" "$(BRAW_RAWPROC_BUNDLE)/Contents/embedded.provisionprofile"
	$(CC) $(BRAW_RAWPROC_CFLAGS) $(BRAW_RAWPROC_FRAMEWORKS) $(BRAW_RAWPROC_SOURCES) $(BRAW_RAWPROC_LDFLAGS) -o "$(BRAW_RAWPROC_EXEC)"
	@mkdir -p "$(BRAW_RAWPROC_BUNDLE)/Contents/Frameworks"
	@rm -rf "$(BRAW_RAWPROC_FRAMEWORK_DEST)"
	@cp -R "$(BRAW_SDK_FRAMEWORK)" "$(BRAW_RAWPROC_FRAMEWORK_DEST)"
	@sign_id="$(BRAW_RAWPROC_SIGN_ID)"; \
	if [ -n "$$sign_id" ]; then \
		echo "Signing appex with Developer ID: $$sign_id"; \
		codesign --force --sign "$$sign_id" --options runtime "$(BRAW_RAWPROC_FRAMEWORK_DEST)" >/dev/null; \
		codesign --force --sign "$$sign_id" --options runtime --entitlements "$(BRAW_RAWPROC_ENTITLEMENTS)" "$(BRAW_RAWPROC_BUNDLE)" >/dev/null; \
	else \
		echo "Warning: no Developer ID Application identity; ad-hoc signing (extension will NOT load pluginkit-registered)"; \
		codesign --force --sign - "$(BRAW_RAWPROC_FRAMEWORK_DEST)" >/dev/null; \
		if ! codesign --force --sign - --entitlements "$(BRAW_RAWPROC_ENTITLEMENTS)" "$(BRAW_RAWPROC_BUNDLE)" >/dev/null 2>&1; then \
			echo "Warning: ad-hoc signing with RAW processor entitlements failed; retrying without entitlements"; \
			codesign --force --sign - "$(BRAW_RAWPROC_BUNDLE)" >/dev/null; \
		fi; \
	fi
	@echo "Built: $(BRAW_RAWPROC_BUNDLE)"

BRAW_CLI_SRC = tools/braw-decoder/braw-decoder.mm
BRAW_CLI_BIN = $(BUILD_DIR)/braw-decoder
BRAW_CLI_FRAMEWORK_DIR = /Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries

# Subprocess CLI that hosts the BRAW SDK in its own process. FCP's SpliceKit
# framework talks to it over pipes; see tools/braw-decoder/braw-decoder.mm for
# the wire protocol.
$(BRAW_CLI_BIN): $(BRAW_CLI_SRC) | $(BUILD_DIR)
	$(CC) -arch arm64 -arch x86_64 $(MIN_VERSION) $(OBJCXX_FLAGS) -O2 \
		-F "$(BRAW_CLI_FRAMEWORK_DIR)" \
		-framework Foundation -framework CoreFoundation -framework BlackmagicRawAPI \
		-Wl,-rpath,"$(BRAW_CLI_FRAMEWORK_DIR)" \
		$(BRAW_CLI_SRC) $(CPP_LIBS) -o "$(BRAW_CLI_BIN)"
	@codesign --force --sign - "$(BRAW_CLI_BIN)" >/dev/null
	@echo "Built: $(BRAW_CLI_BIN)"

# Enable the BRAW prototype bundles by default during deploy; override with
# ENABLE_BRAW_PROTOTYPE=0 to skip copying them into the modded FCP app.
ENABLE_BRAW_PROTOTYPE ?= 1
ENABLE_BRAW_RAW_PROCESSOR ?= 0

braw-prototype: $(BRAW_IMPORT_EXEC) $(BRAW_DECODER_EXEC) $(BRAW_CLI_BIN)
	@echo "Staged: $(BRAW_BUILD_DIR)"

braw-raw-processor: $(BRAW_RAWPROC_EXEC)
	@echo "Staged: $(BRAW_RAWPROC_BUNDLE)"
