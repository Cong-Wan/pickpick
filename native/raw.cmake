# version: 1.0
# author: wilbur
# decription: 把 LibRaw 拆包和 pickpick-raw-cuda-v1 显影接到 Windows 构建

# native/CMakeLists.txt 在 pickpickBridge 之后 include 本文件。
# 单独构建检查时，外层先 project(... LANGUAGES CXX CUDA) 再 include 本文件。

set(PICKPICK_LIBRAW_ROOT "C:/Users/wilbur/Documents/third_party/libraw" CACHE PATH "MSVC /MD 的 LibRaw 安装目录")
set(PICKPICK_CUDA_ROOT "C:/Program Files/NVIDIA GPU Computing Toolkit/CUDA/v13.5" CACHE PATH "CUDA Toolkit 根目录")

if(NOT CMAKE_CUDA_COMPILER)
    set(CMAKE_CUDA_COMPILER "${PICKPICK_CUDA_ROOT}/bin/nvcc.exe" CACHE FILEPATH "nvcc" FORCE)
endif()
if(NOT DEFINED CMAKE_CUDA_ARCHITECTURES OR CMAKE_CUDA_ARCHITECTURES STREQUAL "")
    # CUDA 13.5 的 nvcc 不接受 compute_61，所以只编 sm_75/86/89，并保留 compute_75 PTX。
    set(CMAKE_CUDA_ARCHITECTURES "75-real;86-real;89-real;75-virtual" CACHE STRING "RAW 显影架构" FORCE)
endif()
if(NOT CMAKE_CUDA_COMPILER_LOADED)
    enable_language(CUDA)
endif()
find_package(CUDAToolkit REQUIRED)

set(CMAKE_CUDA_STANDARD 20)
set(CMAKE_CUDA_STANDARD_REQUIRED ON)
if(NOT DEFINED CMAKE_CUDA_RUNTIME_LIBRARY)
    set(CMAKE_CUDA_RUNTIME_LIBRARY Shared)
endif()
if(MSVC AND NOT DEFINED CMAKE_MSVC_RUNTIME_LIBRARY)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")
endif()

set(PICKPICK_LIBRAW_LIB "${PICKPICK_LIBRAW_ROOT}/lib/libraw_static.lib")
if(NOT EXISTS "${PICKPICK_LIBRAW_LIB}")
    message(FATAL_ERROR "未找到 LibRaw 静态库：${PICKPICK_LIBRAW_LIB}")
endif()

set(_pickpickRawSources
    "${CMAKE_CURRENT_LIST_DIR}/bridge/raw_develop_cpu.cpp"
    "${CMAKE_CURRENT_LIST_DIR}/bridge/raw_develop_cuda.cu"
)

function(_pickpick_raw_attach target)
    target_sources(${target} PRIVATE ${_pickpickRawSources})
    target_include_directories(${target} PRIVATE "${PICKPICK_LIBRAW_ROOT}/include")
    target_compile_definitions(${target} PRIVATE LIBRAW_NODLL)
    target_link_libraries(${target} PRIVATE "${PICKPICK_LIBRAW_LIB}" ws2_32 CUDA::cudart delayimp.lib)
    target_link_options(${target} PRIVATE "/DELAYLOAD:cudart64_13.dll")
    target_compile_options(${target} PRIVATE
        $<$<COMPILE_LANGUAGE:CUDA>:--fmad=false>
        $<$<COMPILE_LANGUAGE:CUDA>:-Xcompiler=/utf-8>
        $<$<COMPILE_LANGUAGE:CXX>:/utf-8>
    )
    set_source_files_properties("${CMAKE_CURRENT_LIST_DIR}/bridge/raw_develop_cuda.cu" TARGET_DIRECTORY ${target} PROPERTIES LANGUAGE CUDA)
endfunction()

if(TARGET pickpickBridge)
    _pickpick_raw_attach(pickpickBridge)
endif()

if(NOT TARGET rawDevelopCheck)
    add_executable(rawDevelopCheck ${_pickpickRawSources})
    target_compile_definitions(rawDevelopCheck PRIVATE PICKPICK_RAW_DEVELOP_CHECK LIBRAW_NODLL)
    target_include_directories(rawDevelopCheck PRIVATE
        "${CMAKE_CURRENT_LIST_DIR}/bridge"
        "${CMAKE_CURRENT_LIST_DIR}/../similarityCore/include"
        "${PICKPICK_LIBRAW_ROOT}/include"
    )
    target_link_libraries(rawDevelopCheck PRIVATE "${PICKPICK_LIBRAW_LIB}" ws2_32 CUDA::cudart delayimp.lib)
    target_link_options(rawDevelopCheck PRIVATE "/DELAYLOAD:cudart64_13.dll")
    target_compile_options(rawDevelopCheck PRIVATE
        $<$<COMPILE_LANGUAGE:CUDA>:--fmad=false>
        $<$<COMPILE_LANGUAGE:CUDA>:-Xcompiler=/utf-8>
        $<$<COMPILE_LANGUAGE:CXX>:/utf-8>
    )
    if(MSVC)
        target_compile_options(rawDevelopCheck PRIVATE $<$<COMPILE_LANGUAGE:CXX>:/W4>)
    endif()
    set_target_properties(rawDevelopCheck PROPERTIES CUDA_SEPARABLE_COMPILATION OFF)
endif()
