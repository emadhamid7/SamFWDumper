#!/bin/bash
# =============================================================================
# SamFWDumper add-on: standalone runner for UN1CA-style debloat files.
# Part of SamFWDumper (see LICENSE). Sourced by scripts/convert.sh.
#
# A UN1CA debloat.sh only fills <PARTITION>_DEBLOAT variables and calls a few
# UN1CA helper functions. This file provides those helpers so the SAME file can
# be used here unchanged.
#
# Layout expected under $WORK_DIR (each folder = root of that partition image):
#   $WORK_DIR/system      -> contains system/ (system-as-root), dpolicy_system, ...
#   $WORK_DIR/product     -> app/, priv-app/, overlay/ ...
#   $WORK_DIR/system_ext  -> framework/ ...
#   $WORK_DIR/vendor      -> etc/, bin/ ...
# =============================================================================

_prop_file() {
    case "$1" in
        system) echo "$WORK_DIR/system/system/build.prop" ;;
        vendor) echo "$WORK_DIR/vendor/build.prop" ;;
        *)      echo "$WORK_DIR/$1/etc/build.prop" ;;
    esac
}

_ff_file() { echo "$WORK_DIR/system/system/etc/floating_feature.xml"; }

# GET_PROP <partition> <prop>
GET_PROP() {
    local file; file=$(_prop_file "$1")
    [ -f "$file" ] || return 0
    awk -F= -v p="$2" '$1 == p { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

# SET_PROP <partition> <prop> <value|--delete>
SET_PROP() {
    local file tmp; file=$(_prop_file "$1")
    [ -f "$file" ] || return 0
    tmp=$(mktemp)
    if [ "$3" = "--delete" ]; then
        awk -F= -v p="$2" '$1 != p' "$file" > "$tmp"
    else
        awk -F= -v p="$2" -v v="$3" \
            '$1 == p { print p "=" v; d = 1; next } { print } END { if (!d) print p "=" v }' \
            "$file" > "$tmp"
    fi
    cat "$tmp" > "$file"; rm -f "$tmp"
}

# GET_FLOATING_FEATURE_CONFIG <NAME>
GET_FLOATING_FEATURE_CONFIG() {
    local file; file=$(_ff_file)
    [ -f "$file" ] || return 0
    sed -n "s|.*<$1>\(.*\)</$1>.*|\1|p" "$file" | head -n 1
}

# SET_FLOATING_FEATURE_CONFIG <NAME> <value|--delete>
SET_FLOATING_FEATURE_CONFIG() {
    local file name="$1" value="$2"; file=$(_ff_file)
    [ -f "$file" ] || return 0
    if [ "$value" = "--delete" ]; then
        sed -i "/<$name>.*<\/$name>/d" "$file"
    elif grep -q "<$name>" "$file"; then
        sed -i "s|<$name>.*</$name>|<$name>$value</$name>|" "$file"
    else
        sed -i "s|</SecFloatingFeatureSet>|    <$name>$value</$name>\n</SecFloatingFeatureSet>|" "$file"
    fi
}

# DELETE_FROM_WORK_DIR <partition> <path>
DELETE_FROM_WORK_DIR() {
    case "$2" in /*|*..*) return 0 ;; esac
    rm -rf "${WORK_DIR:?}/$1/$2"
}

# ADD_TO_WORK_DIR pulls a file from another firmware in the UN1CA cache.
# That cache does not exist here, so it is skipped.
ADD_TO_WORK_DIR() {
    echo "    [skip] ADD_TO_WORK_DIR ${3:-$*} (needs UN1CA firmware cache)"
}

# Any other UN1CA-only function (LOG, ABORT, ...) is skipped instead of crashing.
command_not_found_handle() {
    echo "    [skip] unsupported UN1CA function: $1" >&2
    return 0
}

# DEBLOAT_CHECK <file>  -> existence + syntax check only
DEBLOAT_CHECK() {
    [ -f "$1" ] || { echo "❌ Debloat file not found: $1"; return 1; }
    bash -n "$1" || { echo "❌ Syntax error in debloat file: $1"; return 1; }
}

# DEBLOAT_LOAD <file> <work_dir>  -> sources the file (fills *_DEBLOAT vars)
DEBLOAT_LOAD() {
    DEBLOAT_CHECK "$1" || return 1
    WORK_DIR="$2"; export WORK_DIR
    SYSTEM_DEBLOAT="" ; VENDOR_DEBLOAT="" ; PRODUCT_DEBLOAT="" ; SYSTEM_EXT_DEBLOAT=""
    ODM_DEBLOAT="" ; VENDOR_DLKM_DEBLOAT="" ; SYSTEM_DLKM_DEBLOAT="" ; ODM_DLKM_DEBLOAT=""
    # "integer expression expected" = a TARGET_* / floating feature was empty; harmless
    # shellcheck disable=SC1090
    source "$1" 2> >(grep -v 'integer expression expected' >&2)
    wait 2>/dev/null
    return 0
}

# DEBLOAT_APPLY <partition>  -> deletes every entry of <PARTITION>_DEBLOAT
DEBLOAT_APPLY() {
    local part="$1" var entry root removed=0 missing=0
    var="${part^^}_DEBLOAT"
    root="$WORK_DIR/$part"
    [ -d "$root" ] || return 0
    while IFS= read -r entry; do
        entry="${entry#"${entry%%[![:space:]]*}"}"   # trim leading space
        entry="${entry%"${entry##*[![:space:]]}"}"   # trim trailing space
        [ -z "$entry" ] && continue
        case "$entry" in
            /*|*..*) echo "    ⚠️ skipped unsafe entry: $entry"; continue ;;
        esac
        if [ -e "$root/$entry" ] || [ -L "$root/$entry" ]; then
            rm -rf "${root:?}/$entry"
            removed=$((removed + 1))
            echo "    - $entry"
        else
            missing=$((missing + 1))
            echo "    ? not found: $entry"
        fi
    done <<< "${!var}"
    echo "    ✅ $part: removed $removed, not found $missing"
}
