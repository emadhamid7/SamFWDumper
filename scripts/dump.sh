#!/bin/bash
# =============================================================================
# SamFWDumper - Automated Samsung Firmware Extraction
# Copyright (C) 2026 Xiatsuma
# Licensed under PolyForm Noncommercial License 1.0.0
# https://polyformproject.org/licenses/noncommercial/1.0.0
#
# You may NOT use this file except in compliance with the License.
# Commercial use, removal of this header, or distribution without attribution
# is strictly prohibited. For permissions: https://github.com/Xiatsuma
# =============================================================================
# Modified: staging dir + optional EROFS/ext4 conversion + optional debloat
# (see scripts/convert.sh). Settings come from environment variables:
#   OUTPUT_FS, EROFS_COMPRESS, DEBLOAT
# =============================================================================
set -e

echo "═══════════════════════════════════════"
echo "   Universal Samsung Firmware Extractor"
echo "═══════════════════════════════════════"

URL="$1"
COMPRESSION_LEVEL="${2:-none}"
SELECTED_PARTITIONS="$3"

export OUTPUT_FS="${OUTPUT_FS:-original}"
export EROFS_COMPRESS="${EROFS_COMPRESS:-lz4hc}"
export DEBLOAT="${DEBLOAT:-false}"

[ -z "$URL" ] && { echo "❌ No URL"; exit 1; }
[ -z "$SELECTED_PARTITIONS" ] && { echo "❌ No partitions selected"; exit 1; }

# Set compression flag
NO_XZ=false
case "$COMPRESSION_LEVEL" in
  none) NO_XZ=true; XZ_FLAGS="" ;;
  0) XZ_FLAGS="-0" ;;
  3) XZ_FLAGS="-3" ;;
  6) XZ_FLAGS="-6" ;;
  9) XZ_FLAGS="-9" ;;
  *) XZ_FLAGS="-6" ;;
esac

echo "Compression level: $COMPRESSION_LEVEL"
echo "Partitions to extract: $SELECTED_PARTITIONS"
echo "Output filesystem: $OUTPUT_FS"
echo "Debloat: $DEBLOAT"

