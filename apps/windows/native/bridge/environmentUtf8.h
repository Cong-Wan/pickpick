// version: 1.0
// author: wilbur
// decription: 读取环境变量并按 UTF-8 返回，供 MATCHER 与 RAW 模式共用

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <limits>
#include <string>

namespace pickpick::win {

// name 指向的环境变量不存在、读取失败或无法转为 UTF-8 时返回空字符串。
// 长度由系统报告的字符数决定，不受固定缓冲区限制，调用方按需截断消息。
inline std::string environmentUtf8(const wchar_t* name) {
    if (name == nullptr) {
        return {};
    }
    DWORD required = GetEnvironmentVariableW(name, nullptr, 0);
    if (required == 0 || required > static_cast<DWORD>(std::numeric_limits<int>::max())) {
        return {};
    }
    std::wstring wide;
    DWORD length = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        wide.resize(static_cast<std::size_t>(required));
        const DWORD written = GetEnvironmentVariableW(name, wide.data(), required);
        if (written == 0) {
            return {};
        }
        if (written < required) {
            length = written;
            wide.resize(static_cast<std::size_t>(length));
            break;
        }
        if (written > static_cast<DWORD>(std::numeric_limits<int>::max())) {
            return {};
        }
        required = written;
    }
    if (length == 0) {
        return {};
    }
    const int byteCount = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide.data(), static_cast<int>(wide.size()), nullptr, 0,
                                              nullptr, nullptr);
    if (byteCount <= 0) {
        return {};
    }
    std::string value(static_cast<std::size_t>(byteCount), '\0');
    const int converted = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide.data(), static_cast<int>(wide.size()), value.data(),
                                              byteCount, nullptr, nullptr);
    if (converted != byteCount) {
        return {};
    }
    return value;
}

}  // namespace pickpick::win
