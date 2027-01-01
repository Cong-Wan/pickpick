// version: 1.3
// author: wilbur
// decription: similarityCore 的 C ABI 声明、配置指纹、RAW 显影与进度查询

#ifndef PICKPICK_C_API_H
#define PICKPICK_C_API_H

/*
 * pickpick 与 similarityCore 之间的 C ABI。
 * 只用 POD、明确长度和调用方分配的缓冲。不把 C++ 容器、std::function 或异常穿过去。
 *
 * 错误码与 similarityBridge.h 的 1–6 相同，归类以 similarityBridge.mm 为准：
 *   1 用户取消，或核心抛出 analysisCancelled 且没有更优先的致命码。
 *   2 std::invalid_argument，以及配置或清单在进入核心前就不合法
 *     （含非法的 PICKPICK_CANDIDATE）。
 *   3 已确认的输入变化，且 inputChanges 非空。本阶段不产生输入变化。
 *   4 std::bad_alloc，以及内存不足。
 *   5 executeAnalysis 里除 invalid_argument 与 bad_alloc 以外的 std::exception，
 *     以及结果里存在失败照片。
 *   6 未知异常、空句柄、结果尚未结束或查询下标越界。
 * 若已记录的致命码是 3 但 inputChanges 为空，改写成 6。
 *
 * photo_list 是小端字节列：
 *   uint32 magic = 0x3150504B（内存字节 4B 50 50 31，即 KPP1）
 *   uint32 version = 1
 *   uint32 photo_count
 *   重复 photo_count 次：
 *     uint32 id_len + id 字节
 *     int32 year, month, day, hour, minute, second, nanosecond
 *     int32 has_utc_offset, utc_offset_minutes
 *     uint32 time_source（0 rawCapture，1 jpegCapture，2 otherMetadata，3 fileModified，4 missing）
 *     uint32 file_count
 *     重复 file_count 次：
 *       uint32 path_len + path 的 UTF-8 字节
 *       uint32 is_raw（0 或 1）
 *       uint64 byte_size, content_version
 *       int32 pixel_width, pixel_height, exif_orientation
 */

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32) && defined(PICKPICK_BRIDGE_BUILD)
#define PICKPICK_API __declspec(dllexport)
#else
#define PICKPICK_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct pickpick_matcher_probe_result {
    int cuda_selected;
    char device_name[128];
    int compute_major;
    int compute_minor;
    char failure_reason[512];
} pickpick_matcher_probe_result;

typedef struct pickpick_analyze_handle pickpick_analyze_handle;

typedef struct pickpick_progress {
    uint64_t days;
    uint64_t photos;
    uint64_t pairs;
    uint64_t compared_pairs;
    uint64_t skipped_pairs;
    uint64_t sequence;
} pickpick_progress;

typedef struct pickpick_analyze_result {
    int code;
    int has_input_changes;
    char message[512];
} pickpick_analyze_result;

typedef struct pickpick_photo_summary {
    int analyzed;
    int used_source;
    int source_width;
    int source_height;
    int keypoints;
    int weak_keypoints;
    double exposure_good;
    double median_luma;
    int active_cells;
    double sharpness;
} pickpick_photo_summary;

PICKPICK_API pickpick_matcher_probe_result pickpick_matcher_probe(void);

PICKPICK_API pickpick_analyze_handle* pickpick_analyze_start(const uint8_t* photo_list, size_t photo_list_bytes, const char* library_id);

PICKPICK_API void pickpick_analyze_cancel(pickpick_analyze_handle* handle);

PICKPICK_API int pickpick_analyze_poll(pickpick_analyze_handle* handle, pickpick_progress* out);
PICKPICK_API int pickpickAnalysisProgress(pickpick_analyze_handle* handle, pickpick_progress* out, uint64_t* batches, uint64_t* candidates);

PICKPICK_API int pickpick_analyze_finished(const pickpick_analyze_handle* handle);

PICKPICK_API int pickpick_analyze_wait(pickpick_analyze_handle* handle, pickpick_analyze_result* out);