chmod +x bin/lp/* bin/ext4/* bin/erofs-utils/* bin/py_scripts/* 2>/dev/null || true

# Warn early (before the long download) if debloat/debloat.sh is missing/broken
bash scripts/convert.sh --check

SUPER_PARTS="system system_ext product vendor vendor_dlkm system_dlkm odm odm_dlkm"
NEED_SUPER=false
for PART in $SELECTED_PARTITIONS; do
  for SP in $SUPER_PARTS; do
    if [ "$PART" = "$SP" ]; then
      NEED_SUPER=true
      break 2
    fi
  done
done

echo ""; echo "[1/6] Downloading..."
[ "${SKIP_DOWNLOAD:-false}" = "true" ] || wget --no-check-certificate -O "firmware.zip" "$URL" 2>&1 | tail -3
[ ! -f "firmware.zip" ] && { echo "❌ Download failed"; exit 1; }
FILESIZE=$(stat -c%s "firmware.zip")
[ "$FILESIZE" -eq 0 ] && { echo "❌ Empty file"; exit 1; }
echo "✅ Downloaded: $(numfmt --to=iec $FILESIZE)"

echo ""; echo "[2/6] Extracting ZIP..."
unzip -o "firmware.zip" >/dev/null 2>&1
rm -f "firmware.zip"
echo "✅ Done"

echo ""; echo "[3/6] Extracting AP..."
AP_FILE=$(find . -name "AP_*.tar.md5" -o -name "AP_*.tar" | head -n 1)
[ -z "$AP_FILE" ] && { echo "❌ AP file not found"; exit 1; }
echo "  Extracting: $(basename "$AP_FILE")"

EXTRACT_ARGS=()
for PART in $SELECTED_PARTITIONS; do
  EXTRACT_ARGS+=("*${PART}.img*" "*${PART}_a.img*" "*${PART}_b.img*")
done
$NEED_SUPER && EXTRACT_ARGS+=("*super.img*")

tar --no-anchored --wildcards -xf "$AP_FILE" "${EXTRACT_ARGS[@]}" 2>/dev/null || tar -xf "$AP_FILE" >/dev/null 2>&1
rm -f "$AP_FILE"
# Other firmware tars are not needed any more, free the disk space
rm -f BL_*.tar* CP_*.tar* CSC_*.tar* HOME_CSC_*.tar* 2>/dev/null || true
echo "✅ Done"

echo ""; echo "[4/6] Extracting partitions..."
mkdir -p stage processed

# Process individual partitions first (keep original names: _a, _b, or none)
echo "  Processing individual partitions..."
for PART in $SELECTED_PARTITIONS; do
  # Skip if already staged
  [ -f "stage/${PART}.img" ] && continue
  [ -f "stage/${PART}_a.img" ] && continue
  [ -f "stage/${PART}_b.img" ] && continue

  FILE=$(find . -maxdepth 1 \( -name "${PART}.img.lz4" -o -name "${PART}.img" -o -name "${PART}_a.img.lz4" -o -name "${PART}_a.img" -o -name "${PART}_b.img.lz4" -o -name "${PART}_b.img" \) | head -n 1)
  if [ -n "$FILE" ] && [ -f "$FILE" ]; then
    echo "    ✓ Found: $(basename "$FILE")"

    # Decompress LZ4 if needed
    if [[ "$FILE" == *.lz4 ]]; then
      lz4 -d "$FILE" "${FILE%.lz4}" 2>/dev/null || true
      rm -f "$FILE"
      FILE="${FILE%.lz4}"
    fi

    # Keep original basename, stage it (converted/compressed later)
    mv "$FILE" "stage/$(basename "$FILE")"
  fi
done

# Extract super.img partitions (ONLY selected ones)
SUPER_FILE=$(find . -maxdepth 1 -name "super.img*" | head -n 1)
if $NEED_SUPER && [ -n "$SUPER_FILE" ] && [ -f "$SUPER_FILE" ]; then
  echo ""; echo "  Extracting super.img..."

  # Decompress LZ4
  if [[ "$SUPER_FILE" == *.lz4 ]]; then
    echo "    Decompressing LZ4..."
    lz4 -d "$SUPER_FILE" "super.img" 2>/dev/null || { echo "    ❌ LZ4 failed"; exit 1; }
    rm -f "$SUPER_FILE"
    SUPER_FILE="super.img"
  fi

  # Convert sparse if needed
  if file "$SUPER_FILE" 2>/dev/null | grep -q "sparse"; then
    echo "    Converting sparse image..."
    if command -v simg2img &>/dev/null; then
      simg2img "$SUPER_FILE" "super.raw.img" 2>/dev/null
    elif [ -f "bin/ext4/simg2img" ]; then
      bin/ext4/simg2img "$SUPER_FILE" "super.raw.img" 2>/dev/null
    else
      echo "    ⚠️ simg2img not found"
      exit 1
    fi
    # sparse super is no longer needed once the raw one exists: free disk space
    [ -f "super.raw.img" ] && { rm -f "$SUPER_FILE"; SUPER_FILE="super.raw.img"; }
  fi

  # Extract with lpunpack
  echo "    Extracting dynamic partitions..."
  mkdir -p super_dump

  if [ -f "bin/lp/lpunpack" ]; then
    bin/lp/lpunpack "$SUPER_FILE" super_dump 2>/dev/null || { echo "      ❌ lpunpack failed"; exit 1; }
  else
    echo "      ❌ lpunpack not found"
    exit 1
  fi
  # super is no longer needed: free ~10 GB before conversion
  rm -f super.img super.raw.img super.img.lz4

  # ONLY stage selected partitions (keep original names: _a, _b, or none)
  echo "    Staging ONLY selected partitions..."
  for PART in $SELECTED_PARTITIONS; do
    # Try _a slot first, then non-suffixed, then _b slot
    for SUFFIX in "_a" "" "_b"; do
      IMG_FILE="super_dump/${PART}${SUFFIX}.img"
      if [ -f "$IMG_FILE" ]; then
        BASENAME="${PART}${SUFFIX}.img"
        echo "      ✓ $BASENAME"
        mv "$IMG_FILE" "stage/$BASENAME"
        break  # Move to next partition once we find it
      fi
    done
  done

  rm -rf super_dump super.img super.raw.img
elif $NEED_SUPER; then
  echo "  ⚠️ super.img not found"
fi

echo ""; echo "[5/6] Convert / debloat..."
if [ "$OUTPUT_FS" != "original" ] || [ "$DEBLOAT" = "true" ]; then
  bash scripts/convert.sh stage
else
  echo "  Skipped (output filesystem = original, debloat = off)"
fi

echo ""; echo "[6/6] Packaging..."
for IMG in stage/*; do
  [ -f "$IMG" ] || continue
  BASENAME=$(basename "$IMG")
  if $NO_XZ; then
    mv "$IMG" "processed/$BASENAME"
  elif xz $XZ_FLAGS -T0 "$IMG" 2>/dev/null; then
    mv "${IMG}.xz" "processed/${BASENAME}.xz"
  else
    rm -f "${IMG}.xz"
    mv "$IMG" "processed/$BASENAME"
  fi
  echo "    ✓ $BASENAME"
done
rm -rf stage

echo ""; echo "Results:"; cd processed
FILE_COUNT=$(ls -1 | wc -l)
[ "$FILE_COUNT" -eq 0 ] && { echo "❌ Nothing extracted!"; exit 1; }

TOTAL_SIZE=$(du -sh . | cut -f1)
echo "═══════════════════════════════════════"
echo "✅ Extracted $FILE_COUNT partitions"
echo "Total size: $TOTAL_SIZE"
echo "Compression: $COMPRESSION_LEVEL | Filesystem: $OUTPUT_FS | Debloat: $DEBLOAT"
echo ""; echo "Files:"
ls -lh
echo "═══════════════════════════════════════"
echo "✅ Done!"
