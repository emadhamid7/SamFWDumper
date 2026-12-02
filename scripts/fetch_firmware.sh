#!/bin/bash
# =============================================================================
# Firmware fetcher: SamFW direct link OR samloader (Samsung FUS)
#
#   fetch_firmware.sh <SamFW url>              <out.zip>
#   fetch_firmware.sh <MODEL/CSC/IMEI[/SERIAL]> <out.zip>
#   fetch_firmware.sh --latest <MODEL/CSC/IMEI[/SERIAL]>   (prints latest AP version)
#
# Example: fetch_firmware.sh SM-S901B/EUX/350330051234562 firmware.zip
# =============================================================================
set -e

parse_info() {
  IFS='/' read -r MODEL CSC IMEI SERIAL <<< "$1"
  if [[ ! "$MODEL" =~ ^SM-[A-Za-z0-9]+$ ]] || [[ ! "$CSC" =~ ^[A-Za-z0-9]{3}$ ]] || [[ ! "$IMEI" =~ ^[0-9]{8,15}$ ]]; then
    echo "❌ Invalid samloader info: expected MODEL/CSC/IMEI[/SERIAL], e.g. SM-S901B/EUX/350330051234562" >&2
    exit 1
  fi
  if [ -n "$SERIAL" ] && [[ ! "$SERIAL" =~ ^[A-Za-z0-9]+$ ]]; then
    echo "❌ Invalid serial number" >&2
    exit 1
  fi
  # -s is only passed when a serial was given
  SL_ARGS=(-m "$MODEL" -r "$CSC" -i "$IMEI")
  [ -n "$SERIAL" ] && SL_ARGS+=(-s "$SERIAL")
  return 0
}

latest_version() {
  # checkupdate prints e.g. S901BXXSPGZK3/S901BOXMPGZK3/S901BXXSPGZK3 (AP/CSC/CP)
  samloader "${SL_ARGS[@]}" checkupdate | tr -d '\r' | grep -oE '[A-Z0-9]{8,}/[A-Z0-9]{8,}/[A-Z0-9]{8,}' | head -n 1
}

if [ "$1" = "--latest" ]; then
  parse_info "$2"
  VERSION="$(latest_version)"
  [ -z "$VERSION" ] && { echo "❌ Could not fetch latest firmware version" >&2; exit 1; }
  echo "${VERSION%%/*}"
  exit 0
fi

INPUT="$1"
OUT_ZIP="$2"
[ -z "$INPUT" ] || [ -z "$OUT_ZIP" ] && { echo "Usage: $0 <url|MODEL/CSC/IMEI[/SERIAL]> <out.zip>" >&2; exit 1; }

# ---------------- SamFW direct link ----------------
if [[ "$INPUT" =~ ^https?:// ]]; then
  wget --no-check-certificate -O "$OUT_ZIP" "$INPUT" 2>&1 | tail -3
  exit 0
fi

# ---------------- samloader ----------------
command -v samloader >/dev/null 2>&1 || { echo "❌ samloader is not installed" >&2; exit 1; }
parse_info "$INPUT"

echo "  Model: $MODEL | CSC: $CSC"
VERSION="$(latest_version)"
[ -z "$VERSION" ] && { echo "❌ Could not fetch latest firmware version" >&2; exit 1; }
echo "  Latest firmware: $VERSION"

OUT_ABS="$(realpath -m "$OUT_ZIP")"
DL_DIR="$(mktemp -d "${PWD}/samloader_dl.XXXXXX")"

# samloader writes its logs to the current directory, run it from the temp dir
(
  cd "$DL_DIR" || exit 1
  samloader "${SL_ARGS[@]}" download -O "$DL_DIR" 1>/dev/null || exit 1
) || { echo "❌ samloader download failed" >&2; rm -rf "$DL_DIR"; exit 1; }

ZIP_FILE="$(find "$DL_DIR" -name '*.zip' | sort -r | head -n 1)"

# Some samloader builds only download the encrypted file, decrypt it then
if [ -z "$ZIP_FILE" ]; then
  ENC_FILE="$(find "$DL_DIR" -name '*.enc*' | head -n 1)"
  if [ -n "$ENC_FILE" ]; then
    ENC_VER="${ENC_FILE##*.enc}"
    echo "  Decrypting $(basename "$ENC_FILE")..."
    samloader "${SL_ARGS[@]}" decrypt -v "$VERSION" -V "$ENC_VER" -i "$ENC_FILE" -o "$DL_DIR/firmware.zip" 1>/dev/null \
      || { echo "❌ Decrypt failed" >&2; rm -rf "$DL_DIR"; exit 1; }
    rm -f "$ENC_FILE"   # free disk space
    ZIP_FILE="$DL_DIR/firmware.zip"
  fi
fi

[ -z "$ZIP_FILE" ] || [ ! -f "$ZIP_FILE" ] && { echo "❌ Download failed" >&2; rm -rf "$DL_DIR"; exit 1; }

mv "$ZIP_FILE" "$OUT_ABS"
rm -rf "$DL_DIR"
echo "  Saved: $OUT_ZIP"
