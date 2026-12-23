#!/usr/bin/env bash
# collect_aosp_jars.sh - collect Soong jar artifacts for cross-project fallback
#
# The destination mirrors the Soong intermediates layout WITHOUT the leading
# "out/" component: <fallback_dir>/soong/.intermediates/<module>/<variant>/<tag>/<jar>.
# That layout is consumed directly by lua/aosp-nav/java/fallback_jars.lua via
# core/scanner.lua scan_base().
#
# Filtering rules (aligned with lua/aosp-nav/defaults.lua and core/scanner.lua):
#   variant : android_common preferred, android_common_apexNN fallback;
#             host/product variants excluded
#   buckets : javac/kotlinc = own-source artifacts, always kept (mixed
#             Java/Kotlin modules keep both); combined/turbine* = fallback
#             bucket, one per module only when the module has no own artifact
#   norm    : <name>.impl stripped to <name> for dedup
#   exclude : */repackaged-jarjar/*, */jarjar/*, development/, module names
#             with stubs/-stub/-headers, R/lint/dex/srcjars/kapt/jrt-fs jars
#   pre-jarjar: a <base>-pre-jarjar artifact is kept only when <base> has none
#
# Usage:
#   $0 [AOSP_ROOT] [FALLBACK_DIR]
#
# The destination is replaced atomically: jars are written into a staging
# directory, manifest.json is written there last, and only then is the live
# destination swapped. A failure leaves the previous destination untouched.

set -euo pipefail

SOONG_EXCLUDE_JARS='(R\.jar$|stubs\.jar$|lint\.jar$|dex\.jar$|srcjars[0-9]+\.jar$|kapt-.*\.jar$|jrt-fs\.jar$)'
SOONG_OWN_TAGS=("javac" "kotlinc")
SOONG_TAG_PRIORITY=("combined" "turbine-combined" "turbine")

count=0
total_soong=0
total_skip=0
total_miss=0
DEST_DIR=""
STAGE_DIR=""
BACKUP_DIR=""
SWAPPED=0

