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
# Exit 0 clean, 1 on a match, 2 on a usage error or when anything given could not be read.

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

list="$(mktemp)"
trap 'rm -f "${list}"' EXIT

scanned=0
leaking=0
for path in "${paths[@]}"; do
    [ -e "${path}" ] || usage_error "no such file or directory: ${path}"
    # -H follows a PATH that is itself a link, such as .build/release.
    find -H "${path}" \( -type f -o -type l \) -print0 >"${list}" ||
        usage_error "could not list all of ${path}, so it was not checked"
    here=0
    while IFS= read -r -d '' file; do
        here=$((here + 1))
        case "${file}" in
            *.zip | *.gz | *.tgz | *.bz2 | *.xz)
                usage_error "${file} is compressed; extract it first"
                ;;
        esac
        status=0
        if [ -L "${file}" ] && [ "${file}" != "${path}" ]; then
            # A link ships as the text of its target, so that text is what to search.
            found="$(readlink "${file}" | grep -o -F "${patterns[@]}")" || status=$?
        else
            found="$(grep -a -o -F "${patterns[@]}" "${file}")" || status=$?
        fi
        # grep exits 0 on a match and 1 without one; anything else means it did not read the file.
        [ "${status}" -le 1 ] || usage_error "could not read ${file}, so it was not checked"
        if [ "${status}" -eq 0 ]; then
            leaking=$((leaking + 1))
            matches="$(printf '%s\n' "${found}" | wc -l | tr -d ' ')"
            echo "check-binary-paths: ${file} holds ${matches} build-path match(es)" >&2
        fi
    done <"${list}"
    [ "${here}" -gt 0 ] || usage_error "no file under ${path}, so nothing there was checked"
    scanned=$((scanned + here))
done

if [ "${leaking}" -gt 0 ]; then
    echo "check-binary-paths: ${leaking} of ${scanned} file(s) carry a build path" >&2
    exit 1
fi
echo "check-binary-paths: no build path in ${scanned} file(s)"
