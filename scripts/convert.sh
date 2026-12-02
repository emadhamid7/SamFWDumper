#!/bin/bash
# =============================================================================
# SamFWDumper add-on: convert partition images to EROFS / ext4 and optionally
# debloat them. Part of SamFWDumper (see LICENSE).
#
# Usage:
#   bash scripts/convert.sh <stage_dir>     convert/debloat every *.img in it (in place)
#   bash scripts/convert.sh --check         only validate the debloat file (fail fast)
#
# Settings (environment variables):
#   OUTPUT_FS       erofs | ext4 | original      (default: original = no conversion)
#   EROFS_COMPRESS  lz4hc | lz4 | none           (default: lz4hc, EROFS output only)
#   DEBLOAT         true | false                 (default: false)
#   DEBLOAT_FILE    path inside the repo, or http(s) URL   (default: debloat/debloat.sh)
#   TARGET_VARS     "TARGET_X=1 TARGET_Y=foo" exported before the debloat file runs
#
# Works on any filesystem found in the image: EROFS, ext4, F2FS (sparse is
# un-sparsed first). Images that are not filesystems (boot, dtbo, ...) are
# never touched. If one image fails, the ORIGINAL image is kept and a warning
# is raised, so you always get something back.
# =============================================================================

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
OUTPUT_FS="${OUTPUT_FS:-original}"
EROFS_COMPRESS="${EROFS_COMPRESS:-lz4hc}"
DEBLOAT="${DEBLOAT:-false}"
DEBLOAT_FILE="${DEBLOAT_FILE:-debloat/debloat.sh}"
TARGET_VARS="${TARGET_VARS:-}"

WORK_ROOT="$REPO_DIR/_convert"
TREE_DIR="$WORK_ROOT/tree"
MNT="$WORK_ROOT/mnt"
DEBLOAT_PATH=""

warn() { echo "⚠️  $*"; echo "::warning::$*"; }

