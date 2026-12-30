# version: 1.1
# author: wilbur
# decription: Windows x64 MSVC 构建 similarityCore、CUDA 近邻与 RAW 显影并校验 JPEG SIMD

cmake_minimum_required(VERSION 3.20)

# OpenCV, LibRaw and libjpeg are static Release libraries with the dynamic CRT.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreadedDLL")
project(pickpickNative VERSION 1.0.0 LANGUAGES CXX)
if(NOT WIN32 OR NOT MSVC OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
    message(FATAL_ERROR "pickpickNative requires the Windows x64 MSVC toolchain")
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(MSVC)
    add_compile_options($<$<COMPILE_LANGUAGE:CXX>:/utf-8>)
    add_compile_definitions($<$<CONFIG:Debug>:_ITERATOR_DEBUG_LEVEL=0>)
endif()

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "单配置生成器的构建类型" FORCE)
endif()

set(PICKPICK_CORE_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../core/similarityCore" CACHE PATH "similarityCore source")
set(PICKPICK_OPENCV_WIN "" CACHE PATH "Windows OpenCV 4.14.0 的 MSVC 安装目录")
set(_pickpickOpenCvConfig "")
foreach(_candidate
    "${PICKPICK_OPENCV_WIN}/x64/vc17/staticlib/OpenCVConfig.cmake"
    "${PICKPICK_OPENCV_WIN}/lib/cmake/opencv4/OpenCVConfig.cmake"
    "${PICKPICK_OPENCV_WIN}/OpenCVConfig.cmake")
    if(EXISTS "${_candidate}")
        set(_pickpickOpenCvConfig "${_candidate}")
        break()
    endif()
endforeach()
if(_pickpickOpenCvConfig STREQUAL "")
    message(FATAL_ERROR "未找到 Windows OpenCV：${PICKPICK_OPENCV_WIN}")
endif()
get_filename_component(_pickpickOpenCvDir "${_pickpickOpenCvConfig}" DIRECTORY)
set(OpenCV_DIR "${_pickpickOpenCvDir}" CACHE PATH "OpenCVConfig.cmake 所在目录" FORCE)

add_subdirectory("${PICKPICK_CORE_ROOT}" "${CMAKE_CURRENT_BINARY_DIR}/similarityCore")

if(TARGET similarityCore)
    target_compile_definitions(similarityCore PRIVATE "$<$<CONFIG:Debug>:NDEBUG>")
endif()

set(PICKPICK_LIBJPEG_SRC "" CACHE PATH "libjpeg-turbo source headers")
set(PICKPICK_LIBJPEG_INCLUDE "" CACHE PATH "libjpeg-turbo generated headers")
set(PICKPICK_LIBJPEG_LIB "${PICKPICK_OPENCV_WIN}/x64/vc17/staticlib/libjpeg-turbo.lib" CACHE FILEPATH "libjpeg-turbo 静态库")
foreach(_required "${PICKPICK_LIBJPEG_LIB}" "${PICKPICK_LIBJPEG_INCLUDE}/jconfig.h" "${PICKPICK_LIBJPEG_INCLUDE}/jconfigint.h" "${PICKPICK_LIBJPEG_SRC}/jpeglib.h" "${PICKPICK_LIBJPEG_SRC}/jmorecfg.h")
    if(NOT EXISTS "${_required}" OR IS_DIRECTORY "${_required}")
        message(FATAL_ERROR "缺少 libjpeg-turbo 3.1.2 依赖：${_required}")
    endif()
endforeach()
file(STRINGS "${PICKPICK_LIBJPEG_INCLUDE}/jconfig.h" _jpegVersion REGEX "^#define LIBJPEG_TURBO_VERSION_NUMBER +3001002$")
if(NOT _jpegVersion)
    message(FATAL_ERROR "PICKPICK_LIBJPEG_INCLUDE 必须包含 libjpeg-turbo 3.1.2 配置头")
endif()
file(STRINGS "${PICKPICK_LIBJPEG_INCLUDE}/jconfig.h" _jpegSimd REGEX "^#define WITH_SIMD 1$")
file(STRINGS "${PICKPICK_LIBJPEG_INCLUDE}/jconfigint.h" _jpegTls REGEX "^#define THREAD_LOCAL +__declspec\\(thread\\)")
if(NOT _jpegSimd OR NOT _jpegTls)
    message(FATAL_ERROR "PICKPICK_LIBJPEG_INCLUDE 必须启用 NASM SIMD 与 MSVC 线程局部分派")
endif()

set(PICKPICK_BRIDGE_SOURCES
    bridge/c_api.cpp
    bridge/win_image_source.cpp
    bridge/wic_still.cpp
)

function(pickpick_configure_bridge target)
    target_include_directories(${target}
        PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/bridge"
        PRIVATE "${PICKPICK_LIBJPEG_INCLUDE}" "${PICKPICK_LIBJPEG_SRC}"
    )
    target_link_libraries(${target} PUBLIC similarityCore "${PICKPICK_LIBJPEG_LIB}" windowscodecs ole32 shlwapi)
    if(MSVC)
        target_compile_options(${target} PRIVATE $<$<COMPILE_LANGUAGE:CXX>:/W4>)
    endif()
endfunction()

add_library(pickpickBridge STATIC ${PICKPICK_BRIDGE_SOURCES})
pickpick_configure_bridge(pickpickBridge)

add_library(pickpickBridgeShared SHARED ${PICKPICK_BRIDGE_SOURCES})
pickpick_configure_bridge(pickpickBridgeShared)
target_compile_definitions(pickpickBridgeShared PRIVATE PICKPICK_BRIDGE_BUILD)
set_target_properties(pickpickBridgeShared PROPERTIES OUTPUT_NAME pickpick_bridge)

add_executable(abiCheck bridge/abi_check.cpp)
target_link_libraries(abiCheck PRIVATE pickpickBridge)
get_filename_component(repoRoot "${CMAKE_CURRENT_SOURCE_DIR}/../../.." ABSOLUTE)
target_compile_definitions(abiCheck PRIVATE "PICKPICK_REPO_ROOT=L\"${repoRoot}\"")

add_executable(folderCheck bridge/folder_check.cpp)
target_link_libraries(folderCheck PRIVATE pickpickBridge)

# Build both required backends, even on a build machine without an NVIDIA device.
include("${CMAKE_CURRENT_SOURCE_DIR}/cuda.cmake")
include("${CMAKE_CURRENT_SOURCE_DIR}/raw.cmake")
target_link_libraries(pickpickBridgeShared PUBLIC pickpickCudaNeighbor)
target_link_options(pickpickBridgeShared PRIVATE "/WHOLEARCHIVE:$<TARGET_FILE:pickpickCudaNeighbor>" "/DELAYLOAD:cudart64_13.dll")
_pickpick_raw_attach(pickpickBridgeShared)
# enable_language(CUDA) 会把已有目标的架构留成缓存里的 75。近邻目标上才是探测后的完整列表。
set(_pickpickCudaArch "")
if(TARGET pickpickCudaNeighbor)
    get_target_property(_pickpickCudaArch pickpickCudaNeighbor CUDA_ARCHITECTURES)
endif()
if(NOT _pickpickCudaArch OR _pickpickCudaArch MATCHES "NOTFOUND")
    set(_pickpickCudaArch "${CMAKE_CUDA_ARCHITECTURES}")
endif()
if(_pickpickCudaArch AND NOT _pickpickCudaArch MATCHES "NOTFOUND")
    if(TARGET pickpickBridge)
        set_property(TARGET pickpickBridge pickpickBridgeShared PROPERTY CUDA_ARCHITECTURES "${_pickpickCudaArch}")
    endif()
    if(TARGET rawDevelopCheck)
        set_property(TARGET rawDevelopCheck PROPERTY CUDA_ARCHITECTURES "${_pickpickCudaArch}")
    endif()
endif()
