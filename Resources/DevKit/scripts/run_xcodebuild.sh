#!/bin/zsh

set -euo pipefail

# Shared xcodebuild wrapper: treats log errors as failures even when xcodebuild exits 0.
LABEL="${XCBUILD_LABEL:-xcodebuild}"
RAW_LOG=$(mktemp -t "flowdown-${LABEL//\//_}.raw.XXXXXX.log")
LOG=$(mktemp -t "flowdown-${LABEL//\//_}.XXXXXX.log")
FILTER_RE='Metal\.xctoolchain/usr/lib/swift/maccatalyst|CoreData: error: Failed to create NSXPCConnection'
ERR_RE='^error:|^[^[:space:]].*:[0-9]+(:[0-9]+)?: error:|^\*\* (BUILD|TEST|ARCHIVE|CLEAN|ANALYZE) FAILED \*\*|^Testing failed:|^Failing tests:'
trap 'rm -f "$RAW_LOG" "$LOG"' EXIT

normalize_log() {
    FILTER_RE="$FILTER_RE" perl -ne 's/\r/\n/g; s/[\x08\x04]//g; next if /$ENV{FILTER_RE}/; print;' "$RAW_LOG" >"$LOG"
}

XC_STATUS=0
xcodebuild "$@" >"$RAW_LOG" 2>&1 || XC_STATUS=$?
normalize_log

if [[ "${XCBUILD_FORCE_PTY:-0}" == "1" ]] || grep -Fq "is not a workspace file" "$LOG"; then
    XC_STATUS=0
    script -q "$RAW_LOG" xcodebuild "$@" >/dev/null 2>&1 || XC_STATUS=$?
    normalize_log
fi

if command -v xcbeautify >/dev/null 2>&1; then
    xcbeautify --disable-colored-output --disable-logging <"$LOG" | grep -Ev "$FILTER_RE" || true
else
    grep -Ev "$FILTER_RE" "$LOG" || true
fi

FOUND_ERRORS=0
if grep -Eq "$ERR_RE" "$LOG"; then
    FOUND_ERRORS=1
fi

if (( XC_STATUS != 0 || FOUND_ERRORS != 0 )); then
    echo "" >&2
    echo "[-] [$LABEL] xcodebuild failed (exit=$XC_STATUS, errors_in_log=$FOUND_ERRORS)" >&2
    if (( FOUND_ERRORS != 0 )); then
        echo "---- first 40 error lines from log ----" >&2
        grep -En "$ERR_RE" "$LOG" | head -40 >&2 || true
        echo "---------------------------------------" >&2
    fi
    exit $(( XC_STATUS != 0 ? XC_STATUS : 1 ))
fi
