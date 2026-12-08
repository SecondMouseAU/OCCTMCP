#!/usr/bin/env bash
# Fail if something about to be published holds a path from the machine that built it
# (SecondMouseAU/OCCTMCP#328).
#
# Usage:
#   scripts/check-binary-paths.sh [--root DIR]... PATH...
#
#   PATH         a file, or a directory whose files are all read
#   --root DIR   another directory that must not appear, such as a checkout outside a home
#
# It searches raw bytes for /Users/, /home/, $HOME and every --root. It does not use `strings`,
# which skips a Mach-O symbol table: the v1.39.0 asset showed 50 matches that way and held 1,567.
# A compressed file is refused, because its bytes cannot be read here.
#
# Exit 0 clean, 1 on a match, 2 on a usage error or when no file was read.

set -euo pipefail
export LC_ALL=C

usage_error() {
    echo "check-binary-paths: $*" >&2
    exit 2
}

patterns=(-e /Users/ -e /home/)
paths=()
while [ $# -gt 0 ]; do
    case "$1" in
        --root)
            [ $# -ge 2 ] || usage_error "--root needs a directory"
            # An empty or bare-slash root would match every file.
            case "$2" in
                "" | /) usage_error "--root '$2' would match everything" ;;
            esac
            patterns+=(-e "$2")
            shift 2
            ;;
        -h | --help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        -*) usage_error "unknown argument: $1 (see --help)" ;;
        *)
            paths+=("$1")
            shift
            ;;
    esac
done
[ ${#paths[@]} -gt 0 ] || usage_error "no PATH given (see --help)"
case "${HOME:-/}" in
    /) ;;
    *) patterns+=(-e "${HOME}") ;;
esac

scanned=0
leaking=0
for path in "${paths[@]}"; do
    [ -e "${path}" ] || usage_error "no such file or directory: ${path}"
    while IFS= read -r -d '' file; do
        case "${file}" in
            *.zip | *.gz | *.tgz | *.bz2 | *.xz)
                usage_error "${file} is compressed; extract it first"
                ;;
        esac
        scanned=$((scanned + 1))
        matches=$({ grep -a -o -F "${patterns[@]}" "${file}" || true; } | wc -l | tr -d ' ')
        if [ "${matches}" -gt 0 ]; then
            leaking=$((leaking + 1))
            echo "check-binary-paths: ${file} holds ${matches} build-path match(es)" >&2
        fi
    done < <(find "${path}" -type f -print0)
done

[ "${scanned}" -gt 0 ] || usage_error "no file under the given paths, so nothing was checked"
if [ "${leaking}" -gt 0 ]; then
    echo "check-binary-paths: ${leaking} of ${scanned} file(s) carry a build path" >&2
    exit 1
fi
echo "check-binary-paths: no build path in ${scanned} file(s)"
