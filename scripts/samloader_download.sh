#!/bin/bash
# =============================================================================
# Samloader firmware downloader (Samsung FUS)
#
# Input comes from environment variables:
#   FW_MODEL    e.g. SM-S901B
#   FW_CSC      e.g. EUX
#   FW_IMEI     IMEI or 8 digit TAC
#   FW_SERIAL   (optional) serial number, only for devices that don't take an IMEI
#   FW_VERSION  (optional) e.g. S901BXXSPGZK3. Empty = download whatever is latest.
#               Samsung's server only hands out the latest build, so this works as a
#               safety check: if the latest build is not this version the run stops
#               BEFORE downloading anything.
#   SAMLOADER_RETRIES  (optional) attempts for network steps, default 3
#
# Usage:
#   samloader_download.sh --resolve               prints the AP version that will be downloaded
#   samloader_download.sh <out.zip> <info.txt>    downloads firmware + writes firmware details
# =============================================================================
set -e

die() { echo "❌ $*" >&2; exit 1; }

MODEL="$FW_MODEL"; CSC="$FW_CSC"; IMEI="$FW_IMEI"; SERIAL="$FW_SERIAL"
REQ_VERSION="$(echo "$FW_VERSION" | tr -d '[:space:]')"; REQ_VERSION="${REQ_VERSION^^}"
RETRIES="${SAMLOADER_RETRIES:-3}"

[[ "$MODEL" =~ ^SM-[A-Za-z0-9]+$ ]]  || die "Invalid model (example: SM-S901B)"
[[ "$CSC" =~ ^[A-Za-z0-9]{3}$ ]]      || die "Invalid CSC (example: EUX)"
[[ "$IMEI" =~ ^[0-9]{8,15}$ ]]        || die "Invalid IMEI (8 digit TAC or 15 digit IMEI)"
[ -z "$SERIAL" ] || [[ "$SERIAL" =~ ^[A-Za-z0-9]+$ ]] || die "Invalid serial number"
[ -z "$REQ_VERSION" ] || [[ "$REQ_VERSION" =~ ^[A-Z0-9]+(/[A-Z0-9]*){0,3}$ ]] || die "Invalid version (example: S901BXXSPGZK3)"
[[ "$RETRIES" =~ ^[1-9][0-9]*$ ]]     || RETRIES=3

command -v samloader >/dev/null 2>&1 || die "samloader is not installed"

# -s is only passed when a serial was given
SL_ARGS=(-m "$MODEL" -r "$CSC" -i "$IMEI")
[ -n "$SERIAL" ] && SL_ARGS+=(-s "$SERIAL")

# ---------------------------------------------------------------------------
# Latest version (checkupdate needs no IMEI). e.g. S901BXXSPGZK3/S901BOXMPGZK3/S901BXXSPGZK3/S901BXXSPGZK3
# ---------------------------------------------------------------------------
LATEST_RAW=""
for ((i = 1; i <= RETRIES; i++)); do
  LATEST_RAW="$(samloader -m "$MODEL" -r "$CSC" checkupdate 2>/dev/null | tr -d '\r' \
    | grep -oE '[A-Z0-9]{6,}/[A-Z0-9]{6,}(/[A-Z0-9]*){0,2}' | head -n 1)"
  [ -n "$LATEST_RAW" ] && break
  if [ "$i" -lt "$RETRIES" ]; then
    echo "  ! Could not fetch latest version ($i/$RETRIES), retrying..." >&2
    sleep $((i * 15))
  fi
done
[ -n "$LATEST_RAW" ] || die "Could not fetch the latest firmware version for $MODEL/$CSC"

IFS='/' read -r L_AP L_CSC L_CP _ <<< "$LATEST_RAW"
L_CP="${L_CP:-$L_AP}"

# ---------------------------------------------------------------------------
# Version guard
# ---------------------------------------------------------------------------
if [ -n "$REQ_VERSION" ]; then
  IFS='/' read -r R_AP R_CSC _ <<< "$REQ_VERSION"
  if [ "$R_AP" != "$L_AP" ] || { [ -n "$R_CSC" ] && [ "$R_CSC" != "$L_CSC" ]; }; then
    die "Requested $REQ_VERSION but the latest build on Samsung's servers for $MODEL/$CSC is $L_AP/$L_CSC. Samloader can only download the latest build; leave 'version' empty to download it anyway."
  fi
fi

if [ "$1" = "--resolve" ]; then
  echo "$L_AP"
  exit 0
fi

