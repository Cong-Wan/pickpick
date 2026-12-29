# version: 1.0
# author: wilbur
# decription: similarityCore 静态库、集成检查程序与离线评估工具的构建脚本

cmake_minimum_required(VERSION 3.20)
project(similarityCore VERSION 1.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

if(NOT EXISTS "${OpenCV_DIR}/OpenCVConfig.cmake")
    message(FATAL_ERROR "Set OpenCV_DIR to the platform directory containing OpenCVConfig.cmake")
endif()
find_package(OpenCV CONFIG REQUIRED COMPONENTS core imgproc imgcodecs features2d calib3d NO_DEFAULT_PATH)
message(STATUS "similarityCore OpenCV ${OpenCV_VERSION}: ${OpenCV_DIR}")

add_library(similarityCore STATIC
    src/analysisConfig.cpp
    src/candidatePlanner.cpp
    src/completeLinkage.cpp
    src/dayPartitioner.cpp
    src/decisionPolicy.cpp
    src/featureExtractor.cpp
    src/groupAssembler.cpp
    src/imageOps.cpp
    src/imagePreprocessor.cpp
    src/pairEvaluator.cpp
    src/pairScheduler.cpp
    src/retrievalSignature.cpp
    src/similarityAnalyzer.cpp
    src/structureOps.cpp
    src/vladIndex.cpp
)
target_include_directories(similarityCore
    PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include"
    PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src"
)
target_link_libraries(similarityCore PUBLIC ${OpenCV_LIBS})
if(APPLE)
    target_link_libraries(similarityCore PUBLIC "-framework Accelerate")
endif()
if(MSVC)
    target_compile_options(similarityCore PRIVATE /W4)
else()
    target_compile_options(similarityCore PRIVATE -Wall -Wextra)
endif()

# 分区、聚类与分组的集成检查
add_executable(clusteringCheck checks/clusteringCheck.cpp)
target_include_directories(clusteringCheck PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_link_libraries(clusteringCheck PRIVATE similarityCore)

if(APPLE)
    enable_language(OBJCXX)
    set(CMAKE_OBJCXX_STANDARD 20)
    set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)

    # 文件夹扫描、EXIF 读取与 ImageIO 图像来源
    add_library(similarityEvalSupport STATIC
        tools/similarityEval/folderScanner.mm
        tools/similarityEval/imageIoSource.mm
        tools/similarityEval/recordIo.cpp
    )
    target_include_directories(similarityEvalSupport PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/tools/similarityEval"
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
    )
    target_link_libraries(similarityEvalSupport PUBLIC similarityCore
        "-framework Foundation" "-framework ImageIO" "-framework CoreGraphics" "-framework CoreServices"
    )
    target_compile_options(similarityEvalSupport PRIVATE -Wall -Wextra -fobjc-arc)

    add_executable(similarityEval tools/similarityEval/main.mm)
    target_link_libraries(similarityEval PRIVATE similarityEvalSupport)

    add_executable(pipelineCheck checks/pipelineCheck.mm)
    target_link_libraries(pipelineCheck PRIVATE similarityEvalSupport)
endif()
