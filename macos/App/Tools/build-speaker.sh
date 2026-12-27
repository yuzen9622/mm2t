#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$ROOT/.build"
WORK=$(mktemp -d "$ROOT/.build/speaker.XXXXXXXX")
cd "$WORK"
release=sherpa-onnx-v2.0.3-osx-universal2-static-no-tts-lib
ort=onnxruntime-osx-universal2-static_lib-1.28.2
# Optionally reuse the three downloads from an absolute directory.
if [[ $# == 1 ]]; then
  cp "$1"/{runtime.tar.bz2,ort.zip,fbank.tar.gz} .
else
  curl -fLsS --retry 3 -o runtime.tar.bz2 "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/$release.tar.bz2"
  curl -fLsS --retry 3 -o ort.zip "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/$ort.zip"
  curl -fLsS --retry 3 -o fbank.tar.gz https://codeload.github.com/csukuangfj/kaldi-native-fbank/tar.gz/refs/tags/v1.23.1
fi
shasum -a 256 -c <<'HASHES'
f7f4010a0b8fb45ffed6a09787932a9c3a45d80a79c547264620579f9d724d2c  runtime.tar.bz2
6e75881bd42d7679581a72b77b2c290ad0b9296bb6c72bfb087b9777f532d5ea  ort.zip
c9722d55bf791d591baf6f79c8db8c66b7eeacf3bec59a4ac37864eacf2e8f37  fbank.tar.gz
HASHES
tar -xf runtime.tar.bz2
tar -xf fbank.tar.gz
unzip -q ort.zip
printf '%s\n' _mm2t_speaker_create _mm2t_speaker_destroy _mm2t_speaker_embed > exports
for arch in arm64 x86_64; do
  xcrun clang++ -std=c++17 -arch "$arch" -mmacosx-version-min=14.2 -O3 -I"$ort/include" -Ikaldi-native-fbank-1.23.1 \
    -I"$ROOT/Sources/CERes2Net/include" -c "$ROOT/App/Tools/speaker.cpp" -o "bridge-$arch.o"
  # Localize the runtime's bundled protobuf and other C++ symbols before linking with Bergamot.
  xcrun ld -r -arch "$arch" -platform_version macos 14.2 14.2 -exported_symbols_list exports \
    -o "speaker-$arch.o" "bridge-$arch.o" "$release/lib/libkaldi-native-fbank-core.a" \
    "$release/lib/libkissfft-float.a" "$ort/lib/libonnxruntime.a"
  xcrun libtool -static -o "$arch.a" "speaker-$arch.o"
done
xcrun lipo -create arm64.a x86_64.a -output libMM2TSpeaker.a
xcodebuild -create-xcframework -library "$WORK/libMM2TSpeaker.a" -output MM2TSpeaker.xcframework
ditto -c -k --keepParent MM2TSpeaker.xcframework MM2TSpeaker.xcframework.zip
mv MM2TSpeaker.xcframework.zip "$ROOT/Vendor/"
