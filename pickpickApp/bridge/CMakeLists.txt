# version: 1.0
# author: wilbur
# decription: 应用桥接的 CMake 包装工程，引用 similarityCore、构建链接检查程序并核对 OpenCV 解析结果

cmake_minimum_required(VERSION 3.20)
project(pickpickBridge VERSION 1.0.0 LANGUAGES CXX)

if(NOT APPLE)
    message(FATAL_ERROR "pickpick 桥接包装工程只在 macOS 上使用")
endif()

enable_language(OBJCXX)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_EXTENSIONS OFF)

set(coreRoot "" CACHE PATH "similarityCore 源码根目录")
if(NOT coreRoot)
    message(FATAL_ERROR "需要 -DcoreRoot:PATH=<similarityCore 目录>")
endif()
get_filename_component(coreRoot "${coreRoot}" REALPATH)
if(NOT EXISTS "${coreRoot}/CMakeLists.txt" OR NOT EXISTS "${coreRoot}/include/similarityCore/similarityAnalyzer.h")
    message(FATAL_ERROR "coreRoot 不是 similarityCore 源码目录：${coreRoot}")
endif()

set(PICKPICK_OPENCV_DIR "${coreRoot}/../3rdPart/opencv" CACHE PATH "仓库内 OpenCV 的安装目录")
get_filename_component(opencvRoot "${PICKPICK_OPENCV_DIR}" REALPATH)
if(NOT OpenCV_DIR AND EXISTS "${opencvRoot}/lib/cmake/opencv4/OpenCVConfig.cmake")
    set(OpenCV_DIR "${opencvRoot}/lib/cmake/opencv4" CACHE PATH "OpenCVConfig.cmake 所在目录")
endif()
if(NOT OpenCV_DIR OR NOT EXISTS "${OpenCV_DIR}/OpenCVConfig.cmake")
    message(FATAL_ERROR "未找到 OpenCVConfig.cmake：${OpenCV_DIR}")
endif()
get_filename_component(opencvConfigDir "${OpenCV_DIR}" REALPATH)
file(READ "${opencvConfigDir}/OpenCVConfig.cmake" opencvConfigText)
string(REGEX MATCH "SET\\(OpenCV_VERSION ([0-9]+\\.[0-9]+\\.[0-9]+)\\)" _ "${opencvConfigText}")
set(opencvVersion "${CMAKE_MATCH_1}")
if(NOT opencvVersion)
    message(FATAL_ERROR "无法从 ${opencvConfigDir}/OpenCVConfig.cmake 读出 OpenCV 版本")
endif()

if(NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
    message(FATAL_ERROR "需要 -DCMAKE_OSX_ARCHITECTURES=arm64，当前为 ${CMAKE_OSX_ARCHITECTURES}")
endif()
if(NOT CMAKE_OSX_DEPLOYMENT_TARGET STREQUAL "14.0")
    message(FATAL_ERROR "需要 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0，当前为 ${CMAKE_OSX_DEPLOYMENT_TARGET}")
endif()

add_subdirectory("${coreRoot}" "${CMAKE_CURRENT_BINARY_DIR}/core" EXCLUDE_FROM_ALL)

# 空的弱纹理描述子会触发 Mat::elemSize 的调试断言，核心沿用预编译 OpenCV 的发布配置。
target_compile_definitions(similarityCore PRIVATE "$<$<CONFIG:Debug>:NDEBUG>")

set(PICKPICK_METAL_RESOURCE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/metal" CACHE PATH "可选的预编译 Metal 着色器库目录")
set(PICKPICK_METAL_LIBRARY_PATH "${PICKPICK_METAL_RESOURCE_DIR}/neighborSearch.metallib")
if(EXISTS "${PICKPICK_METAL_LIBRARY_PATH}")
    message(STATUS "Metal 着色器库：${PICKPICK_METAL_LIBRARY_PATH}")
else()
    message(STATUS "Metal 着色器库缺失：${PICKPICK_METAL_LIBRARY_PATH}，将使用嵌入 MSL 源运行时编译")
endif()

add_executable(similarityLinkCheck similarityLinkCheck.mm metalNeighborMatcher.mm)
target_link_libraries(similarityLinkCheck PRIVATE
    similarityCore
    "-framework Foundation"
    "-framework ImageIO"
    "-framework CoreGraphics"
    "-framework Metal"
)
target_compile_definitions(similarityLinkCheck PRIVATE
    "PICKPICK_METAL_LIBRARY_PATH=\"${PICKPICK_METAL_LIBRARY_PATH}\""
)
target_compile_options(similarityLinkCheck PRIVATE -fobjc-arc -Wall -Wextra)
set_target_properties(similarityLinkCheck PROPERTIES
    OBJCXX_STANDARD 20
    OBJCXX_STANDARD_REQUIRED ON
    OBJCXX_EXTENSIONS OFF
)

file(READ "${coreRoot}/include/similarityCore/version.h" coreVersionText)
string(REGEX MATCH "kAlgorithmVersion = \"([^\"]+)\"" _ "${coreVersionText}")
set(coreAlgorithmVersion "${CMAKE_MATCH_1}")
string(REGEX MATCH "kFeatureVersion = \"([^\"]+)\"" _ "${coreVersionText}")
set(coreFeatureVersion "${CMAKE_MATCH_1}")
if(NOT coreAlgorithmVersion OR NOT coreFeatureVersion)
    message(FATAL_ERROR "无法从 ${coreRoot}/include/similarityCore/version.h 读出版本标识")
endif()

file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/similarityConfigure.txt"
    "configuration=${CMAKE_BUILD_TYPE}\n"
    "generator=${CMAKE_GENERATOR}\n"
    "cmake=${CMAKE_VERSION}\n"
    "architectures=${CMAKE_OSX_ARCHITECTURES}\n"
    "deploymentTarget=${CMAKE_OSX_DEPLOYMENT_TARGET}\n"
    "coreRoot=${coreRoot}\n"
    "coreAlgorithmVersion=${coreAlgorithmVersion}\n"
    "coreFeatureVersion=${coreFeatureVersion}\n"
    "openCvRoot=${opencvRoot}\n"
    "openCvConfigDir=${opencvConfigDir}\n"
    "openCvConfig=${opencvConfigDir}/OpenCVConfig.cmake\n"
    "openCvVersion=${opencvVersion}\n"
    "metalResourceDir=${PICKPICK_METAL_RESOURCE_DIR}\n"
    "metalLibraryPath=${PICKPICK_METAL_LIBRARY_PATH}\n"
)
message(STATUS "pickpick 桥接包装工程：核心 ${coreAlgorithmVersion}，OpenCV ${opencvVersion}，${CMAKE_BUILD_TYPE}")
