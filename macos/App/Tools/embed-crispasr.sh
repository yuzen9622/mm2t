#!/bin/sh
set -eu
case " $ARCHS " in *' arm64 '*) ;; *) exit 0 ;; esac
archive="$SRCROOT/../Vendor/CrispASR/crispasr-0.8.58-arm64.tgz"
expected=9808020c023e9f4de48295c36424a4e26e354e247de555ab888cf40ceafac7a1
actual=$(shasum -a 256 "$archive")
[ "${actual%% *}" = "$expected" ] || { printf '%s\n' 'CrispASR archive checksum mismatch' >&2; exit 1; }
stage="$DERIVED_FILE_DIR/CrispASR"
mkdir -p "$stage"
tar -xzf "$archive" -C "$stage" --strip-components 1
exe="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/crispasr"
lib="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/libc2pa_c.dylib"
notices="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/CrispASR"
mkdir -p "$(dirname "$exe")" "$(dirname "$lib")" "$notices"
install -m 755 "$stage/crispasr" "$exe"
install -m 755 "$stage/libc2pa_c.dylib" "$lib"
install -m 644 "$stage/LICENSE" "$stage/THIRD_PARTY_NOTICES.txt" "$notices/"
install_name_tool -change @rpath/libc2pa_c.dylib @executable_path/../Frameworks/libc2pa_c.dylib "$exe"
identity=${EXPANDED_CODE_SIGN_IDENTITY:--}
for code in "$lib" "$exe"; do
    if [ "$identity" = - ]; then
        # Library validation rejects ad-hoc libraries, which have no Team ID.
        codesign --force --sign - "$code"
    elif [ "$CONFIGURATION" = Release ]; then
        codesign --force --options runtime --timestamp --sign "$identity" "$code"
    else
        codesign --force --options runtime --sign "$identity" "$code"
    fi
done
