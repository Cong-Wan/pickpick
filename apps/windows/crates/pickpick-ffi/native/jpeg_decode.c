// version: 1.2
// author: wilbur
// decription: 用 libjpeg-turbo 把 JPG 解成方向已校正的 RGB，拒绝损坏扫描警告并按读头后的峰值预算拒绝超额

/*
 * 与 win_image_source.cpp 的 orientRgb 共用 jpeg_orientation.h。
 * 输出是视觉方向的 RGB8，首行在上。方向只在这里应用一次。不读取 RAW，也不调用 WIC。
 * Windows 上 unsigned long 是 32 位，超过这个长度的文件直接失败，避免截断后读错。
 */

#include <stdio.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <jpeglib.h>

#include "jpeg_decode_budget.h"
#include "jpeg_orientation.h"
#include "jpeg_warning.h"

struct pickpick_jpeg_error {
    struct jpeg_error_mgr base;
    jmp_buf jump;
    void (*previousEmit)(j_common_ptr, int);
    int damaged;
};

static void pickpick_jpeg_exit(j_common_ptr info) {
    struct pickpick_jpeg_error* error = (struct pickpick_jpeg_error*)info->err;
    longjmp(error->jump, 1);
}

static void jpegMessage(j_common_ptr info, int messageLevel) {
    struct pickpick_jpeg_error* error = (struct pickpick_jpeg_error*)info->err;
    struct jpeg_decompress_struct* decompress = (struct jpeg_decompress_struct*)info;
    if (messageLevel < 0 && jpegWarningDamagesPixels(info->err->msg_code, decompress->input_scan_number > 0)) {
        error->damaged = 1;
    }
    if (error->previousEmit != NULL) {
        error->previousEmit(info, messageLevel);
    }
}

static int read16(const uint8_t* data, int little) {
    if (little) {
        return (int)data[0] | ((int)data[1] << 8);
    }
    return ((int)data[0] << 8) | (int)data[1];
}

static unsigned int read32(const uint8_t* data, int little) {
    if (little) {
        return (unsigned int)data[0] | ((unsigned int)data[1] << 8) | ((unsigned int)data[2] << 16) |
               ((unsigned int)data[3] << 24);
    }
    return ((unsigned int)data[0] << 24) | ((unsigned int)data[1] << 16) | ((unsigned int)data[2] << 8) |
           (unsigned int)data[3];
}

static int jpeg_orientation(const uint8_t* data, size_t size) {
    size_t cursor = 2;
    if (size < 4 || data[0] != 0xFF || data[1] != 0xD8) {
        return 1;
    }
    while (cursor + 4 < size) {
        uint8_t marker;
        size_t segment;
        if (data[cursor] != 0xFF) {
            break;
        }
        while (cursor < size && data[cursor] == 0xFF) {
            cursor += 1;
        }
        if (cursor >= size) {
            return 1;
        }
        marker = data[cursor++];
        if (marker == 0xD8 || marker == 0xD9) {
            continue;
        }
        if (cursor + 1 >= size) {
            return 1;
        }
        segment = ((size_t)data[cursor] << 8) | (size_t)data[cursor + 1];
        if (segment < 2 || cursor + segment > size) {
            return 1;
        }
        if (marker == 0xE1 && segment > 14 && memcmp(data + cursor + 2, "Exif\0\0", 6) == 0) {
            const uint8_t* tiff = data + cursor + 8;
            size_t tiff_size = segment - 8;
            int little = tiff_size >= 8 && tiff[0] == 0x49 && tiff[1] == 0x49;
            int big = tiff_size >= 8 && tiff[0] == 0x4D && tiff[1] == 0x4D;
            unsigned int offset;
            int count;
            int index;
            if (!little && !big) {
                return 1;
            }
            offset = read32(tiff + 4, little);
            if ((size_t)offset + 2 > tiff_size) {
                return 1;
            }
            count = read16(tiff + offset, little);
            if (count <= 0 || (size_t)offset + 2 + (size_t)count * 12 > tiff_size) {
                return 1;
            }
            for (index = 0; index < count; index += 1) {
                const uint8_t* entry = tiff + offset + 2 + (size_t)index * 12;
                if (read16(entry, little) == 0x0112 && read16(entry + 2, little) == 3 && read32(entry + 4, little) == 1) {
                    int orientation = read16(entry + 8, little);
                    return orientation >= 1 && orientation <= 8 ? orientation : 1;
                }
            }
            return 1;
        }
        if (marker == 0xDA) {
            return 1;
        }
        cursor += segment;
    }
    return 1;
}

static void transpose_rgb(const uint8_t* source, int width, int height, uint8_t* destination) {
    int y;
    for (y = 0; y < height; y += 1) {
        int x;
        for (x = 0; x < width; x += 1) {
            size_t from = ((size_t)y * (size_t)width + (size_t)x) * 3;
            size_t to = ((size_t)x * (size_t)height + (size_t)y) * 3;
            destination[to] = source[from];
            destination[to + 1] = source[from + 1];
            destination[to + 2] = source[from + 2];
        }
    }
}

