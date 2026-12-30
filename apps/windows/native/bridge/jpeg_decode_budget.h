// version: 1.0
// author: wilbur
// decription: JPEG 读完头后的解码峰值预算，C 与 C++ 共用

#ifndef PICKPICK_JPEG_DECODE_BUDGET_H
#define PICKPICK_JPEG_DECODE_BUDGET_H

#include <stdio.h>
#include <jpeglib.h>
#include <stdint.h>

#include "jpeg_orientation.h"

/*
 * 在 jpeg_read_header 之后估算一次解码的峰值在途字节，分析路径与 C 显示路径共用。
 * - 多扫描（渐进式或分量分扫描）在 jdcoefct.c 按分量申请全图系数虚拟数组：每 8x8 块 64 个
 *   16 位系数，列块按 h_samp_factor、行块按 v_samp_factor 对齐到 MCU；单扫描只用单个 MCU 缓冲。
 * - 活跃 RGB 由调用方按实际输出尺寸分配：分析为全幅，C 显示为 IDCT 缩放后的输出。
 * - 额外开销包括 libjpeg 主控制器行缓冲、上采样与颜色转换行缓冲、虚拟数组行指针、单扫描
 *   MCU 缓冲、内存池与小表，以及进程分配器取整余量。
 * - 压缩输入在调用期间一直驻留；方向校正（或 C 显示路径的翻转）与交付副本按仍与源缓冲
 *   同时存活的整幅 RGB 计入。
 * 任一加减乘除溢出都返回 PICKPICK_JPEG_BUDGET_OVERFLOW，由调用方按超过总额在启动解码前拒绝。
 */

#define PICKPICK_JPEG_BUDGET_OVERFLOW UINT64_MAX

#if defined(_MSC_VER)
#define PICKPICK_JPEG_BUDGET_INLINE static __inline
#else
#define PICKPICK_JPEG_BUDGET_INLINE static inline
#endif

PICKPICK_JPEG_BUDGET_INLINE uint64_t pickpickJpegBudgetAdd(uint64_t left, uint64_t right) {
    if (left == PICKPICK_JPEG_BUDGET_OVERFLOW || right == PICKPICK_JPEG_BUDGET_OVERFLOW) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    if (left > UINT64_MAX - right) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    return left + right;
}

PICKPICK_JPEG_BUDGET_INLINE uint64_t pickpickJpegBudgetMultiply(uint64_t left, uint64_t right) {
    if (left == PICKPICK_JPEG_BUDGET_OVERFLOW || right == PICKPICK_JPEG_BUDGET_OVERFLOW) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    if (left != 0 && right > UINT64_MAX / left) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    return left * right;
}

PICKPICK_JPEG_BUDGET_INLINE uint64_t pickpickJpegBudgetRoundUp(uint64_t value, uint64_t multiple) {
    uint64_t remainder;
    if (multiple == 0 || value == PICKPICK_JPEG_BUDGET_OVERFLOW) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    remainder = value % multiple;
    if (remainder == 0) {
        return value;
    }
    return pickpickJpegBudgetAdd(value, multiple - remainder);
}

PICKPICK_JPEG_BUDGET_INLINE uint64_t pickpickJpegBudgetCeilDiv(uint64_t value, uint64_t divisor) {
    if (divisor == 0 || value == PICKPICK_JPEG_BUDGET_OVERFLOW) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    if (value == 0) {
        return 0;
    }
    return (value - 1) / divisor + 1;
}

/*
 * compressedBytes：内存中的压缩 JPEG 字节。
 * outputWidth / outputHeight：libjpeg 实际输出并写进 RGB 缓冲的尺寸。
 * deliveredBytes：解码完成后仍与源 RGB 同时存活的额外像素缓冲（分析缩放输出或调用方接收副本）。
 * orientation：生效的 EXIF 方向 1..8。
 * flipAllocatesRgb：仅翻转是否也新分配整幅 RGB；C 显示路径为 1，C++ 分析原地翻转为 0。
 */