OUT_ZIP="$1"; INFO_FILE="$2"
[ -n "$OUT_ZIP" ] && [ -n "$INFO_FILE" ] || die "Usage: $0 --resolve | <out.zip> <info.txt>"

echo "  Model: $MODEL | CSC: $CSC"
echo "  Latest firmware: $LATEST_RAW"
[ -n "$REQ_VERSION" ] && echo "  Requested version matches the latest build"

OUT_ABS="$(realpath -m "$OUT_ZIP")"
INFO_ABS="$(realpath -m "$INFO_FILE")"
DL_DIR="$(mktemp -d "${PWD}/samloader_dl.XXXXXX")"
trap 'rm -rf "$DL_DIR"' EXIT

# ---------------------------------------------------------------------------
# Download (samloader resumes partial downloads, so a retry keeps the same dir)
# samloader writes its logs to the current directory, run it from the temp dir
# ---------------------------------------------------------------------------
DL_OK=false
for ((i = 1; i <= RETRIES; i++)); do
  if ( cd "$DL_DIR" && samloader "${SL_ARGS[@]}" download -O "$DL_DIR" 1>/dev/null ); then
    DL_OK=true
    break
  fi
  if [ "$i" -lt "$RETRIES" ]; then
    echo "  ! Download failed ($i/$RETRIES), retrying in $((i * 15))s..." >&2
    sleep $((i * 15))
  fi
done
$DL_OK || die "samloader download failed after $RETRIES attempts"

ZIP_FILE="$(find "$DL_DIR" -name '*.zip' | sort -r | head -n 1)"

# Older samloader builds only download the encrypted file, decrypt it then
if [ -z "$ZIP_FILE" ]; then
  ENC_FILE="$(find "$DL_DIR" -name '*.enc*' | head -n 1)"
  if [ -n "$ENC_FILE" ]; then
    echo "  Decrypting $(basename "$ENC_FILE")..."
    DEC_OUT="$DL_DIR/firmware.zip"
    samloader "${SL_ARGS[@]}" decrypt -v "$LATEST_RAW" -i "$ENC_FILE" -o "$DEC_OUT" 1>/dev/null \
      || samloader "${SL_ARGS[@]}" decrypt -v "$LATEST_RAW" -V "${ENC_FILE##*.enc}" -i "$ENC_FILE" -o "$DEC_OUT" 1>/dev/null \
      || die "Decrypt failed"
    rm -f "$ENC_FILE"   # free disk space
    ZIP_FILE="$DEC_OUT"
  fi
fi

[ -n "$ZIP_FILE" ] && [ -f "$ZIP_FILE" ] || die "Download failed (no firmware zip found)"

# Cheap sanity check: the zip must be readable (only reads the central directory)
NAMES="$(unzip -Z1 "$ZIP_FILE" 2>/dev/null || true)"
[ -n "$NAMES" ] || die "Downloaded file is not a valid zip"
echo "$NAMES" | grep -q "^AP_${L_AP}_" || echo "  ⚠️ AP file name does not contain $L_AP, check firmware-info.txt" >&2

# ---------------------------------------------------------------------------
# Firmware details
# ---------------------------------------------------------------------------
CODE="${MODEL#SM-}"
name_of() { echo "$NAMES" | grep -E "^$1_" | head -n 1; }
ver_of()  { echo "$1" | grep -oE "${CODE}[A-Z0-9]+" | head -n 1; }
show()    { [ -n "$1" ] && echo "$1" || echo "N/A"; }

AP_F="$(name_of AP)"; BL_F="$(name_of BL)"; CP_F="$(name_of CP)"
CSC_F="$(name_of CSC)"; HCSC_F="$(name_of HOME_CSC)"

cat > "$INFO_ABS" <<INFO
Firmware Information
====================
Model             : $MODEL
CSC (region)      : $CSC
Firmware version  : $L_AP/$L_CSC/$L_CP   (AP/CSC/CP)

AP                : $(show "$(ver_of "$AP_F")")
BL                : $(show "$(ver_of "$BL_F")")
CP                : $(show "$(ver_of "$CP_F")")
CSC               : $(show "$(ver_of "$CSC_F")")
HOME_CSC          : $(show "$(ver_of "$HCSC_F")")

Source            : Samsung FUS (samloader)
Downloaded (UTC)  : $(date -u +"%Y-%m-%d %H:%M:%S")

Package files
-------------
$NAMES
INFO

mv "$ZIP_FILE" "$OUT_ABS"
echo "  Saved: $OUT_ZIP"
# DL_DIR (partial/encrypted leftovers) is removed by the EXIT trap
