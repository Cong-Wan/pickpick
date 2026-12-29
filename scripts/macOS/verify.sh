#!/bin/sh
# version: 1.0
# author: wilbur
# decription: Verify the app bundle, native checks and an explicit sample directory.
set -eu
configuration=${1:-Release}
case "$configuration" in Debug|Release) ;; *) exit 2 ;; esac
repoRoot=$(cd "$(dirname "$0")/../.." && pwd -P)
linkDir=${PICKPICK_LINK_DIR:-"$repoRoot/.build/macOS/arm64"}
case "$linkDir" in /*) ;; *) linkDir="$repoRoot/$linkDir" ;; esac
buildDir="$linkDir/$configuration"
products="$buildDir/derivedData/Build/Products/$configuration"
app="$products/pickpick.app"
input=${2:-${PICKPICK_CHECK_INPUT:-}}
[ -n "$input" ] && [ -d "$input" ] || { echo 'Supply a read-only fixture directory as argument 2 or PICKPICK_CHECK_INPUT' >&2; exit 2; }
test -s "$buildDir/similarity.rsp"
test -d "$app/Contents/Resources/samples"
xcrun lipo "$app/Contents/MacOS/pickpick" -verify_arch arm64
xcrun otool -L "$app/Contents/MacOS/pickpick"
codesign --verify --strict "$app"
"${PICKPICK_CMAKE:-cmake}" --build "$buildDir" --target clusteringCheck pipelineCheck --parallel
"$buildDir/similarityLinkCheck" --input "$input" --limit 8
"$buildDir/core/clusteringCheck"
"$buildDir/core/pipelineCheck" "$input"
"$products/appFlowCheck" --app "$app" --input "$input" --output "$buildDir/checks-$(uuidgen)"