PICKPICK_JPEG_BUDGET_INLINE uint64_t pickpickJpegDecodePeakBytes(j_decompress_ptr info, uint64_t compressedBytes,
                                                                uint64_t outputWidth, uint64_t outputHeight,
                                                                uint64_t deliveredBytes, int orientation,
                                                                int flipAllocatesRgb) {
    uint64_t coefficients = 0;
    uint64_t rowPointerBytes = 0;
    uint64_t workspace;
    uint64_t rgbBytes;
    uint64_t copyBytes = 0;
    uint64_t decodePeak;
    uint64_t orientPeak;
    uint64_t deliverPeak;
    uint64_t fixedOverhead;
    int multipleScans;
    int minDctH;
    int minDctV;
    int ci;

    if (info == NULL || info->comp_info == NULL || info->num_components <= 0 || info->num_components > MAX_COMPONENTS ||
        outputWidth == 0 || outputHeight == 0 || info->max_v_samp_factor <= 0 ||
        info->max_v_samp_factor > MAX_SAMP_FACTOR) {
        return PICKPICK_JPEG_BUDGET_OVERFLOW;
    }
    multipleScans = jpeg_has_multiple_scans(info) ? 1 : 0;
#if JPEG_LIB_VERSION >= 70
    minDctH = info->min_DCT_h_scaled_size;
    minDctV = info->min_DCT_v_scaled_size;
#else
    minDctH = info->min_DCT_scaled_size;
    minDctV = info->min_DCT_scaled_size;
#endif
    if (minDctH <= 0) {
        minDctH = DCTSIZE;
    }
    if (minDctV <= 0) {
        minDctV = DCTSIZE;
    }
    /* 可变工作区：单扫描 MCU 缓冲，然后逐分量加主控制器与上采样行缓冲。 */
    workspace = pickpickJpegBudgetMultiply(D_MAX_BLOCKS_IN_MCU, sizeof(JBLOCK));

    for (ci = 0; ci < info->num_components; ci += 1) {
        const jpeg_component_info* component = &info->comp_info[ci];
        int h = component->h_samp_factor;
        int v = component->v_samp_factor;
        uint64_t widthBlocks = component->width_in_blocks;
        uint64_t heightBlocks = component->height_in_blocks;
        int dctH;
        int dctV;
        uint64_t rgroup;
        uint64_t rows;
        if (h <= 0 || h > MAX_SAMP_FACTOR || v <= 0 || v > MAX_SAMP_FACTOR || widthBlocks == 0 || heightBlocks == 0) {
            return PICKPICK_JPEG_BUDGET_OVERFLOW;
        }
#if JPEG_LIB_VERSION >= 70
        dctH = component->DCT_h_scaled_size;
        dctV = component->DCT_v_scaled_size;
#else
        dctH = component->DCT_scaled_size;
        dctV = component->DCT_scaled_size;
#endif
        if (dctH <= 0) {
            dctH = minDctH;
        }
        if (dctV <= 0) {
            dctV = minDctV;
        }
        if (multipleScans) {
            uint64_t blocksPerRow = pickpickJpegBudgetRoundUp(widthBlocks, (uint64_t)h);
            uint64_t blockRows = pickpickJpegBudgetRoundUp(heightBlocks, (uint64_t)v);
            uint64_t blocks = pickpickJpegBudgetMultiply(blocksPerRow, blockRows);
            coefficients = pickpickJpegBudgetAdd(coefficients, pickpickJpegBudgetMultiply(blocks, sizeof(JBLOCK)));
            rowPointerBytes =
                pickpickJpegBudgetAdd(rowPointerBytes, pickpickJpegBudgetMultiply(blockRows, sizeof(JBLOCKROW)));
        }
        /* jdmainct：每行 width_in_blocks * DCT_h_scaled_size 个样本；
         * 行数 = rgroup * ngroups，rgroup = ceil(v_samp * DCT_v_scaled / min_DCT_v)，
         * ngroups 最多 min_DCT_h + 2（花式上采样保留上下文行）。 */
        rgroup = pickpickJpegBudgetCeilDiv((uint64_t)v * (uint64_t)dctV, (uint64_t)minDctV);
        rows = pickpickJpegBudgetMultiply(rgroup, (uint64_t)minDctH + 2);
        workspace = pickpickJpegBudgetAdd(
            workspace, pickpickJpegBudgetMultiply(pickpickJpegBudgetMultiply(widthBlocks, (uint64_t)dctH), rows));
        /* jdsample：每个分量最多一个 round_up(output_width, max_h_samp) x max_v_samp 的行组。 */
        workspace = pickpickJpegBudgetAdd(
            workspace,
            pickpickJpegBudgetMultiply(pickpickJpegBudgetAdd(outputWidth, (uint64_t)MAX_SAMP_FACTOR),
                                       (uint64_t)info->max_v_samp_factor));
    }
    workspace = pickpickJpegBudgetAdd(workspace, rowPointerBytes);
    /* jdmerge 合并上采样备用行与 jdcolor 输出行，最多 4 通道整行。 */
    workspace = pickpickJpegBudgetAdd(workspace, pickpickJpegBudgetMultiply(outputWidth, 4));

    rgbBytes = pickpickJpegBudgetMultiply(pickpickJpegBudgetMultiply(outputWidth, outputHeight), 3);
    if (orientation > 1 && orientation <= 8 && (jpegOrientationTransposes(orientation) || flipAllocatesRgb)) {
        copyBytes = rgbBytes;
    }
    /* 解码阶段：压缩输入、系数数组、工作区与活跃 RGB 同时存活。 */
    decodePeak = pickpickJpegBudgetAdd(compressedBytes, coefficients);
    decodePeak = pickpickJpegBudgetAdd(decodePeak, workspace);
    decodePeak = pickpickJpegBudgetAdd(decodePeak, rgbBytes);
    /* 方向阶段：libjpeg 已释放，方向副本与源 RGB 同时存活。 */
    orientPeak = pickpickJpegBudgetAdd(compressedBytes, pickpickJpegBudgetAdd(rgbBytes, copyBytes));
    /* 交付阶段：源 RGB 与交付/接收缓冲同时存活。 */
    deliverPeak = pickpickJpegBudgetAdd(compressedBytes, pickpickJpegBudgetAdd(rgbBytes, deliveredBytes));
    if (orientPeak > decodePeak) {
        decodePeak = orientPeak;
    }
    if (deliverPeak > decodePeak) {
        decodePeak = deliverPeak;
    }
    /* 固定余量只加一次，覆盖 libjpeg 小表、内存池与小池余量、分配器取整、OpenCV 缩放/转置工作区与进程惰性初始化。 */
    fixedOverhead = (uint64_t)8 * 1024 * 1024;
    return pickpickJpegBudgetAdd(decodePeak, fixedOverhead);
}

#endif
