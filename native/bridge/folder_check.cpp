// version: 1.0
// author: wilbur
// decription: 只读分析一个顶层相册，打印分组，不移动文件

#include "c_api.h"

#include <chrono>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace {

class byteWriter {
public:
    void u32(std::uint32_t value) { write(value); }
    void u64(std::uint64_t value) { write(value); }
    void i32(std::int32_t value) { write(static_cast<std::uint32_t>(value)); }
    void text(const std::string& value) {
        u32(static_cast<std::uint32_t>(value.size()));
        bytes_.insert(bytes_.end(), value.begin(), value.end());
    }
    const std::vector<std::uint8_t>& bytes() const { return bytes_; }

private:
    template <typename T>
    void write(T value) {
        const std::size_t offset = bytes_.size();
        bytes_.resize(offset + sizeof(T));
        std::memcpy(bytes_.data() + offset, &value, sizeof(T));
    }

    std::vector<std::uint8_t> bytes_;
};

struct listedFile {
    std::filesystem::path path;
    std::string utf8;
    bool raw = false;
    std::uint64_t bytes = 0;
};

struct listedPhoto {
    std::string id;
    std::string key;
    std::vector<listedFile> files;
    int year = 0;
    int month = 0;
    int day = 0;
    int hour = 0;
    int minute = 0;
    int second = 0;
    int timeSource = 4;
};

std::string lowerAscii(std::string text) {
    for (char& item : text) {
        if (item >= 'A' && item <= 'Z') {
            item = static_cast<char>(item - 'A' + 'a');
        }
    }
    return text;
}

std::string utf8Of(const std::filesystem::path& path) {
    const std::u8string bytes = path.u8string();
    return std::string(reinterpret_cast<const char*>(bytes.data()), bytes.size());
}

bool isJpeg(const std::string& extension) {
    return extension == ".jpg" || extension == ".jpeg";
}

bool isRaw(const std::string& extension) {
    return extension == ".rw2" || extension == ".cr2";
}

std::uint16_t read16(const std::uint8_t* data, bool little) {
    if (little) {
        return static_cast<std::uint16_t>(data[0] | (data[1] << 8));
    }
    return static_cast<std::uint16_t>((data[0] << 8) | data[1]);
}

std::uint32_t read32(const std::uint8_t* data, bool little) {
    if (little) {
        return static_cast<std::uint32_t>(data[0] | (data[1] << 8) | (data[2] << 16) | (data[3] << 24));
    }
    return (static_cast<std::uint32_t>(data[0]) << 24) | (static_cast<std::uint32_t>(data[1]) << 16) |
           (static_cast<std::uint32_t>(data[2]) << 8) | data[3];
}

bool parseClock(const std::string& text, int& year, int& month, int& day, int& hour, int& minute, int& second) {
    if (text.size() < 19 || text[4] != ':' || text[7] != ':' || text[10] != ' ' || text[13] != ':' || text[16] != ':') {
        return false;
    }
    try {
        year = std::stoi(text.substr(0, 4));
        month = std::stoi(text.substr(5, 2));
        day = std::stoi(text.substr(8, 2));
        hour = std::stoi(text.substr(11, 2));
        minute = std::stoi(text.substr(14, 2));
        second = std::stoi(text.substr(17, 2));
    } catch (const std::exception&) {
        return false;
    }
    return year > 0 && month >= 1 && month <= 12 && day >= 1 && day <= 31;
}

std::string asciiAt(const std::vector<std::uint8_t>& tiff, std::uint32_t offset, std::uint32_t count) {
    if (count == 0 || offset > tiff.size() || count > tiff.size() - offset) {
        return {};
    }
    std::string text(reinterpret_cast<const char*>(tiff.data() + offset), count);
    const std::size_t end = text.find('\0');
    if (end != std::string::npos) {
        text.resize(end);
    }
    return text;
}

void readIfd(const std::vector<std::uint8_t>& tiff, std::uint32_t offset, bool little, int depth, std::string& original, std::string& fallback) {
    if (depth > 2 || offset > tiff.size() || tiff.size() - offset < 2) {
        return;
    }
    const std::uint16_t count = read16(tiff.data() + offset, little);
    const std::uint64_t body = 2ull + static_cast<std::uint64_t>(count) * 12ull;
    if (body > tiff.size() - offset) {
        return;
    }
    std::uint32_t exifOffset = 0;
    for (std::uint16_t index = 0; index < count; ++index) {
        const std::uint8_t* entry = tiff.data() + offset + 2 + index * 12;
        const std::uint16_t tag = read16(entry, little);
        const std::uint16_t type = read16(entry + 2, little);
        const std::uint32_t values = read32(entry + 4, little);
        const std::uint32_t slot = read32(entry + 8, little);
        if (tag == 0x8769 && type == 4 && values == 1) {
            exifOffset = slot;
        }
        if (type == 2 && (tag == 0x9003 || tag == 0x0132)) {
            const std::uint32_t textOffset = values <= 4 ? static_cast<std::uint32_t>(entry + 8 - tiff.data()) : slot;
            const std::string text = asciiAt(tiff, textOffset, values);
            if (tag == 0x9003) {
                original = text;
            } else if (fallback.empty()) {
                fallback = text;
            }
        }
    }
    if (exifOffset != 0) {
        readIfd(tiff, exifOffset, little, depth + 1, original, fallback);
    }
}

