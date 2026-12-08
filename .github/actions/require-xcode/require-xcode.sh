#!/usr/bin/env bash
# Make sure a job compiles with at least the toolchain OCCTMCP needs (SecondMouseAU/OCCTMCP#334):
# a release build from an older one gives a server that crashes.
#
# Usage: require-xcode.sh MIN_XCODE MIN_SWIFT
#
# If the selected Xcode is older than MIN_XCODE, it switches the job to the newest installed one that
# is not, through $GITHUB_ENV. It fails if there is none, or if `swift` is still older than
# MIN_SWIFT (a toolchain on PATH or in TOOLCHAINS can override Xcode's).
# APPLICATIONS_DIR (default /Applications) is where it looks.

set -euo pipefail

fail() {
    echo "::error::require-xcode: $*"
    exit 1
}

[ $# -eq 2 ] || fail "expected MIN_XCODE MIN_SWIFT"
min_xcode="$1"
min_swift="$2"
applications="${APPLICATIONS_DIR:-/Applications}"

# at_least VERSION MINIMUM, compared as versions, so 27.10 is newer than 27.2.
at_least() {
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | sed -n 1p)" = "$2" ]
}

xcode_version() {
    xcodebuild -version 2>/dev/null | awk '$1 == "Xcode" { print $2 }'
}

selected="$(xcode_version || true)"
if [ -z "${selected}" ] || ! at_least "${selected}" "${min_xcode}"; then
    best=""
    best_dir=""
    for app in "${applications}"/Xcode*.app; do
        dir="${app}/Contents/Developer"
        [ -d "${dir}" ] || continue
        # Runner images also link a beta under a plain version name, so look where the name leads.
        real="$(cd "${app}" && pwd -P)"
        case "${app##*/} ${real##*/}" in
            *[Bb]eta* | *Release_Candidate*) continue ;;
        esac
        version="$(
            export DEVELOPER_DIR="${dir}"
            xcode_version || true
        )"
        if [ -z "${version}" ] || ! at_least "${version}" "${min_xcode}"; then
            continue
        fi
        if [ -z "${best}" ] || at_least "${version}" "${best}"; then
            best="${version}"
            best_dir="${dir}"
        fi
    done
    [ -n "${best_dir}" ] ||
        fail "Xcode ${min_xcode} or later is needed: ${selected:-none} is selected and no newer one is installed"
    export DEVELOPER_DIR="${best_dir}"
    echo "DEVELOPER_DIR=${best_dir}" >>"${GITHUB_ENV:?GITHUB_ENV is not set}"
    selected="${best}"
fi

swift_output="$(swift --version 2>&1)" || fail "swift --version failed with Xcode ${selected}: ${swift_output}"
swift_version="$(printf '%s\n' "${swift_output}" | sed -n 's/.*Swift version \([0-9][0-9.]*\).*/\1/p' | sed -n 1p)"
[ -n "${swift_version}" ] || fail "could not read swift --version"
at_least "${swift_version}" "${min_swift}" ||
    fail "swift is ${swift_version}, older than ${min_swift}, with Xcode ${selected}; check PATH and TOOLCHAINS"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "swift=${swift_version}" >>"${GITHUB_OUTPUT}"
fi
echo "require-xcode: Xcode ${selected}, Swift ${swift_version}"
