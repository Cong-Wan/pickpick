#!/bin/sh
# version: 1.0
# author: wilbur
# decription: Build both shared schemes with the same arm64 bridge settings.
set -eu
configuration=${1:-Release}
case "$configuration" in Debug|Release) ;; *) echo 'Usage: build.sh [Debug|Release]' >&2; exit 2 ;; esac
repoRoot=$(cd "$(dirname "$0")/../.." && pwd -P)
sh "$repoRoot/scripts/macOS/bootstrap.sh" --offline
linkDir=${PICKPICK_LINK_DIR:-"$repoRoot/.build/macOS/arm64"}
case "$linkDir" in /*) ;; *) linkDir="$repoRoot/$linkDir" ;; esac
commit=$(git -C "$repoRoot" rev-parse --short HEAD 2>/dev/null || echo local)
logs="$repoRoot/.build/logs/macOS/$commit"
mkdir -p "$logs"
for scheme in pickpick appFlowCheck; do
    log="$logs/$scheme-$configuration.log"
    if ! xcodebuild -project "$repoRoot/apps/macOS/pickpick.xcodeproj" -scheme "$scheme" \
        -configuration "$configuration" -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$linkDir/$configuration/derivedData" \
        PICKPICK_CORE_ROOT="${PICKPICK_CORE_ROOT:-$repoRoot/core/similarityCore}" \
        PICKPICK_OPENCV_DIR="${PICKPICK_OPENCV_DIR:-$repoRoot/third_party/macOS/opencv}" \
        PICKPICK_LINK_DIR="$linkDir" CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}" build > "$log" 2>&1; then
        tail -n 80 "$log" >&2
        exit 1
    fi
    echo "Built $scheme ($log)"
done
