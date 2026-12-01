#!/usr/bin/env bash
# Install the Swift server and the shader bundle it needs beside it (SecondMouseAU/OCCTMCP#311).
#
# occtmcp-server renders through OCCTSwiftViewport, which reads its shaders from
# OCCTSwiftViewport_OCCTSwiftViewport.bundle. SwiftPM puts that bundle next to the binary in the
# build directory and the binary looks for it in its own directory, so a binary copied alone
# cannot render. This copies both.
#
# Each is copied to a temporary name in the destination and renamed into place. Copying over a
# running binary would invalidate its code signature, and macOS then kills every later launch.
# The bundle goes in first: a new bundle under the old binary is harmless, a new binary without
# its bundle is not.
#
# Usage:
#   scripts/install-server.sh [--from DIR] [--prefix DIR]
#
#   --from DIR     the build directory (default: .build/release, after `swift build -c release`)
#   --prefix DIR   where to install (default: $HOME/.local/bin)

set -euo pipefail

binary_name="occtmcp-server"
bundle_name="OCCTSwiftViewport_OCCTSwiftViewport.bundle"
from=".build/release"
prefix="${HOME}/.local/bin"

fail() {
    echo "install-server: $*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --from)
            [ $# -ge 2 ] || fail "--from needs a directory"
            from="$2"
            shift 2
            ;;
        --prefix)
            [ $# -ge 2 ] || fail "--prefix needs a directory"
            prefix="$2"
            shift 2
            ;;
        -h | --help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            fail "unknown argument: $1 (see --help)"
            ;;
    esac
done

[ -x "${from}/${binary_name}" ] ||
    fail "no executable ${binary_name} in ${from}; run: swift build -c release"
[ -d "${from}/${bundle_name}" ] ||
    fail "no ${bundle_name} in ${from}; it is built beside the binary, so rebuild with: swift build -c release"

mkdir -p "${prefix}"

stamp="$$"
new_binary="${prefix}/.${binary_name}.new.${stamp}"
new_bundle="${prefix}/.${bundle_name}.new.${stamp}"
old_bundle="${prefix}/.${bundle_name}.old.${stamp}"
cleanup() {
    rm -rf "${new_binary}" "${new_bundle}"
    if [ -e "${old_bundle}" ]; then
        if [ -e "${prefix}/${bundle_name}" ]; then
            rm -rf "${old_bundle}"
        else
            mv "${old_bundle}" "${prefix}/${bundle_name}"
        fi
    fi
}
trap cleanup EXIT

cp "${from}/${binary_name}" "${new_binary}"
cp -R "${from}/${bundle_name}" "${new_bundle}"

if [ -e "${prefix}/${bundle_name}" ]; then
    mv "${prefix}/${bundle_name}" "${old_bundle}"
fi
mv "${new_bundle}" "${prefix}/${bundle_name}"
mv -f "${new_binary}" "${prefix}/${binary_name}"

echo "Installed ${binary_name} and ${bundle_name} in ${prefix}"
