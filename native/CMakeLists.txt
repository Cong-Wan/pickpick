# version: 1.0
# author: wilbur
# decription: Windows 上构建 similarityCore 与 clusteringCheck

cmake_minimum_required(VERSION 3.20)

if(MSVC)
    cmake_policy(SET CMP0091 NEW)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")
endif()

project(pickpickNative VERSION 1.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(MSVC)
    add_compile_options(/utf-8)
endif()

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "单配置生成器的构建类型" FORCE)
endif()

set(PICKPICK_OPENCV_WIN "C:/Users/wilbur/Documents/third_party/opencv-4.14.0-msvc" CACHE PATH "Windows OpenCV 4.14.0 的 MSVC 安装目录")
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
set(PICKPICK_OPENCV_DIR "${PICKPICK_OPENCV_WIN}" CACHE PATH "传给 similarityCore 的 OpenCV 目录" FORCE)

add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../similarityCore" "${CMAKE_CURRENT_BINARY_DIR}/similarityCore")

if(TARGET similarityCore)
    target_compile_definitions(similarityCore PRIVATE "$<$<CONFIG:Debug>:NDEBUG>")
endif()