# ── Resolve + validate the debloat file ─────────────────────────────────────
resolve_debloat_file() {
    case "$DEBLOAT_FILE" in
        http://*|https://*)
            mkdir -p "$WORK_ROOT"
            DEBLOAT_PATH="$WORK_ROOT/debloat_remote.sh"
            curl -fsSL "$DEBLOAT_FILE" -o "$DEBLOAT_PATH" \
                || { echo "❌ Could not download debloat file: $DEBLOAT_FILE"; return 1; }
            ;;
        /*) DEBLOAT_PATH="$DEBLOAT_FILE" ;;
        *)  DEBLOAT_PATH="$REPO_DIR/$DEBLOAT_FILE" ;;
    esac
    # shellcheck disable=SC1091
    source "$REPO_DIR/scripts/debloat_lib.sh"
    DEBLOAT_CHECK "$DEBLOAT_PATH"
}

case "$OUTPUT_FS" in
    original|erofs|ext4) ;;
    *) echo "❌ OUTPUT_FS must be erofs, ext4 or original (got: $OUTPUT_FS)"; exit 1 ;;
esac

if [ "${1:-}" = "--check" ]; then
    if [ "$DEBLOAT" = "true" ]; then
        resolve_debloat_file || { rm -rf "$WORK_ROOT"; exit 1; }
        echo "✅ Debloat file OK: $DEBLOAT_FILE"
        rm -rf "$WORK_ROOT"
    fi
    exit 0
fi

STAGE="${1:?usage: convert.sh <stage_dir> | --check}"

# Needs root (mount, ownership, xattrs). Re-run through sudo if necessary.
if [ "$(id -u)" -ne 0 ]; then
    exec sudo -E bash "$0" "$@"
fi
ORIG_UID="${SUDO_UID:-0}"; ORIG_GID="${SUDO_GID:-0}"

DEBLOAT_ON=false
if [ "$DEBLOAT" = "true" ]; then
    resolve_debloat_file || exit 1
    DEBLOAT_ON=true
fi

for kv in $TARGET_VARS; do
    if [[ "$kv" =~ ^[A-Za-z_][A-Za-z0-9_]*=.*$ ]]; then export "$kv"; else warn "Ignored invalid TARGET_VARS entry: $kv"; fi
done

mkdir -p "$WORK_ROOT" "$TREE_DIR" "$MNT" "$WORK_ROOT/out"
cleanup() {
    mountpoint -q "$MNT" 2>/dev/null && { umount "$MNT" 2>/dev/null || umount -l "$MNT" 2>/dev/null; }
    rm -rf "$WORK_ROOT"
    chown -R "$ORIG_UID:$ORIG_GID" "$STAGE" 2>/dev/null
}
trap cleanup EXIT

# ── Helpers ─────────────────────────────────────────────────────────────────
fs_type() { # echoes: sparse | erofs | f2fs | ext4 | unknown
    local m
    m=$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')
    [ "$m" = "3aff26ed" ] && { echo sparse; return; }
    m=$(od -An -tx1 -j1024 -N4 "$1" 2>/dev/null | tr -d ' \n')
    [ "$m" = "e2e1f5e0" ] && { echo erofs; return; }
    [ "$m" = "1020f5f2" ] && { echo f2fs; return; }
    m=$(od -An -tx1 -j1080 -N2 "$1" 2>/dev/null | tr -d ' \n')
    [ "$m" = "53ef" ] && { echo ext4; return; }
    echo unknown
}

part_of() { local p="${1%.img}"; p="${p%_a}"; p="${p%_b}"; echo "$p"; }

is_fs_part() {
    case "$1" in system|system_ext|product|vendor|vendor_dlkm|system_dlkm|odm|odm_dlkm) return 0 ;; esac
    return 1
}
is_debloat_part() {
    case "$1" in system|system_ext|product|vendor) return 0 ;; esac
    return 1
}

copy_tree() { # src dest
    if command -v rsync >/dev/null 2>&1; then
        rsync -aHX --numeric-ids "$1"/ "$2"/
        local rc=$?
        [ $rc -eq 0 ] || [ $rc -eq 24 ] && return 0
        echo "    rsync with xattrs failed ($rc), retrying without xattrs (SELinux labels lost)"
        rsync -aH --numeric-ids "$1"/ "$2"/
        rc=$?
        [ $rc -eq 0 ] || [ $rc -eq 24 ]
    else
        cp -a "$1"/. "$2"/
    fi
}

MODS_TRIED=0
try_mount() { mount -t "$1" -o ro,loop "$2" "$MNT" 2>/dev/null; }
mount_fs() { # type img
    try_mount "$1" "$2" && return 0
    modprobe -q "$1" 2>/dev/null
    try_mount "$1" "$2" && return 0
    if [ "$1" != "ext4" ] && [ "$MODS_TRIED" = "0" ]; then
        MODS_TRIED=1
        echo "    kernel has no $1 support, trying linux-modules-extra..."
        apt-get install -y "linux-modules-extra-$(uname -r)" >/dev/null 2>&1
        modprobe -q "$1" 2>/dev/null
    fi
    try_mount "$1" "$2"
}

erofs_userspace_extract() { # img dest
    local img="$1" dest="$2" tmp="$WORK_ROOT/ex" base tool ok=0
    base=$(basename "$img" .img)
    rm -rf "$tmp"; mkdir -p "$tmp"
    for tool in "$REPO_DIR/bin/erofs-utils/extract.erofs" "$(command -v extract.erofs)"; do
        [ -n "$tool" ] && [ -x "$tool" ] || continue
        if "$tool" -i "$img" -x -o "$tmp" >/dev/null 2>&1; then
            # extract.erofs may wrap everything in a folder named after the image
            if [ "$(ls -A "$tmp" | wc -l)" = "1" ] && [ -d "$tmp/$base" ]; then
                cp -a "$tmp/$base"/. "$dest"/
            else
                cp -a "$tmp"/. "$dest"/
            fi
            ok=1; break
        fi
        rm -rf "$tmp"; mkdir -p "$tmp"
    done
    if [ $ok -eq 0 ] && command -v fsck.erofs >/dev/null 2>&1; then
        fsck.erofs --extract="$tmp" "$img" >/dev/null 2>&1 && cp -a "$tmp"/. "$dest"/ && ok=1
    fi
    rm -rf "$tmp"
    [ $ok -eq 1 ]
}

extract_tree() { # img type dest
    local img="$1" t="$2" dest="$3"
    rm -rf "$dest"; mkdir -p "$dest"
    if mount_fs "$t" "$img"; then
        copy_tree "$MNT" "$dest"
        local rc=$?
        umount "$MNT" 2>/dev/null || umount -l "$MNT" 2>/dev/null
        return $rc
    fi
    echo "    kernel mount of $t not possible here, using userspace extraction (SELinux labels not kept)"
    case "$t" in
        ext4)
            debugfs -R "rdump / $dest" "$img" >/dev/null 2>&1
            [ -n "$(ls -A "$dest")" ]
            ;;
        erofs) erofs_userspace_extract "$img" "$dest" ;;
        *)     echo "    no way to read $t on this runner"; return 1 ;;
    esac
}

pack_erofs() { # tree img
    local tree="$1" img="$2" tool zopt=()
    case "$EROFS_COMPRESS" in
        lz4)   zopt=(-zlz4) ;;
        lz4hc) zopt=(-zlz4hc) ;;
    esac
    for tool in "$REPO_DIR/bin/erofs-utils/mkfs.erofs" "$(command -v mkfs.erofs)"; do
        [ -n "$tool" ] && [ -x "$tool" ] || continue
        rm -f "$img"
        if "$tool" "${zopt[@]}" "$img" "$tree" >"$WORK_ROOT/mkfs.log" 2>&1; then return 0; fi
        echo "    $(basename "$tool") failed:"; tail -n 5 "$WORK_ROOT/mkfs.log" | sed 's/^/      /'
    done
    rm -f "$img"; return 1
}

pack_ext4() { # tree img label
    local tree="$1" img="$2" label="${3:0:16}" used_mb size_mb attempt
    used_mb=$(du -sm "$tree" | cut -f1)
    size_mb=$(( used_mb * 110 / 100 + 128 ))
    for attempt in 1 2 3; do
        rm -f "$img"; truncate -s "${size_mb}M" "$img"
        if mke2fs -q -t ext4 -b 4096 -m 0 -L "$label" -O ^has_journal -E root_owner=0:0 -d "$tree" "$img" \
                >"$WORK_ROOT/mkfs.log" 2>&1; then
            # shrink to the minimum so you don't download empty space
            e2fsck -fy "$img" >/dev/null 2>&1
            resize2fs -M "$img" >/dev/null 2>&1
            return 0
        fi
        echo "    mke2fs attempt $attempt failed, growing image..."; tail -n 3 "$WORK_ROOT/mkfs.log" | sed 's/^/      /'
        size_mb=$(( size_mb * 115 / 100 + 64 ))
    done
    rm -f "$img"; return 1
}

pack_tree() { # tree img target label
    case "$3" in
        erofs) pack_erofs "$1" "$2" ;;
        ext4)  pack_ext4 "$1" "$2" "$4" ;;
        *)     return 1 ;;
    esac
}

# ── Inspect every image in the stage dir ────────────────────────────────────
shopt -s nullglob
declare -A TYPE PART TARGET DEB
NAMES=(); FAILED=(); DONE=()

echo "Output filesystem : $OUTPUT_FS$([ "$OUTPUT_FS" = erofs ] && echo " (compression: $EROFS_COMPRESS)")"
echo "Debloat           : $DEBLOAT_ON$([ "$DEBLOAT_ON" = true ] && echo " ($DEBLOAT_FILE)")"
echo ""

for f in "$STAGE"/*.img; do
    name=$(basename "$f"); part=$(part_of "$name")
    is_fs_part "$part" || continue
    t=$(fs_type "$f")
    if [ "$t" = "sparse" ]; then
        echo "  $name: sparse → raw"
        if simg2img "$f" "$f.raw" 2>/dev/null; then mv -f "$f.raw" "$f"; t=$(fs_type "$f")
        else rm -f "$f.raw"; warn "$name: could not un-sparse, left untouched"; continue; fi
    fi
    if [ "$t" = "unknown" ]; then echo "  $name: unknown filesystem, left untouched"; continue; fi

    if [ "$OUTPUT_FS" = "original" ]; then
        tgt="$t"; [ "$t" = "f2fs" ] && tgt="erofs"   # f2fs cannot be rebuilt here
    else
        tgt="$OUTPUT_FS"
    fi
    deb=false
    if [ "$DEBLOAT_ON" = true ] && is_debloat_part "$part"; then deb=true; fi
    if [ "$deb" = false ] && [ "$t" = "$tgt" ]; then echo "  $name: already $t, kept as is"; continue; fi

    NAMES+=("$name"); TYPE[$name]="$t"; PART[$name]="$part"; TARGET[$name]="$tgt"; DEB[$name]="$deb"
    echo "  $name: $t → $tgt$([ "$deb" = true ] && echo " + debloat")"
done
echo ""

if [ ${#NAMES[@]} -eq 0 ]; then echo "Nothing to convert."; exit 0; fi

repack_one() { # name
    local n="$1" p="${PART[$n]}" out="$WORK_ROOT/out/$n" before after
    echo "  📦 packing $n → ${TARGET[$n]}"
    if pack_tree "$TREE_DIR/$p" "$out" "${TARGET[$n]}" "$p"; then
        before=$(stat -c%s "$STAGE/$n"); after=$(stat -c%s "$out")
        mv -f "$out" "$STAGE/$n"
        DONE+=("$n")
        echo "    ✅ $n: $(numfmt --to=iec "$before") → $(numfmt --to=iec "$after")"
    else
        FAILED+=("$n"); rm -f "$out"
        echo "    ❌ packing $n failed"
    fi
    rm -rf "${TREE_DIR:?}/$p"
}

# ── Phase 1: debloat partitions (all extracted together, like UN1CA's WORK_DIR) ─
EXTRACTED=()
for n in "${NAMES[@]}"; do
    [ "${DEB[$n]}" = "true" ] || continue
    echo "  ⏳ extracting $n (${TYPE[$n]})"
    if extract_tree "$STAGE/$n" "${TYPE[$n]}" "$TREE_DIR/${PART[$n]}"; then
        EXTRACTED+=("$n")
    else
        FAILED+=("$n"); rm -rf "${TREE_DIR:?}/${PART[$n]}"
        echo "    ❌ could not extract $n"
    fi
done

if [ ${#EXTRACTED[@]} -gt 0 ]; then
    echo ""; echo "  🧹 Running debloat file..."
    DEBLOAT_LOAD "$DEBLOAT_PATH" "$TREE_DIR" || exit 1
    for n in "${EXTRACTED[@]}"; do
        echo "  ── ${PART[$n]}"
        DEBLOAT_APPLY "${PART[$n]}"
    done
    echo ""
    for n in "${EXTRACTED[@]}"; do repack_one "$n"; done
fi

# ── Phase 2: plain conversions (one at a time to save disk) ─────────────────
for n in "${NAMES[@]}"; do
    [ "${DEB[$n]}" = "false" ] || continue
    echo "  ⏳ extracting $n (${TYPE[$n]})"
    if extract_tree "$STAGE/$n" "${TYPE[$n]}" "$TREE_DIR/${PART[$n]}"; then
        repack_one "$n"
    else
        FAILED+=("$n"); rm -rf "${TREE_DIR:?}/${PART[$n]}"
        echo "    ❌ could not extract $n"
    fi
done

echo ""
echo "Converted: ${DONE[*]:-none}"
if [ ${#FAILED[@]} -gt 0 ]; then
    warn "Kept ORIGINAL (unconverted) image for: ${FAILED[*]}"
fi
exit 0
