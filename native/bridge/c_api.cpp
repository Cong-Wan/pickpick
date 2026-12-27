// version: 1.0
// author: wilbur
// decription: similarityCore 的 C ABI 空桩

// 初版桩。不要包含 similarityCore，不要写 SIFT，不要写 CUDA。

#include "c_api.h"

#include <cstdio>
#include <cstring>

namespace {

void write_message(char *buffer, size_t size, const char *text) {
    if (buffer == nullptr || size == 0) {
        return;
    }
    std::snprintf(buffer, size, "%s", text);
}

}  // namespace

extern "C" {

pickpick_matcher_probe_result pickpick_matcher_probe(void) {
    pickpick_matcher_probe_result result;
    std::memset(&result, 0, sizeof(result));
    result.cuda_selected = 0;
    result.compute_major = 0;
    result.compute_minor = 0;
    write_message(result.failure_reason, sizeof(result.failure_reason), "初版未链接驱动");
    return result;
}

pickpick_analyze_handle *pickpick_analyze_start(
    const uint8_t *photo_list,
    size_t photo_list_bytes,
    const char *library_id) {
    (void)photo_list;
    (void)photo_list_bytes;
    (void)library_id;
    return nullptr;
}

void pickpick_analyze_cancel(pickpick_analyze_handle *handle) {
    (void)handle;
}

int pickpick_analyze_poll(pickpick_analyze_handle *handle, pickpick_progress *out) {
    (void)handle;
    if (out != nullptr) {
        std::memset(out, 0, sizeof(*out));
    }
    return 6;
}

int pickpick_analyze_wait(pickpick_analyze_handle *handle, pickpick_analyze_result *out) {
    (void)handle;
    if (out == nullptr) {
        return 6;
    }
    std::memset(out, 0, sizeof(*out));
    out->code = 6;
    out->has_input_changes = 0;
    write_message(out->message, sizeof(out->message), "初版未链接 similarityCore");
    return 6;
}

void pickpick_analyze_release(pickpick_analyze_handle *handle) {
    (void)handle;
}

}  // extern "C"
