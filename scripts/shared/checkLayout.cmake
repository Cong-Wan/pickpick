# version: 1.0
# author: wilbur
# decription: Check the platform-specific checkout and optional release manifest.

get_filename_component(repoRoot "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(required core/similarityCore/CMakeLists.txt core/similarityCore/include/similarityCore/version.h
    core/similarityCore/resources/vladK64V1.bin)
if(platform STREQUAL "windows")
    list(APPEND required apps/windows/Cargo.toml apps/windows/Cargo.lock apps/windows/native/CMakeLists.txt
        apps/windows/crates/pickpick-platform/src/protect.rs apps/windows/pack/stage-package.ps1
        third_party/windows/sources.sha256)
elseif(platform STREQUAL "macOS")
    list(APPEND required apps/macOS/pickpick.xcodeproj/project.pbxproj apps/macOS/pickpickApp/bridge/buildCore.sh
        apps/macOS/pickpickAppChecks/appFlowCheck.swift apps/macOS/pickpickApp/resources/samples
        third_party/macOS/opencv.sha256)
    foreach(scheme pickpick appFlowCheck)
        list(APPEND required "apps/macOS/pickpick.xcodeproj/xcshareddata/xcschemes/${scheme}.xcscheme")
    endforeach()
else()
    message(FATAL_ERROR "Set -Dplatform=windows or -Dplatform=macOS")
endif()
foreach(path IN LISTS required)
    if(NOT EXISTS "${repoRoot}/${path}")
        message(FATAL_ERROR "Missing ${path}")
    endif()
endforeach()
if(DEFINED stage)
    get_filename_component(stage "${stage}" ABSOLUTE)
    set(expected pickpick.exe pickpick_bridge.dll msvcp140.dll vcruntime140.dll vcruntime140_1.dll
        concrt140.dll cudart64_13.dll samples.txt)
    file(STRINGS "${stage}/MANIFEST.sha256" entries)
    foreach(entry IN LISTS entries)
        if(NOT entry MATCHES "^([0-9a-fA-F]+)  ([a-zA-Z0-9_.]+)$")
            message(FATAL_ERROR "Malformed release manifest")
        endif()
        set(name "${CMAKE_MATCH_2}")
        string(TOLOWER "${CMAKE_MATCH_1}" digest)
        file(SHA256 "${stage}/${name}" actual)
        if(NOT digest STREQUAL actual)
            message(FATAL_ERROR "Invalid hash for ${name}")
        endif()
        list(APPEND listed "${name}")
    endforeach()
    file(GLOB files RELATIVE "${stage}" "${stage}/*")
    list(REMOVE_ITEM files MANIFEST.sha256)
    foreach(items files listed expected)
        list(SORT ${items})
    endforeach()
    if(NOT listed STREQUAL expected OR NOT files STREQUAL expected)
        message(FATAL_ERROR "Unexpected package contents: ${files}")
    endif()
endif()
message(STATUS "Verified ${platform} paths")