cleanup() {
  if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR"
  fi
  if [ "$SWAPPED" -eq 1 ] && [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
    rm -rf "$BACKUP_DIR"
  fi
}
trap cleanup EXIT

fb_rank() {
  local i=1 t
  for t in "${SOONG_TAG_PRIORITY[@]}"; do
    if [ "$t" = "$1" ]; then
      echo "$i"
      return 0
    fi
    i=$((i + 1))
  done
  echo $(( ${#SOONG_TAG_PRIORITY[@]} + 1 ))
}

is_own_tag() {
  local t
  for t in "${SOONG_OWN_TAGS[@]}"; do
    [ "$t" = "$1" ] && return 0
  done
  return 1
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# $1 = absolute jar path, $2 = dest-relative path
emit_jar() {
  local target="$STAGE_DIR/$2"
  mkdir -p "$(dirname "$target")"
  cp -f "$1" "$target"
  count=$((count + 1))
  total_soong=$((total_soong + 1))
  if [ "$count" -le 50 ] || [ $((count % 200)) -eq 0 ]; then
    printf '  [%d] %s\n' "$count" "$2"
  fi
}

# stdin: absolute jar paths under intermediates; $1 = intermediates base dir
# own/fallback two-bucket dedup, then write out (dest mirrors source layout)
soong_scan_stdin() {
  local base="$1"
  local -A OWN_RANK=() OWN_PATH=() OWN_DEST=() FB_RANK=() FB_PATH=() FB_DEST=() OWN_MODS=()
  local -A PREJARJAR_PATH=() PREJARJAR_DEST=() PREJARJAR_MOD=()
  local abs rel c mod typ key rank vr
  local parts=()
  local n j

  while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    case "$abs" in */repackaged-jarjar/*|*/jarjar/*) continue ;; esac
    case "$abs" in "$base"/*) rel="${abs#"$base"/}" ;; *) continue ;; esac
    case "$rel" in development/*) continue ;; esac

    c="${abs##*/}"
    if echo "$c" | grep -qE "$SOONG_EXCLUDE_JARS"; then
      total_skip=$((total_skip + 1))
      continue
    fi

    IFS='/' read -ra parts <<< "$rel"
    n=${#parts[@]}
    j=$((n - 2))
    vr=""
    while [ "$j" -ge 0 ]; do
      c=${parts[$j]}
      if [ "$c" = "android_common" ]; then
        vr=0
        break
      fi
      case "$c" in
        android_common_apex*) vr=1; break ;;
      esac
      j=$((j - 1))
    done
    if [ -z "$vr" ] || [ "$j" -lt 2 ]; then
      total_skip=$((total_skip + 1))
      continue
    fi

    mod=${parts[$((j - 1))]}
    mod=${mod%.impl}
    case "$mod" in
      *stubs*|*-stub|*-headers*)
        total_skip=$((total_skip + 1))
        continue
        ;;
    esac

    if [ "$j" -lt $((n - 2)) ]; then
      typ=${parts[$((j + 1))]}
    else
      typ=""
    fi

    if [ ! -f "$abs" ]; then
      total_miss=$((total_miss + 1))
      continue
    fi

    case "$mod" in
      *-pre-jarjar)
        local bmod=${mod%-pre-jarjar}
        PREJARJAR_PATH[$mod]="$abs"
        PREJARJAR_DEST[$mod]="soong/.intermediates/$rel"
        PREJARJAR_MOD[$mod]=$bmod
        continue
        ;;
    esac

    if is_own_tag "$typ"; then
      key="$mod|$typ"
      rank=$((vr * 100))
      if [ -z "${OWN_RANK[$key]:-}" ] || [ "$rank" -lt "${OWN_RANK[$key]}" ]; then
        OWN_RANK[$key]=$rank
        OWN_PATH[$key]=$abs
        OWN_DEST[$key]="soong/.intermediates/$rel"
        OWN_MODS[$mod]=1
      fi
    else
      rank=$((vr * 100 + $(fb_rank "$typ")))
      if [ -z "${FB_RANK[$mod]:-}" ] || [ "$rank" -lt "${FB_RANK[$mod]}" ]; then
        FB_RANK[$mod]=$rank
        FB_PATH[$mod]=$abs
        FB_DEST[$mod]="soong/.intermediates/$rel"
      fi
    fi
  done

  if [ ${#OWN_PATH[@]} -gt 0 ]; then
    local k
    for k in "${!OWN_PATH[@]}"; do
      emit_jar "${OWN_PATH[$k]}" "${OWN_DEST[$k]}"
    done
  fi
  if [ ${#FB_PATH[@]} -gt 0 ]; then
    local m
    for m in "${!FB_PATH[@]}"; do
      [ -n "${OWN_MODS[$m]:-}" ] || emit_jar "${FB_PATH[$m]}" "${FB_DEST[$m]}"
    done
  fi

  local pm pmod
  for pm in "${!PREJARJAR_PATH[@]}"; do
    pmod=${PREJARJAR_MOD[$pm]}
    if [ -z "${OWN_RANK[${pmod}|javac]:-}" ] && [ -z "${OWN_RANK[${pmod}|kotlinc]:-}" ] \
       && [ -z "${FB_RANK[$pmod]:-}" ]; then
      emit_jar "${PREJARJAR_PATH[$pm]}" "${PREJARJAR_DEST[$pm]}"
    fi
  done
}

AOSP_ROOT="${1:-}"
FALLBACK_DIR="${2:-}"
if [ -z "$AOSP_ROOT" ] || [ -z "$FALLBACK_DIR" ]; then
  echo "usage: $0 <aosp_root> <fallback_dir>" >&2
  exit 2
fi
[ -d "$AOSP_ROOT" ] || { echo "ERROR: AOSP root not found: $AOSP_ROOT" >&2; exit 1; }
[ -d "$AOSP_ROOT/out" ] || { echo "ERROR: no out/ under: $AOSP_ROOT" >&2; exit 1; }

SOONG_DIR="$AOSP_ROOT/out/soong/.intermediates"
[ -d "$SOONG_DIR" ] || { echo "ERROR: no soong intermediates under: $AOSP_ROOT" >&2; exit 1; }

PARENT="$(dirname "$FALLBACK_DIR")"
mkdir -p "$PARENT"

# Simple non-blocking lock so two editors cannot swap the same destination.
LOCK_FILE="$PARENT/.aosp-nav-collect.lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    echo "ERROR: another jar collection is in progress for $FALLBACK_DIR" >&2
    exit 3
  fi
fi

STAGE_DIR="$(mktemp -d "$PARENT/.aosp-nav-stage.XXXXXX")"
BACKUP_DIR="$PARENT/.aosp-nav-prev.$$"

echo "=== AOSP jar collect ==="
echo "  root : $AOSP_ROOT"
echo "  dest : $FALLBACK_DIR"
echo "  Scanning Soong: $SOONG_DIR"
soong_scan_stdin "$SOONG_DIR" < <(find "$SOONG_DIR" -type f -name '*.jar' 2>/dev/null | sort)

# Stable digest over the sorted (relative path, size) pairs actually written.
DIGEST_INPUT="$STAGE_DIR/.digest-input"
(
  cd "$STAGE_DIR"
  find soong -type f -name '*.jar' 2>/dev/null | LC_ALL=C sort | while IFS= read -r rel; do
    size=$(wc -c < "$rel" | tr -d ' ')
    printf '%s\t%s\n' "$rel" "$size"
  done
) > "$DIGEST_INPUT"
DIGEST="$(sha256sum "$DIGEST_INPUT" | cut -d' ' -f1)"
rm -f "$DIGEST_INPUT"

SOURCE_STAMP=$(stat -c %Y "$AOSP_ROOT/out/soong/build.ninja" 2>/dev/null || echo '')
if [ -z "$SOURCE_STAMP" ]; then
  SOURCE_STAMP_JSON='null'
else
  SOURCE_STAMP_JSON="$SOURCE_STAMP"
fi

cat > "$STAGE_DIR/manifest.json" <<EOF
{
  "version": 1,
  "generated_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "count": $count,
  "digest": "$DIGEST",
  "source_root": "$(json_escape "$AOSP_ROOT")",
  "source_stamp": $SOURCE_STAMP_JSON
}
EOF

# Publish only after every jar and manifest.json are complete. If the
# final move fails, restore the previous destination before exiting.
if [ -e "$FALLBACK_DIR" ] || [ -L "$FALLBACK_DIR" ]; then
  mv "$FALLBACK_DIR" "$BACKUP_DIR"
fi
if mv "$STAGE_DIR" "$FALLBACK_DIR"; then
  STAGE_DIR=""
  SWAPPED=1
elif [ -d "$BACKUP_DIR" ]; then
  mv "$BACKUP_DIR" "$FALLBACK_DIR"
  BACKUP_DIR=""
fi

echo ""
echo "=== done ==="
echo "  collected : $count (soong: $total_soong)"
echo "  skipped   : $total_skip"
echo "  missing   : $total_miss"
echo "  digest    : $DIGEST"
echo "  size      : $(du -sh "$FALLBACK_DIR" | cut -f1)"
