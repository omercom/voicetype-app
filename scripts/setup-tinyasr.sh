#!/usr/bin/env bash
set -euo pipefail

# TinyASR (TelegramMessenger/TinyASR) native kütüphane ve model kurulum betiği.
# Kullanım:
#   ./scripts/setup-tinyasr.sh                  # Varsayılan: tr-az + en-es-it-pt + VAD + TinyPar + TinyLID
#   ./scripts/setup-tinyasr.sh tr-az fr-de      # Belirli dil paketlerini indir
#   VOICETYPE_REBUILD_TINYASR_LIB=1 ./scripts/setup-tinyasr.sh  # libtinyasr.a'yı kaynak koddan yeniden derle

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL_DIR="${VOICETYPE_TINYASR_DIR:-$HOME/.voice_typing/stt/tinyasr}"
HF_BASE="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

if [ "$#" -gt 0 ]; then
    PACKS=("$@")
else
    PACKS=("tr-az" "en-es-it-pt")
fi

mkdir -p "$MODEL_DIR"

download_gz() {
    local name="$1"
    local target="$MODEL_DIR/$name"
    if [ -f "$target" ]; then
        echo "✓ Mevcut: $name"
        return 0
    fi
    echo "⬇️  İndiriliyor: ${name}.gz"
    local tmp="${target}.gz.part"
    curl -fL --retry 3 "${HF_BASE}/${name}.gz" -o "$tmp"
    gunzip -c "$tmp" > "${target}.part"
    mv "${target}.part" "$target"
    rm -f "$tmp"
    echo "✅ Hazır: $name ($(ls -lh "$target" | awk '{print $5}'))"
}

echo "📦 TinyASR modelleri indiriliyor -> $MODEL_DIR"
download_gz "silero_vad.onnx"
download_gz "tinypar.tpar"
download_gz "tinylid.bin"
for pack in "${PACKS[@]}"; do
    download_gz "${pack}.tzf"
done

if [ "${VOICETYPE_REBUILD_TINYASR_LIB:-0}" = "1" ] || [ ! -f "$SCRIPT_DIR/Frameworks/CTinyASR.xcframework/macos-arm64/libtinyasr.a" ]; then
    echo "🦀 libtinyasr.a derleniyor (github.com/dkaraush/tinyasr)..."
    TMP_SRC="$(mktemp -d)"
    trap 'rm -rf "$TMP_SRC"' EXIT
    git clone --depth 1 --filter=blob:none --sparse https://github.com/dkaraush/tinyasr.git "$TMP_SRC/tinyasr"
    (cd "$TMP_SRC/tinyasr" && git sparse-checkout set src include Cargo.toml LICENSE && CARGO_PROFILE_RELEASE_LTO=fat RUSTFLAGS="-C embed-bitcode=yes" cargo build --release --features c-api)
    OUT_FW="$SCRIPT_DIR/Frameworks/CTinyASR.xcframework"
    rm -rf "$OUT_FW"
    mkdir -p "$OUT_FW/macos-arm64/Headers"
    cp "$TMP_SRC/tinyasr/target/release/libtinyasr.a" "$OUT_FW/macos-arm64/libtinyasr.a"
    cp "$TMP_SRC/tinyasr/include/tinyasr.h" "$TMP_SRC/tinyasr/include/tinylid.h" "$OUT_FW/macos-arm64/Headers/"
    cat << 'EOF' > "$OUT_FW/macos-arm64/Headers/module.modulemap"
module CTinyASR {
    header "tinyasr.h"
    header "tinylid.h"
    export *
}
EOF
    cat << 'EOF' > "$OUT_FW/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key>
			<string>libtinyasr.a</string>
			<key>HeadersPath</key>
			<string>Headers</string>
			<key>LibraryIdentifier</key>
			<string>macos-arm64</string>
			<key>LibraryPath</key>
			<string>libtinyasr.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>macos</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
EOF
    echo "✅ CTinyASR.xcframework güncellendi."
fi

echo "🎉 TinyASR kurulumu tamamlandı!"
