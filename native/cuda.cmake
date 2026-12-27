# version: 1.0
# author: wilbur
# decription: CUDA 近邻目标。include 本文件，或在 add_subdirectory(native) 之后 include，都会挂到已有桥接

# 用法：
#   include(native/cuda.cmake)
#   add_subdirectory(native) 之后再 include 本文件，目标会挂到 pickpickBridge
# 本文件不调用 project()，因此可以被 include，也可以在子目录工程里被再次引用。

if(TARGET pickpickCudaNeighbor)
    return()
endif()

get_filename_component(PICKPICK_CUDA_LIST_DIR "${CMAKE_CURRENT_LIST_DIR}" ABSOLUTE)

get_property(_pickpickCudaLanguages GLOBAL PROPERTY ENABLED_LANGUAGES)
if(NOT "CUDA" IN_LIST _pickpickCudaLanguages)
    enable_language(CUDA)
endif()

find_package(CUDAToolkit REQUIRED)

set(CMAKE_CUDA_STANDARD 20)
set(CMAKE_CUDA_STANDARD_REQUIRED ON)

# nvcc 13.5 不再接受 sm_61。能编则保留，不能编则只留 sm_75、sm_86、sm_89 与 compute_75 PTX。
set(PICKPICK_CUDA_ARCHITECTURES 75-real 86-real 89-real 75-virtual)
set(_pickpickCudaArchProbe "${CMAKE_CURRENT_BINARY_DIR}/pickpick_cuda_arch_probe.cu")
file(WRITE "${_pickpickCudaArchProbe}" "__global__ void pickpickCudaArchProbe() {}\n")
execute_process(
    COMMAND "${CMAKE_CUDA_COMPILER}" -arch=sm_61 -c "${_pickpickCudaArchProbe}" -o "${CMAKE_CURRENT_BINARY_DIR}/pickpick_cuda_arch_probe.obj"
    RESULT_VARIABLE _pickpickSm61
    OUTPUT_QUIET
    ERROR_VARIABLE _pickpickSm61Error
)
if(_pickpickSm61 EQUAL 0)
    list(INSERT PICKPICK_CUDA_ARCHITECTURES 0 61-real)
else()
    message(STATUS "nvcc 不接受 sm_61（${_pickpickSm61Error}），近邻内核使用 sm_75、sm_86、sm_89 与 compute_75 PTX")
endif()

set(CMAKE_CUDA_ARCHITECTURES "${PICKPICK_CUDA_ARCHITECTURES}")

add_library(pickpickCudaNeighbor STATIC
    "${PICKPICK_CUDA_LIST_DIR}/bridge/cuda_neighbor_matcher.cu"
)
target_include_directories(pickpickCudaNeighbor PUBLIC
    "${PICKPICK_CUDA_LIST_DIR}/bridge"
    "${PICKPICK_CUDA_LIST_DIR}/../similarityCore/include"
)
set_target_properties(pickpickCudaNeighbor PROPERTIES
    CUDA_RUNTIME_LIBRARY Shared
    CUDA_ARCHITECTURES "${PICKPICK_CUDA_ARCHITECTURES}"
    CUDA_RESOLVE_DEVICE_SYMBOLS ON
    MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL"
)
target_compile_options(pickpickCudaNeighbor PRIVATE
    $<$<COMPILE_LANGUAGE:CUDA>:--fmad=false;-Xcompiler=/utf-8;-Xcompiler=/W4>
    $<$<AND:$<COMPILE_LANGUAGE:CUDA>,$<CONFIG:Debug>>:-Xcompiler=/MDd>
    $<$<AND:$<COMPILE_LANGUAGE:CUDA>,$<NOT:$<CONFIG:Debug>>>:-Xcompiler=/MD>
)
target_link_libraries(pickpickCudaNeighbor PUBLIC CUDA::cudart)
if(MSVC)
    target_link_libraries(pickpickCudaNeighbor PUBLIC delayimp)
    target_link_options(pickpickCudaNeighbor INTERFACE "/DELAYLOAD:cudart64_13.dll")
endif()

function(pickpick_attach_cuda_neighbor)
    if(NOT TARGET pickpickBridge OR NOT TARGET pickpickCudaNeighbor)
        return()
    endif()
    get_target_property(_pickpickCudaAttached pickpickBridge PICKPICK_CUDA_ATTACHED)
    if(_pickpickCudaAttached)
        return()
    endif()
    set_property(TARGET pickpickBridge PROPERTY PICKPICK_CUDA_ATTACHED TRUE)
    target_link_libraries(pickpickBridge PUBLIC pickpickCudaNeighbor)
    if(MSVC)
        target_link_options(pickpickBridge PUBLIC "/WHOLEARCHIVE:$<TARGET_FILE:pickpickCudaNeighbor>")
    endif()
endfunction()

if(TARGET pickpickBridge)
    pickpick_attach_cuda_neighbor()
endif()
cmake_language(DEFER CALL pickpick_attach_cuda_neighbor)
