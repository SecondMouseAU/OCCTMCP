#!/usr/bin/env bash
# Decide what release-asset.yml builds and where it may put it (SecondMouseAU/OCCTMCP#328).
#
# Usage: scripts/plan-release-asset.sh EVENT PUBLISHED_TAG REF ATTACH_TO
#
# Prints ref=, tag= and release= lines for $GITHUB_OUTPUT.
#
# A release named after a version gets only what its own tag builds, and the server must report that
# version. Any other release name is a rehearsal, which the uploading job allows for a draft only.

set -euo pipefail

fail() {
    echo "plan-release-asset: $*" >&2
    exit 1
}

[ $# -eq 4 ] || fail "expected EVENT PUBLISHED_TAG REF ATTACH_TO"
event="$1"
published="$2"
ref="$3"
release="$4"
version_tag='^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$'

if [ "${event}" = release ]; then
    [[ "${published}" =~ ${version_tag} ]] || fail "published release '${published}' is not vX.Y.Z"
    ref="${published}"
    release="${published}"
fi
[ -n "${ref}" ] || fail "nothing to build: no ref"
# Each value becomes one line of $GITHUB_OUTPUT.
[[ "${ref}${release}" =~ [[:space:]] ]] && fail "a ref or release name has white space in it"

if [[ "${release}" =~ ${version_tag} ]] && [ "${ref}" != "${release}" ]; then
    fail "release ${release} gets only what its own tag builds, not ${ref}"
fi
tag=""
if [[ "${ref}" =~ ${version_tag} ]]; then
    tag="${ref}"
    ref="refs/tags/${ref}"
fi
printf 'ref=%s\ntag=%s\nrelease=%s\n' "${ref}" "${tag}" "${release}"
