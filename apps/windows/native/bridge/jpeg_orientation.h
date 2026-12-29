// version: 1.0
// author: wilbur
// decription: JPEG 与 RAW 内嵌预览共用的 EXIF 方向规则

#ifndef PICKPICK_JPEG_ORIENTATION_H
#define PICKPICK_JPEG_ORIENTATION_H

/* 先转置 5–8，再水平翻转 {2,3,6,7}、垂直翻转 {3,4,7,8}。
 * 只应用这一次，调用方不得再旋转。界面解码与分析来源都必须走这里。 */

#if defined(_MSC_VER)
#define PICKPICK_JPEG_INLINE static __inline
#else
#define PICKPICK_JPEG_INLINE static inline
#endif

PICKPICK_JPEG_INLINE int jpegOrientationTransposes(int orientation) {
    return orientation >= 5 && orientation <= 8;
}

PICKPICK_JPEG_INLINE int jpegOrientationFlipsHorizontally(int orientation) {
    return orientation == 2 || orientation == 3 || orientation == 6 || orientation == 7;
}

PICKPICK_JPEG_INLINE int jpegOrientationFlipsVertically(int orientation) {
    return orientation == 3 || orientation == 4 || orientation == 7 || orientation == 8;
}

#endif
