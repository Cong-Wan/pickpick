// version: 1.0
// author: wilbur
// decription: 在 UTF-8 码点边界截取前缀，避免按字节截断半个字符

#pragma once

#include <cstddef>
#include <string>
#include <string_view>

namespace pickpick::win {

// 输入须为合法 UTF-8。返回不超过 maxBytes 的最长合法前缀字节数。
inline std::size_t utf8PrefixLength(const std::string_view value, std::size_t maxBytes) {
    if (value.size() <= maxBytes) {
        return value.size();
    }
    std::size_t length = maxBytes;
    while (length > 0 && (static_cast<unsigned char>(value[length]) & 0xC0u) == 0x80u) {
        --length;
    }
    return length;
}

inline std::string utf8Prefix(const std::string_view value, std::size_t maxBytes) {
    return std::string(value.substr(0, utf8PrefixLength(value, maxBytes)));
}

}  // namespace pickpick::win