PICKPICK_API void pickpick_analyze_release(pickpick_analyze_handle* handle);

PICKPICK_API int pickpick_result_day_count(const pickpick_analyze_handle* handle);
PICKPICK_API int pickpick_result_copy_day_key(const pickpick_analyze_handle* handle, int day, char* buffer, size_t capacity);
PICKPICK_API int pickpick_result_time_fallback(const pickpick_analyze_handle* handle, int day);
PICKPICK_API int pickpick_result_photo_count(const pickpick_analyze_handle* handle, int day);
PICKPICK_API int pickpick_result_copy_photo_id(const pickpick_analyze_handle* handle, int day, int index, char* buffer, size_t capacity);
PICKPICK_API int pickpick_result_copy_photo(const pickpick_analyze_handle* handle, int day, int index, pickpick_photo_summary* out);
PICKPICK_API int pickpick_result_pair_counts(const pickpick_analyze_handle* handle, int day, uint64_t* total, uint64_t* compared,
                                             uint64_t* skipped);
PICKPICK_API int pickpick_result_compute_failed_count(const pickpick_analyze_handle* handle, int day);
PICKPICK_API int pickpick_result_similar_count(const pickpick_analyze_handle* handle, int day);
PICKPICK_API int pickpick_result_copy_similar_id(const pickpick_analyze_handle* handle, int day, int group, char* buffer, size_t capacity);
PICKPICK_API int pickpick_result_copy_similar_pair(const pickpick_analyze_handle* handle, int day, int group, double* score, char* first,
                                                   size_t first_capacity, char* second, size_t second_capacity);
PICKPICK_API int pickpick_result_similar_member_count(const pickpick_analyze_handle* handle, int day, int group);
PICKPICK_API int pickpick_result_copy_similar_member(const pickpick_analyze_handle* handle, int day, int group, int member, char* buffer,
                                                     size_t capacity);
PICKPICK_API int pickpick_result_normal_count(const pickpick_analyze_handle* handle, int day);
PICKPICK_API int pickpick_result_copy_normal_member(const pickpick_analyze_handle* handle, int day, int member, char* buffer, size_t capacity);
PICKPICK_API int pickpick_result_failure_count(const pickpick_analyze_handle* handle, int day);
PICKPICK_API int pickpick_result_copy_failure(const pickpick_analyze_handle* handle, int day, int index, char* photo_id,
                                              size_t photo_id_capacity, char* reason, size_t reason_capacity);
PICKPICK_API int pickpickAnalysisFingerprint(char* buffer, size_t capacity);
PICKPICK_API int pickpick_result_copy_fingerprint(const pickpick_analyze_handle* handle, int which, char* buffer, size_t capacity);

/*
 * 显示用的真实 RAW 显影。不读内嵌 JPEG 预览。
 * 输出是顶行在上的 RGBA8，R、G、B、A 顺序，A 为 255。
 * 色彩是 pickpick-raw-cuda-v1 的相机矩阵结果，不是显示 ICC。
 * 方向由 LibRaw flip 在显影内部应用一次。
 * width/height 是按 max_long_edge 缩小后的交付尺寸；source_* 是缩小前的传感器尺寸。
 * max_long_edge <= 0 表示不缩小。
 * 成功时 *out_rgba 由调用方用 pickpick_raw_display_free 释放。
 * out_path：0 为 CPU，1 为 CUDA。失败时像素为空、尺寸为 0、out_path 为 -1。
 * 返回 0 成功，1 显影失败，2 参数不合法，4 内存不足，6 未知失败。
 * error 可空；非空时写入失败原因，不含“内嵌预览”。
 */
PICKPICK_API int pickpick_raw_display_develop(const char* utf8_path, int max_long_edge, uint8_t** out_rgba, int* out_width,
                                              int* out_height, int* out_source_width, int* out_source_height, int* out_path,
                                              char* error, size_t error_capacity);
PICKPICK_API void pickpick_raw_display_free(uint8_t* rgba);

#ifdef __cplusplus
}
#endif

#endif
