#!/bin/sh
# version: 1.0
# author: wilbur
# decription: Verify the arm64 build tools and offline OpenCV installation.
set -eu
case ${1:---offline} in --offline) ;; *) echo 'Usage: bootstrap.sh [--offline]' >&2; exit 2 ;; esac
repoRoot=$(cd "$(dirname "$0")/../.." && pwd -P)
[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo 'Requires Apple Silicon macOS' >&2; exit 1; }
cmakeBin=${PICKPICK_CMAKE:-cmake}
"$cmakeBin" -Dplatform=macOS -P "$repoRoot/scripts/shared/checkLayout.cmake"
xcrun --find clang++
xcodebuild -version
if [ -z "${PICKPICK_OPENCV_DIR:-}" ]; then
    (cd "$repoRoot/third_party/macOS" && shasum -a 256 -c opencv.sha256)
fi
opencvRoot=${PICKPICK_OPENCV_DIR:-"$repoRoot/third_party/macOS/opencv"}
test -f "$opencvRoot/lib/cmake/opencv4/OpenCVConfig.cmake"
test -x "$repoRoot/apps/macOS/pickpickApp/bridge/buildCore.sh"
xcodebuild -list -project "$repoRoot/apps/macOS/pickpick.xcodeproj"
