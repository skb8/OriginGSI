#!/system/bin/sh

# LOOP_GET_STATUS64 truncates backing filenames. Read the full kernel path.
stage_loops() {
    local record backing name
    for record in /sys/block/loop*/loop/backing_file; do
        { IFS= read -r backing < "$record"; } 2>/dev/null || continue
        case "$backing" in
            $1)
                name=${record#/sys/block/}
                printf '/dev/block/%s\n' "${name%%/*}"
                ;;
        esac
    done
}

# apex_manifest.proto, field 1: length-delimited module name.
# The build tools write it first. Reject an absent or malformed name before
# using the value in a staging or mount path.
apex_module_name() {
    "$BB" unzip -p "$1" apex_manifest.pb 2>/dev/null |
        "$BB" head -c 258 |
        "$BB" od -An -v -tu1 |
        "$BB" awk '
            {
                for (i = 1; i <= NF; i++) {
                    byte[++count] = $i
                }
            }
            END {
                if (count < 3 || byte[1] != 10) exit 1
                pos = 2
                n = byte[pos++]
                if (n >= 128) {
                    if (byte[pos] >= 128) exit 1
                    n = n - 128 + 128 * byte[pos++]
                }
                if (n < 1 || n > 255 || pos + n - 1 > count) exit 1
                for (end = pos + n; pos < end; pos++) name = name sprintf("%c", byte[pos])
                if (name !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) exit 1
                print name
            }'
}

# Choose the member by archive content. Some ordinary APEX files are named
# *_compressed.apex, whereas a CAPEX stores its payload in original_apex.
extract_apex_payload() {
    local src="$1" image="$2" payload="${2}.part" inner="${2}.original.part"
    if "$BB" unzip -p "$src" apex_payload.img > "$payload" 2>/dev/null &&
       [ -s "$payload" ]; then
        mv -f "$payload" "$image"
        return
    fi

    if "$BB" unzip -p "$src" original_apex > "$inner" 2>/dev/null &&
       "$BB" unzip -p "$inner" apex_payload.img > "$payload" 2>/dev/null &&
       [ -s "$payload" ]; then
        rm -f "$inner"
        mv -f "$payload" "$image"
        return
    fi

    rm -f "$payload" "$inner"
    return 1
}