static uint8_t* orient_rgb(uint8_t* rgb, int* width, int* height, int orientation) {
    int w = *width;
    int h = *height;
    size_t bytes = (size_t)w * (size_t)h * 3;
    int flip_x;
    int flip_y;
    uint8_t* next;
    int y;
    if (orientation <= 1 || orientation > 8) {
        return rgb;
    }
    if (jpegOrientationTransposes(orientation)) {
        next = (uint8_t*)malloc(bytes);
        if (next == NULL) {
            free(rgb);
            return NULL;
        }
        transpose_rgb(rgb, w, h, next);
        free(rgb);
        rgb = next;
        *width = h;
        *height = w;
        w = *width;
        h = *height;
    }
    flip_x = jpegOrientationFlipsHorizontally(orientation);
    flip_y = jpegOrientationFlipsVertically(orientation);
    if (!flip_x && !flip_y) {
        return rgb;
    }
    next = (uint8_t*)malloc(bytes);
    if (next == NULL) {
        free(rgb);
        return NULL;
    }
    for (y = 0; y < h; y += 1) {
        int x;
        for (x = 0; x < w; x += 1) {
            int from_x = flip_x ? w - 1 - x : x;
            int from_y = flip_y ? h - 1 - y : y;
            size_t from = ((size_t)from_y * (size_t)w + (size_t)from_x) * 3;
            size_t to = ((size_t)y * (size_t)w + (size_t)x) * 3;
            next[to] = rgb[from];
            next[to + 1] = rgb[from + 1];
            next[to + 2] = rgb[from + 2];
        }
    }
    free(rgb);
    return next;
}

int pickpick_jpeg_decode_scaled(const uint8_t* data, size_t size, int max_long_edge, uint8_t** out_rgb, int* out_width, int* out_height) {
    struct jpeg_decompress_struct info;
    struct pickpick_jpeg_error error;
    uint8_t* volatile rgb = NULL;
    int width;
    int height;
    int orientation;
    if (out_rgb == NULL || out_width == NULL || out_height == NULL) {
        return 1;
    }
    *out_rgb = NULL;
    *out_width = 0;
    *out_height = 0;
    if (data == NULL || size < 4 || data[0] != 0xFF || data[1] != 0xD8 || size > 0xFFFFFFFFUL) {
        return 1;
    }
    memset(&info, 0, sizeof(info));
    memset(&error, 0, sizeof(error));
    info.err = jpeg_std_error(&error.base);
    error.base.error_exit = pickpick_jpeg_exit;
    error.previousEmit = error.base.emit_message;
    error.base.emit_message = jpegMessage;
    if (setjmp(error.jump) != 0) {
        jpeg_destroy_decompress(&info);
        free(rgb);
        return 1;
    }
    jpeg_create_decompress(&info);
    jpeg_mem_src(&info, (unsigned char*)data, (unsigned long)size);
    jpeg_read_header(&info, TRUE);
    if (error.damaged != 0) {
        jpeg_destroy_decompress(&info);
        return 1;
    }
    info.out_color_space = JCS_RGB;
    if (max_long_edge > 0) {
        const uint64_t longest = info.image_width > info.image_height ? info.image_width : info.image_height;
        info.scale_num = 1;
        info.scale_denom = 1;
        while (info.scale_denom < 8 && longest >= (uint64_t)max_long_edge * info.scale_denom * 2) {
            info.scale_denom *= 2;
        }
    }
    jpeg_calc_output_dimensions(&info);
    orientation = jpeg_orientation(data, size);
    {
        const uint64_t outputWidth = (uint64_t)info.output_width;
        const uint64_t outputHeight = (uint64_t)info.output_height;
        const uint64_t deliveredBytes = pickpickJpegBudgetMultiply(pickpickJpegBudgetMultiply(outputWidth, outputHeight), 3);
        const uint64_t peak = pickpickJpegDecodePeakBytes(&info, (uint64_t)size, outputWidth, outputHeight,
                                                         deliveredBytes, orientation, 1);
        if (peak > (1280ull << 20)) {
            jpeg_destroy_decompress(&info);
            return 2;
        }
    }
    jpeg_start_decompress(&info);
    if (error.damaged != 0) {
        jpeg_destroy_decompress(&info);
        return 1;
    }
    width = (int)info.output_width;
    height = (int)info.output_height;
    if (width <= 0 || height <= 0 || info.output_components != 3) {
        jpeg_destroy_decompress(&info);
        return 1;
    }
    rgb = (uint8_t*)malloc((size_t)width * (size_t)height * 3);
    if (rgb == NULL) {
        jpeg_destroy_decompress(&info);
        return 1;
    }
    while (info.output_scanline < info.output_height) {
        uint8_t* row = rgb + (size_t)info.output_scanline * (size_t)width * 3;
        if (jpeg_read_scanlines(&info, &row, 1) == 0 || error.damaged != 0) {
            jpeg_destroy_decompress(&info);
            free(rgb);
            return 1;
        }
    }
    jpeg_finish_decompress(&info);
    if (error.damaged != 0) {
        jpeg_destroy_decompress(&info);
        free(rgb);
        return 1;
    }
    jpeg_destroy_decompress(&info);
    rgb = orient_rgb(rgb, &width, &height, orientation);
    if (rgb == NULL) {
        return 1;
    }
    *out_rgb = rgb;
    *out_width = width;
    *out_height = height;
    return 0;
}

int pickpick_jpeg_decode(const uint8_t* data, size_t size, uint8_t** out_rgb, int* out_width, int* out_height) {
    return pickpick_jpeg_decode_scaled(data, size, 0, out_rgb, out_width, out_height);
}

void pickpick_jpeg_free(uint8_t* ptr) {
    free(ptr);
}
