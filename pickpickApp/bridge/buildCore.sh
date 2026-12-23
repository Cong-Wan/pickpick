#!/bin/sh
# version: 1.0
# author: wilbur
# decription: 构建 similarityCore 静态库、运行链接检查、生成并核对 Xcode 使用的传递链接清单

set -eu

scriptPath=$0
case "$scriptPath" in
    */*) scriptPath=$(cd "$(dirname "$scriptPath")" && pwd -P)/$(basename "$scriptPath") ;;
    *) scriptPath=$(command -v -- "$scriptPath" || printf '%s' "$scriptPath") ;;
esac
bridgeDir=$(cd "$(dirname "$scriptPath")" && pwd -P)
root=$(cd "$bridgeDir/../.." && pwd -P)

configuration=${CONFIGURATION:-Debug}
case "$configuration" in
    Debug | Release) ;;
    *)
        echo "[buildCore] 不支持的配置：$configuration" >&2
        exit 2
        ;;
esac

linkDir=${PICKPICK_LINK_DIR:-"$root/.tmp/appFramework/similarityBuild"}
case "$linkDir" in
    /*) ;;
    *) linkDir="$root/$linkDir" ;;
esac
coreRoot=${PICKPICK_CORE_ROOT:-"$root/similarityCore"}
opencvRoot=${PICKPICK_OPENCV_DIR:-"$root/3rdPart/opencv"}
buildDir="$linkDir/$configuration"
targetName=similarityLinkCheck

# Xcode 构建阶段的 PATH 很短，补齐常见的 cmake 与系统工具位置
PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/CMake.app/Contents/bin:/usr/bin:/bin:/usr/sbin:/sbin${PATH:+:$PATH}"
export PATH
if [ -z "${DEVELOPER_DIR:-}" ]; then
    developerDir=$(/usr/bin/xcode-select -p 2>/dev/null || true)
    if [ -n "$developerDir" ]; then
        DEVELOPER_DIR=$developerDir
        export DEVELOPER_DIR
    fi
fi

cmakeBin=${PICKPICK_CMAKE:-}
if [ -z "$cmakeBin" ]; then
    cmakeBin=$(command -v cmake 2>/dev/null || true)
fi
if [ -z "$cmakeBin" ]; then
    echo "[buildCore] 未找到 cmake，可用 PICKPICK_CMAKE 指定可执行文件路径" >&2
    exit 3
fi

# 两个目标共用同一份静态库与清单，用文件锁串行化，避免同时写入
mkdir -p "$linkDir"
if [ "${PICKPICK_CORE_LOCK_HELD:-0}" != "1" ]; then
    exec /usr/bin/lockf -k -t 900 "$linkDir/.buildCore.lock" /usr/bin/env PICKPICK_CORE_LOCK_HELD=1 /bin/sh "$scriptPath" "$@"
fi

# 工程目录被移动后旧缓存不可复用，改用新的构建目录
if [ -f "$buildDir/CMakeCache.txt" ]; then
    cachedHome=$(sed -n 's/^CMAKE_HOME_DIRECTORY:INTERNAL=//p' "$buildDir/CMakeCache.txt" | head -n 1)
    if [ -n "$cachedHome" ] && [ "$cachedHome" != "$bridgeDir" ]; then
        staleDir="$linkDir/stale-$configuration-$(date +%Y%m%d%H%M%S)"
        mv "$buildDir" "$staleDir"
        echo "[buildCore] 旧构建目录来自 ${cachedHome}，已移至 ${staleDir}"
    fi
fi

mkdir -p "$buildDir/.cmake/api/v1/query"
: > "$buildDir/.cmake/api/v1/query/codemodel-v2"

if ! "$cmakeBin" -S "$bridgeDir" -B "$buildDir" -G 'Unix Makefiles' \
    -DcoreRoot:PATH="$coreRoot" \
    -DCMAKE_BUILD_TYPE="$configuration" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DPICKPICK_OPENCV_DIR:PATH="$opencvRoot" \
    -DOpenCV_DIR:PATH="$opencvRoot/lib/cmake/opencv4" \
    > "$buildDir/similarityConfigure.log" 2>&1; then
    cat "$buildDir/similarityConfigure.log" >&2
    exit 1
fi

if ! "$cmakeBin" --build "$buildDir" --target "$targetName" --parallel --verbose \
    > "$buildDir/similarityBuild.log" 2>&1; then
    tail -n 60 "$buildDir/similarityBuild.log" >&2
    exit 1
fi

if [ -n "${PICKPICK_LINK_CHECK_INPUT:-}" ]; then
    set -- --input "$PICKPICK_LINK_CHECK_INPUT" --limit "${PICKPICK_LINK_CHECK_LIMIT:-8}"
else
    set --
fi
if ! "$buildDir/$targetName" "$@" > "$buildDir/similarityLinkCheck.log" 2>&1; then
    cat "$buildDir/similarityLinkCheck.log" >&2
    exit 1
fi
cat "$buildDir/similarityLinkCheck.log"

cat > "$buildDir/writeSimilarityRsp.cmake" <<'CMAKE'
# version: 1.0
# author: wilbur
# decription: 从 CMake File API 回复生成传递链接清单与归档记录

if(NOT DEFINED buildDir OR NOT DEFINED targetName OR NOT DEFINED rspPath OR NOT DEFINED reportPath)
    message(FATAL_ERROR "需要 buildDir、targetName、rspPath 与 reportPath")
endif()

set(replyDir "${buildDir}/.cmake/api/v1/reply")
file(GLOB indexFiles "${replyDir}/index-*.json")
list(SORT indexFiles)
list(LENGTH indexFiles indexCount)
if(indexCount EQUAL 0)
    message(FATAL_ERROR "缺少 File API 索引：${replyDir}")
endif()
math(EXPR lastIndex "${indexCount} - 1")
list(GET indexFiles ${lastIndex} indexFile)
file(READ "${indexFile}" indexText)
string(JSON codemodelFile GET "${indexText}" reply codemodel-v2 jsonFile)
file(READ "${replyDir}/${codemodelFile}" codemodelText)

string(JSON configurationCount LENGTH "${codemodelText}" configurations)
if(NOT configurationCount EQUAL 1)
    message(FATAL_ERROR "只支持单配置生成器，当前配置数 ${configurationCount}")
endif()
string(JSON targetCount LENGTH "${codemodelText}" configurations 0 targets)
math(EXPR lastTarget "${targetCount} - 1")
set(targetFile "")
foreach(targetIndex RANGE 0 ${lastTarget})
    string(JSON candidateName GET "${codemodelText}" configurations 0 targets ${targetIndex} name)
    if(candidateName STREQUAL "${targetName}")
        string(JSON targetFile GET "${codemodelText}" configurations 0 targets ${targetIndex} jsonFile)
    endif()
endforeach()
if(NOT targetFile)
    message(FATAL_ERROR "File API 回复中没有目标 ${targetName}")
endif()
file(READ "${replyDir}/${targetFile}" targetText)

string(JSON fragmentCount ERROR_VARIABLE fragmentError LENGTH "${targetText}" link commandFragments)
if(fragmentError OR fragmentCount EQUAL 0)
    message(FATAL_ERROR "目标 ${targetName} 没有链接片段：${fragmentError}")
endif()
math(EXPR lastFragment "${fragmentCount} - 1")
set(rspText "")
set(keptText "")
set(droppedText "")
set(archiveCount 0)
foreach(fragmentIndex RANGE 0 ${lastFragment})
    string(JSON fragment GET "${targetText}" link commandFragments ${fragmentIndex} fragment)
    string(JSON role GET "${targetText}" link commandFragments ${fragmentIndex} role)
    set(keep TRUE)
    set(reason "")
    if(fragment MATCHES "CMakeFiles/${targetName}\\.dir" OR fragment MATCHES "^-o " OR fragment STREQUAL "-o" OR fragment STREQUAL "${targetName}")
        set(keep FALSE)
        set(reason "检查程序自身对象或输出")
    elseif(role STREQUAL "flags" AND NOT fragment MATCHES "^-Wl," AND NOT fragment MATCHES "^-Xlinker")
        set(keep FALSE)
        set(reason "编译型选项由 Xcode 目标设置负责")
    endif()
    if(keep AND fragment MATCHES "^[^ ]+\\.a$" AND NOT fragment MATCHES "^/")
        set(fragment "${buildDir}/${fragment}")
    endif()
    if(keep AND fragment MATCHES "^-L(.+)$" AND NOT CMAKE_MATCH_1 MATCHES "^/")
        set(fragment "-L${buildDir}/${CMAKE_MATCH_1}")
    endif()
    if(keep)
        string(APPEND rspText "${fragment}\n")
        string(APPEND keptText "${role}\t${fragment}\n")
        if(fragment MATCHES "\\.a$")
            math(EXPR archiveCount "${archiveCount} + 1")
        endif()
    else()
        string(APPEND droppedText "${role}\t${fragment}\t${reason}\n")
    endif()
endforeach()

if(archiveCount EQUAL 0)
    message(FATAL_ERROR "链接片段中没有静态归档")
endif()

set(rspChanged TRUE)
if(EXISTS "${rspPath}")
    file(READ "${rspPath}" existingRsp)
    if(existingRsp STREQUAL "${rspText}")
        set(rspChanged FALSE)
    endif()
endif()
if(rspChanged)
    file(WRITE "${rspPath}" "${rspText}")
endif()
file(WRITE "${buildDir}/similarityRspState.txt" "changed=${rspChanged}\n")

file(GLOB targetFiles "${replyDir}/target-*.json")
list(SORT targetFiles)
set(archiveText "")
foreach(candidate IN LISTS targetFiles)
    file(READ "${candidate}" candidateText)
    string(JSON candidateName GET "${candidateText}" name)
    string(JSON artifactCount ERROR_VARIABLE artifactError LENGTH "${candidateText}" artifacts)
    if(NOT artifactError AND NOT artifactCount EQUAL 0)
        math(EXPR lastArtifact "${artifactCount} - 1")
        foreach(artifactIndex RANGE 0 ${lastArtifact})
            string(JSON artifactPath GET "${candidateText}" artifacts ${artifactIndex} path)
            if(artifactPath MATCHES "\\.a$")
                if(NOT artifactPath MATCHES "^/")
                    set(artifactPath "${buildDir}/${artifactPath}")
                endif()
                if(EXISTS "${artifactPath}")
                    file(SHA256 "${artifactPath}" artifactDigest)
                    string(APPEND archiveText "${candidateName}\t${artifactPath}\t${artifactDigest}\n")
                else()
                    string(APPEND archiveText "${candidateName}\t${artifactPath}\t缺失\n")
                endif()
            endif()
        endforeach()
    endif()
endforeach()

set(configureText "")
if(EXISTS "${buildDir}/similarityConfigure.txt")
    file(READ "${buildDir}/similarityConfigure.txt" configureText)
endif()

file(WRITE "${reportPath}"
    "buildDir=${buildDir}\n"
    "target=${targetName}\n"
    "rsp=${rspPath}\n"
    "indexFile=${indexFile}\n"
    "codemodelFile=${codemodelFile}\n"
    "targetFile=${targetFile}\n"
    "\n[配置]\n${configureText}"
    "\n[保留的链接片段]\n${keptText}"
    "\n[排除的链接片段]\n${droppedText}"
    "\n[归档与 SHA-256]\n${archiveText}"
)
message(STATUS "已生成 ${rspPath}，静态归档 ${archiveCount} 个")
CMAKE

if ! "$cmakeBin" -DbuildDir="$buildDir" -DtargetName="$targetName" \
    -DrspPath="$buildDir/similarity.rsp" -DreportPath="$buildDir/similarityLinkReport.txt" \
    -P "$buildDir/writeSimilarityRsp.cmake" > "$buildDir/similarityRsp.log" 2>&1; then
    cat "$buildDir/similarityRsp.log" >&2
    exit 1
fi

rspPath="$buildDir/similarity.rsp"
if [ ! -s "$rspPath" ]; then
    echo "[buildCore] 响应文件为空：$rspPath" >&2
    exit 1
fi

# 清单变化时刷新桥接源文件修改时间，Xcode 才会重新编译并重新链接
rspChanged=$(sed -n 's/^changed=//p' "$buildDir/similarityRspState.txt" 2>/dev/null || true)
if [ "$rspChanged" = "TRUE" ]; then
    for bridgeSource in "$bridgeDir/similarityBridge.mm" "$bridgeDir/platformImageSource.mm"; do
        if [ -f "$bridgeSource" ]; then
            touch "$bridgeSource"
            echo "[buildCore] 链接清单已变化，已更新 $(basename "$bridgeSource") 的修改时间以触发重新链接"
        fi
    done
fi

rspDigest=$(/usr/bin/shasum -a 256 "$rspPath" 2>/dev/null | awk '{print $1}')
if [ -z "$rspDigest" ]; then
    rspDigest=$(/usr/bin/cksum "$rspPath" | awk '{print $1 "-" $2}')
fi
linkLineFile="$buildDir/similarityLinkLine.txt"
linkDigestFile="$buildDir/similarityLinkLine.digest"
linkLine=$(grep -m 1 -- "-o $targetName " "$buildDir/similarityBuild.log" || true)
linkLineSource="本次构建"
if [ -n "$linkLine" ]; then
    printf '%s\n' "$linkLine" > "$linkLineFile"
    printf '%s\n' "$rspDigest" > "$linkDigestFile"
elif [ -s "$linkLineFile" ] && [ "$(cat "$linkDigestFile" 2>/dev/null || true)" = "$rspDigest" ]; then
    linkLine=$(cat "$linkLineFile")
    linkLineSource="上次构建"
else
    linkLineSource="未取得"
fi

grep '\.a$' "$rspPath" > "$buildDir/rspArchives.txt"
if [ "$linkLineSource" != "未取得" ]; then
    printf '%s\n' "$linkLine" | tr ' ' '\n' | awk -v dir="$buildDir" '/\.a$/ { if ($0 ~ /^\//) print $0; else print dir "/" $0 }' > "$buildDir/linkArchives.txt"
    if ! cmp -s "$buildDir/rspArchives.txt" "$buildDir/linkArchives.txt"; then
        echo "[buildCore] 响应文件归档与真实链接行不一致" >&2
        echo "--- 响应文件 ---" >&2
        cat "$buildDir/rspArchives.txt" >&2
        echo "--- 链接行 ---" >&2
        cat "$buildDir/linkArchives.txt" >&2
        exit 1
    fi
fi

if grep -q -- '-lc++' "$rspPath"; then
    echo "[buildCore] 响应文件不应包含 -lc++，由应用目标显式加入" >&2
    exit 1
fi
if ! xcrun otool -L "$buildDir/$targetName" | grep -q 'libc++'; then
    echo "[buildCore] 检查程序未链接 libc++" >&2
    exit 1
fi

awkProgram='
function flush() {
    if (member == "") return;
    members++;
    if (!hasPlatform) { print "缺少平台信息 " member; bad++; }
    else if (platform != "1" && platform != "macos") { print "平台不兼容 " platform " " member; bad++; }
    if (!hasMinos) { print "缺少最低系统版本 " member; bad++; }
    else if (minos + 0 > 14.0) { print "最低系统版本高于 14.0 " minos " " member; bad++; }
}
/^[^ \t].*\):$/ { flush(); member = $0; hasPlatform = 0; hasMinos = 0; platform = ""; minos = ""; inBuild = 0; inMin = 0; next }
/^[ \t]*cmd[ \t]+LC_BUILD_VERSION/ { inBuild = 1; inMin = 0; next }
/^[ \t]*cmd[ \t]+LC_VERSION_MIN_MACOSX/ { inMin = 1; inBuild = 0; next }
/^[ \t]*cmd[ \t]+/ { inBuild = 0; inMin = 0; next }
/^[ \t]*platform[ \t]+/ { if (inBuild) { platform = $2; hasPlatform = 1 } next }
/^[ \t]*minos[ \t]+/ { if (inBuild) { minos = $2; hasMinos = 1 } next }
/^[ \t]*version[ \t]+/ { if (inMin) { minos = $2; hasMinos = 1 } next }
END { flush(); printf "成员 %d 不兼容 %d\n", members, bad; if (bad > 0 || members == 0) exit 1 }
'

: > "$buildDir/similarityArchives.txt"
archiveFailure=0
while IFS= read -r archive; do
    [ -n "$archive" ] || continue
    if [ ! -f "$archive" ]; then
        echo "[buildCore] 归档缺失：$archive" >&2
        archiveFailure=1
        continue
    fi
    archs=$(xcrun lipo -archs "$archive" 2>&1 || true)
    case " $archs " in
        *" arm64 "*) ;;
        *)
            echo "[buildCore] 归档不含 arm64：${archive}（${archs}）" >&2
            archiveFailure=1
            ;;
    esac
    if ! otoolOutput=$(xcrun otool -arch arm64 -l "$archive" 2>/dev/null); then
        echo "[buildCore] 无法读取归档成员：$archive" >&2
        archiveFailure=1
        continue
    fi
    if ! memberReport=$(printf '%s\n' "$otoolOutput" | awk "$awkProgram" 2>&1); then
        echo "[buildCore] 归档成员不兼容：$archive" >&2
        printf '%s\n' "$memberReport" >&2
        archiveFailure=1
    fi
    printf '%s\t架构 %s\t%s\n' "$archive" "$archs" "$(printf '%s\n' "$memberReport" | tail -n 1)" >> "$buildDir/similarityArchives.txt"
done < "$buildDir/rspArchives.txt"

if [ "$archiveFailure" -ne 0 ]; then
    exit 1
fi

archiveTotal=$(wc -l < "$buildDir/rspArchives.txt" | tr -d ' ')
echo "[buildCore] 配置 ${configuration}，静态归档 ${archiveTotal} 个，链接行来源：${linkLineSource}"
echo "[buildCore] 响应文件 ${rspPath}"
echo "[buildCore] 记录 ${buildDir}/similarityLinkReport.txt 与 ${buildDir}/similarityArchives.txt"
