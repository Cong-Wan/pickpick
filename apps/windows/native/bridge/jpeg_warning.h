// version: 1.0
// author: wilbur
// decription: 区分会损坏像素的 libjpeg 警告与无害元数据警告

#ifndef PICKPICK_JPEG_WARNING_H
#define PICKPICK_JPEG_WARNING_H

#include <stdio.h>

#include <jpeglib.h>
#include <jerror.h>

/* libjpeg 在输入提前耗尽时会补 EOI、零系数或灰色块；这些警告会改变像素，
 * 必须让解码失败。JFIF 版本、Adobe 变换与 ICC 元数据警告不改变扫描数据，
 * 可以继续使用完整解码结果。扫描前的额外字节（如 SOI 与 APP1 之间的空隙）
 * 由 libjpeg 报告 JWRN_EXTRANEOUS_DATA 后继续，不改变像素；扫描开始后的
 * 额外字节则按损坏扫描拒绝。 */

#if defined(_MSC_VER)
#define PICKPICK_JPEG_WARNING_INLINE static __inline
#else
#define PICKPICK_JPEG_WARNING_INLINE static inline
#endif

PICKPICK_JPEG_WARNING_INLINE int jpegWarningDamagesPixels(int code, int scanStarted) {
    switch (code) {
    case JWRN_JPEG_EOF:
    case JWRN_HIT_MARKER:
    case JWRN_HUFF_BAD_CODE:
    case JWRN_ARITH_BAD_CODE:
    case JWRN_MUST_RESYNC:
    case JWRN_BOGUS_PROGRESSION:
        return 1;
    case JWRN_EXTRANEOUS_DATA:
        return scanStarted != 0 ? 1 : 0;
    default:
        return 0;
    }
}

#undef PICKPICK_JPEG_WARNING_INLINE

#endif