bool exifClock(const std::filesystem::path& path, int& year, int& month, int& day, int& hour, int& minute, int& second) {
    std::ifstream input(path, std::ios::binary);
    if (!input) {
        return false;
    }
    std::vector<std::uint8_t> file(std::istreambuf_iterator<char>(input), {});
    if (file.size() < 4 || file[0] != 0xFF || file[1] != 0xD8) {
        return false;
    }
    std::size_t cursor = 2;
    std::vector<std::uint8_t> tiff;
    while (cursor + 4 < file.size()) {
        if (file[cursor] != 0xFF) {
            break;
        }
        const std::uint8_t marker = file[cursor + 1];
        if (marker == 0xD9 || marker == 0xDA) {
            break;
        }
        const std::uint16_t segment = static_cast<std::uint16_t>((file[cursor + 2] << 8) | file[cursor + 3]);
        if (segment < 2 || cursor + 2 + segment > file.size()) {
            break;
        }
        if (marker == 0xE1 && segment > 8) {
            const std::uint8_t* payload = file.data() + cursor + 4;
            if (std::memcmp(payload, "Exif\0\0", 6) == 0) {
                const std::size_t begin = cursor + 10;
                const std::size_t end = cursor + 2 + segment;
                tiff.assign(file.begin() + static_cast<std::ptrdiff_t>(begin), file.begin() + static_cast<std::ptrdiff_t>(end));
                break;
            }
        }
        cursor += 2 + segment;
    }
    if (tiff.size() < 8) {
        return false;
    }
    const bool little = tiff[0] == 'I' && tiff[1] == 'I';
    const bool big = tiff[0] == 'M' && tiff[1] == 'M';
    if (!little && !big) {
        return false;
    }
    if (read16(tiff.data() + 2, little) != 42) {
        return false;
    }
    std::string original;
    std::string fallback;
    readIfd(tiff, read32(tiff.data() + 4, little), little, 0, original, fallback);
    const std::string& chosen = !original.empty() ? original : fallback;
    return parseClock(chosen, year, month, day, hour, minute, second);
}

bool modifiedClock(const std::filesystem::path& path, int& year, int& month, int& day, int& hour, int& minute, int& second) {
    std::error_code error;
    const auto stamp = std::filesystem::last_write_time(path, error);
    if (error) {
        return false;
    }
    const auto system = std::chrono::clock_cast<std::chrono::system_clock>(stamp);
    const std::time_t seconds = std::chrono::system_clock::to_time_t(system);
    std::tm local{};
    if (localtime_s(&local, &seconds) != 0) {
        return false;
    }
    year = local.tm_year + 1900;
    month = local.tm_mon + 1;
    day = local.tm_mday;
    hour = local.tm_hour;
    minute = local.tm_min;
    second = local.tm_sec;
    return year > 0;
}

