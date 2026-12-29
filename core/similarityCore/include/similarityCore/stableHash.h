// version: 1.0
// author: wilbur
// decription: 稳定的 64 位哈希，用于分组 ID、随机种子与配置指纹

#pragma once

#include <cstdint>
#include <string>
#include <string_view>

namespace pickpick::similarity {

inline constexpr std::uint64_t kFnvOffsetBasis = 14695981039346656037ull;
inline constexpr std::uint64_t kFnvPrime = 1099511628211ull;

inline std::uint64_t fnv1a64(std::string_view text, std::uint64_t seed = kFnvOffsetBasis) {
    std::uint64_t hash = seed;
    for (unsigned char byte : text) {
        hash ^= byte;
        hash *= kFnvPrime;
    }
    return hash;
}

inline std::uint64_t fnv1a64(std::uint64_t value, std::uint64_t seed = kFnvOffsetBasis) {
    std::uint64_t hash = seed;
    for (int shift = 0; shift < 64; shift += 8) {
        hash ^= (value >> shift) & 0xffu;
        hash *= kFnvPrime;
    }
    return hash;
}

inline std::string hex16(std::uint64_t value) {
    static constexpr char kDigits[] = "0123456789abcdef";
    std::string text(16, '0');
    for (int index = 15; index >= 0; --index) {
        text[static_cast<std::size_t>(index)] = kDigits[value & 0xfu];
        value >>= 4;
    }
    return text;
}

}  // namespace pickpick::similarity
