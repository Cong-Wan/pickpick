// version: 1.0
// author: wilbur
// decription: similarityCore 的 C ABI 声明

#ifndef PICKPICK_C_API_H
#define PICKPICK_C_API_H

/*
 * pickpick 与 similarityCore 之间的最小 C ABI。
 * 只用 POD、明确长度和调用方分配的缓冲。不把 C++ 容器、std::function 或异常穿过去。
 *
 * 初版是空桩：不链接 similarityCore，不包含 SIFT，不调用 CUDA。
 * pickpick_analyze_start 返回空句柄。对空句柄 wait 得到错误码 6。
 *
 * 错误码与 similarityBridge.h 的 1–6 相同，归类以 similarityBridge.mm 为准：
 *   1 用户取消，或核心抛出 analysisCancelled 且没有更优先的致命码。
 *   2 std::invalid_argument，以及配置或清单在进入核心前就不合法
 *     （含非法的 PICKPICK_CANDIDATE）。
 *   3 已确认的输入变化，且 inputChanges 非空。
 *   4 std::bad_alloc，以及内存、句柄、显存额度不足。
 *   5 executeAnalysis 里除 invalid_argument 与 bad_alloc 以外的 std::exception，
 *     以及结果转换时 computeFailedCount > 0。
 *   6 未知异常（catch (...)）、请求内容已释放、结果转换失败、其他未归类的 I/O。
 *     verifyBatch 里的 std::exception 和未知异常也记 6，不记 5。
 * 若已记录的致命码是 3 但 inputChanges 为空，改写成 6。
 */

#include <stddef.h>
#include <stdint.h>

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

/* 报告 CUDA 是否可用。初版未链接驱动，cuda_selected 为 0。 */
pickpick_matcher_probe_result pickpick_matcher_probe(void);

/*
 * 拷贝照片清单并创建句柄。初版忽略入参，返回 NULL。
 * photo_list 在后续实现里是调用方分配的清单字节，本桩不读取。
 */
pickpick_analyze_handle *pickpick_analyze_start(
    const uint8_t *photo_list,
    size_t photo_list_bytes,
    const char *library_id);

/* 可从任意线程调用，对空句柄也幂等。 */
void pickpick_analyze_cancel(pickpick_analyze_handle *handle);

/* 取最新进度。空句柄返回 6，并把 out 清零（out 非空时）。 */
int pickpick_analyze_poll(pickpick_analyze_handle *handle, pickpick_progress *out);

/* 阻塞到结束。初版立即写入 code 6，消息说明未链接 similarityCore。 */
int pickpick_analyze_wait(pickpick_analyze_handle *handle, pickpick_analyze_result *out);

/* 释放句柄。空句柄什么都不做。 */
void pickpick_analyze_release(pickpick_analyze_handle *handle);

#ifdef __cplusplus
}
#endif

#endif