std::string copied(int (*copy)(const pickpick_analyze_handle*, int, char*, size_t), const pickpick_analyze_handle* handle, int index) {
    char buffer[512];
    buffer[0] = '\0';
    if (copy(handle, index, buffer, sizeof(buffer)) != 0) {
        return {};
    }
    return buffer;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc != 2) {
        std::cerr << "用法: folderCheck <相册目录>\n";
        return 2;
    }
    const std::filesystem::path root(argv[1]);
    std::vector<listedPhoto> photos;
    for (const std::filesystem::directory_entry& entry : std::filesystem::directory_iterator(root)) {
        if (!entry.is_regular_file()) {
            continue;
        }
        const std::string extension = lowerAscii(entry.path().extension().string());
        if (!isJpeg(extension) && !isRaw(extension)) {
            continue;
        }
        const std::string key = lowerAscii(entry.path().stem().string());
        listedPhoto* photo = nullptr;
        for (listedPhoto& item : photos) {
            if (item.key == key) {
                photo = &item;
                break;
            }
        }
        if (photo == nullptr) {
            photos.push_back(listedPhoto{});
            photo = &photos.back();
            photo->key = key;
            photo->id = entry.path().stem().string();
        }
        listedFile file;
        file.path = entry.path();
        file.utf8 = utf8Of(entry.path());
        file.raw = isRaw(extension);
        file.bytes = static_cast<std::uint64_t>(entry.file_size());
        if (!file.raw) {
            photo->id = entry.path().stem().string();
        }
        photo->files.push_back(std::move(file));
    }

    int jpegCount = 0;
    int rawCount = 0;
    int exifCount = 0;
    for (listedPhoto& photo : photos) {
        const listedFile* jpeg = nullptr;
        for (const listedFile& file : photo.files) {
            if (file.raw) {
                ++rawCount;
            } else {
                ++jpegCount;
                jpeg = &file;
            }
        }
        const listedFile* clockFile = jpeg != nullptr ? jpeg : &photo.files.front();
        if (jpeg != nullptr && exifClock(jpeg->path, photo.year, photo.month, photo.day, photo.hour, photo.minute, photo.second)) {
            photo.timeSource = 1;
            ++exifCount;
        } else if (modifiedClock(clockFile->path, photo.year, photo.month, photo.day, photo.hour, photo.minute, photo.second)) {
            photo.timeSource = 3;
        }
    }

    byteWriter writer;
    writer.u32(0x3150504Bu);
    writer.u32(1);
    writer.u32(static_cast<std::uint32_t>(photos.size()));
    for (const listedPhoto& photo : photos) {
        writer.text(photo.id);
        writer.i32(photo.year);
        writer.i32(photo.month);
        writer.i32(photo.day);
        writer.i32(photo.hour);
        writer.i32(photo.minute);
        writer.i32(photo.second);
        writer.i32(0);
        writer.i32(0);
        writer.i32(0);
        writer.u32(static_cast<std::uint32_t>(photo.timeSource));
        writer.u32(static_cast<std::uint32_t>(photo.files.size()));
        for (const listedFile& file : photo.files) {
            writer.text(file.utf8);
            writer.u32(file.raw ? 1u : 0u);
            writer.u64(file.bytes);
            writer.u64(1);
            writer.i32(0);
            writer.i32(0);
            writer.i32(1);
        }
    }

    const pickpick_matcher_probe_result probe = pickpick_matcher_probe();
    std::cout << "照片 " << photos.size() << "  JPEG " << jpegCount << "  RAW " << rawCount << "  EXIF日期 " << exifCount << "\n";
    std::cout << "匹配器 " << (probe.cuda_selected ? "CUDA " : "CPU ") << probe.device_name << "\n";
    if (probe.failure_reason[0] != '\0') {
        std::cout << "匹配器说明 " << probe.failure_reason << "\n";
    }
    std::cout.flush();

    const auto started = std::chrono::steady_clock::now();
    const std::string libraryId = utf8Of(root.filename());
    pickpick_analyze_handle* handle = pickpick_analyze_start(writer.bytes().data(), writer.bytes().size(), libraryId.c_str());
    pickpick_analyze_result result{};
    const int waited = pickpick_analyze_wait(handle, &result);
    const auto elapsed = std::chrono::duration_cast<std::chrono::seconds>(std::chrono::steady_clock::now() - started).count();
    std::cout << "等待 " << waited << "  错误码 " << result.code << "  用时秒 " << elapsed << "\n";
    std::cout << "消息 " << result.message << "\n";
    const int days = pickpick_result_day_count(handle);
    std::cout << "日期数 " << days << "\n";
    for (int day = 0; day < days; ++day) {
        char dayKey[32];
        dayKey[0] = '\0';
        pickpick_result_copy_day_key(handle, day, dayKey, sizeof(dayKey));
        const int similar = pickpick_result_similar_count(handle, day);
        const int normal = pickpick_result_normal_count(handle, day);
        const int failures = pickpick_result_failure_count(handle, day);
        std::cout << "日期 " << dayKey << "  相似组 " << similar << "  正常 " << normal << "  失败 " << failures << "\n";
        for (int group = 0; group < similar; ++group) {
            const int members = pickpick_result_similar_member_count(handle, day, group);
            std::cout << "  组 " << group << "  张数 " << members << " ";
            for (int member = 0; member < members; ++member) {
                char id[256];
                id[0] = '\0';
                pickpick_result_copy_similar_member(handle, day, group, member, id, sizeof(id));
                std::cout << id << " ";
            }
            std::cout << "\n";
        }
        for (int index = 0; index < failures; ++index) {
            char id[256];
            char reason[512];
            id[0] = '\0';
            reason[0] = '\0';
            pickpick_result_copy_failure(handle, day, index, id, sizeof(id), reason, sizeof(reason));
            std::cout << "  失败 " << id << " " << reason << "\n";
        }
    }
    for (int which = 0; which < 5; ++which) {
        char fingerprint[128];
        fingerprint[0] = '\0';
        if (pickpick_result_copy_fingerprint(handle, which, fingerprint, sizeof(fingerprint)) == 0) {
            std::cout << "指纹 " << which << " " << fingerprint << "\n";
        }
    }
    pickpick_analyze_release(handle);
    return result.code == 0 || result.code == 5 ? 0 : 1;
}
