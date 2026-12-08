#!/usr/bin/env bash
# Package the Swift server for a release asset, with nothing of the build machine in it
# (SecondMouseAU/OCCTMCP#328). macOS only.
#
# A linked occtmcp-server records the path of every object file in its symbol table, and `tar`
# records the account name as the owner of every entry. This strips the first and neutralises the
# second, then reads back the bytes that will ship and writes nothing if any build path is left.
#
# Usage:
#   scripts/package-server.sh --version X.Y.Z [--from DIR] [--out DIR]
#
#   --version X.Y.Z   names the asset occtmcp-server-vX.Y.Z-macos-arm64.tar.gz
#   --from DIR        the build directory (default: .build/release)
#   --out DIR         where the tarball and its .sha256 go (default: .build/package)

set -euo pipefail
export LC_ALL=C

binary_name="occtmcp-server"
bundle_name="OCCTSwiftViewport_OCCTSwiftViewport.bundle"
from=".build/release"
out=".build/package"
version=""

fail() {
    echo "package-server: $*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            [ $# -ge 2 ] || fail "--version needs a value"
            version="$2"
            shift 2
            ;;
        --from)
            [ $# -ge 2 ] || fail "--from needs a directory"
            from="$2"
            shift 2
            ;;
        --out)
            [ $# -ge 2 ] || fail "--out needs a directory"
            out="$2"
            shift 2
            ;;
        -h | --help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) fail "unknown argument: $1 (see --help)" ;;
    esac
done

[ -n "${version}" ] || fail "--version is required"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] ||
    fail "--version '${version}' is not X.Y.Z (no leading v)"
[ -x "${from}/${binary_name}" ] ||
    fail "no executable ${binary_name} in ${from}; run: swift build -c release"
[ -d "${from}/${bundle_name}" ] ||
    fail "no ${bundle_name} in ${from}; it is built beside the binary"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(dirname "${script_dir}")"
from_real="$(cd "${from}" && pwd -P)"
# The checkout that was built, which need not be the one this script is in.
built_root="${from_real%%/.build/*}"

archs="$(lipo -archs "${from}/${binary_name}")"
[ "${archs}" = "arm64" ] || fail "the asset is named arm64 but the binary is: ${archs}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

name="${binary_name}-v${version}-macos-arm64"
stage="${work}/${name}"
mkdir "${stage}"
cp "${from}/${binary_name}" "${stage}/${binary_name}"
cp -R "${from}/${bundle_name}" "${stage}/${bundle_name}"

# Stripping invalidates the linker's signature, so sign again (ad hoc).
strip -S "${stage}/${binary_name}"
codesign --force --sign - "${stage}/${binary_name}"
codesign --verify --strict "${stage}/${binary_name}"

COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata \
    --uid 0 --gid 0 --uname root --gname wheel \
    -czf "${work}/${name}.tar.gz" -C "${work}" "${name}"

# Check the bytes that ship: the decompressed archive holds every file and every entry header.
gzip -dc "${work}/${name}.tar.gz" >"${work}/payload.tar"
"${script_dir}/check-binary-paths.sh" --root "${repo_root}" --root "${built_root}" --root "${from_real}" "${work}/payload.tar" ||
    fail "the packaged files hold a build path, so nothing was written"
owners="$(tar -tvzf "${work}/${name}.tar.gz" | awk '{print $3 ":" $4}' | sort -u)"
[ "${owners}" = "root:wheel" ] || fail "tar entries are owned by: ${owners}"

mkdir -p "${out}"
mv -f "${work}/${name}.tar.gz" "${out}/${name}.tar.gz"
(cd "${out}" && shasum -a 256 "${name}.tar.gz" >"${name}.tar.gz.sha256")

echo "Packaged ${out}/${name}.tar.gz"
cat "${out}/${name}.tar.gz.sha256"
