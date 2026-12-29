# version: 1.0
# author: wilbur
# decription: Windows 上构建 similarityCore、clusteringCheck，并在文件存在时链入 CUDA 近邻与 RAW 显影

cmake_minimum_required(VERSION 3.20)

# OpenCV, LibRaw and libjpeg are static Release libraries with the dynamic CRT.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreadedDLL")
project(pickpickNative VERSION 1.0.0 LANGUAGES CXX)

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

# pickpickBridge 已经定义。文件不在就跳过，不要求每台机器都带上这两份脚本。
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/cuda.cmake")
    include("${CMAKE_CURRENT_SOURCE_DIR}/cuda.cmake")
endif()
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/raw.cmake")
    include("${CMAKE_CURRENT_SOURCE_DIR}/raw.cmake")
endif()
if(TARGET pickpickBridgeShared AND TARGET pickpickCudaNeighbor)
    target_link_libraries(pickpickBridgeShared PUBLIC pickpickCudaNeighbor)
    if(MSVC)
        target_link_options(pickpickBridgeShared PRIVATE "/WHOLEARCHIVE:$<TARGET_FILE:pickpickCudaNeighbor>")
        target_link_options(pickpickBridgeShared PRIVATE "/DELAYLOAD:cudart64_13.dll")
    endif()
endif()
if(TARGET pickpickBridgeShared AND COMMAND _pickpick_raw_attach)
    _pickpick_raw_attach(pickpickBridgeShared)
endif()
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
