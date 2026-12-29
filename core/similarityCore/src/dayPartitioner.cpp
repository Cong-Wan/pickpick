// version: 1.0
// author: wilbur
// decription: 按拍摄地日历日期分区照片，并确定与输入顺序无关的稳定顺序

#include "dayPartitioner.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <map>
#include <stdexcept>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

namespace pickpick::similarity {
namespace {

struct captureOrder {
    std::int64_t seconds = 0;
    int nanosecond = 0;
};

std::int64_t daysFromCivil(int year, int month, int day) {
    const std::int64_t shiftedYear = year - (month <= 2 ? 1 : 0);
    const std::int64_t era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400;
    const std::int64_t yearOfEra = shiftedYear - era * 400;
    const int shiftedMonth = month > 2 ? month - 3 : month + 9;
    const std::int64_t dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1;
    const std::int64_t dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear;
    return era * 146097 + dayOfEra - 719468;
}

// 日期缺失时没有可比较的绝对时间，日期未知的一组只按 photoId 排序
captureOrder captureOrderOf(const captureTime& captured) {
    captureOrder order;
    if (!captured.hasDate()) {
        return order;
    }
    const std::int64_t days = daysFromCivil(captured.year, captured.month, captured.day);
    order.seconds = days * 86400 + captured.hour * 3600 + captured.minute * 60 + captured.second;
    if (captured.hasUtcOffset) {
        order.seconds -= static_cast<std::int64_t>(captured.utcOffsetMinutes) * 60;
    }
    order.nanosecond = captured.nanosecond;
    return order;
}

std::string paddedNumber(int value, std::size_t width) {
    std::string digits = std::to_string(value);
    if (digits.size() < width) {
        digits.insert(0, width - digits.size(), '0');
    }
    return digits;
}

std::string dayKeyOf(const captureTime& captured) {
    if (!captured.hasDate()) {
        return {};
    }
    return paddedNumber(captured.year, 4) + '-' + paddedNumber(captured.month, 2) + '-' + paddedNumber(captured.day, 2);
}

bool earlierCapture(const photoAsset& left, const photoAsset& right) {
    const captureOrder leftOrder = captureOrderOf(left.captured);
    const captureOrder rightOrder = captureOrderOf(right.captured);
    if (leftOrder.seconds != rightOrder.seconds) {
        return leftOrder.seconds < rightOrder.seconds;
    }
    if (leftOrder.nanosecond != rightOrder.nanosecond) {
        return leftOrder.nanosecond < rightOrder.nanosecond;
    }
    return left.id < right.id;
}

void appendBatch(std::vector<dayBatch>& batches, const std::string& dayKey, std::vector<const photoAsset*>& group) {
    std::sort(group.begin(), group.end(),
              [](const photoAsset* left, const photoAsset* right) { return earlierCapture(*left, *right); });
    dayBatch batch;
    batch.dayKey = dayKey;
    batch.photos.reserve(group.size());
    for (const photoAsset* photo : group) {
        batch.photos.push_back(*photo);
        if (photo->captured.source == timeSource::fileModified) {
            ++batch.timeFallbackCount;
        }
    }
    batches.push_back(std::move(batch));
}

}  // namespace

std::vector<dayBatch> partitionByDay(const std::vector<photoAsset>& photos) {
    std::unordered_set<PhotoId> seenIds;
    seenIds.reserve(photos.size());
    for (const photoAsset& photo : photos) {
        if (!seenIds.insert(photo.id).second) {
            throw std::invalid_argument("photoId 重复: " + photo.id);
        }
    }

    std::map<std::string, std::vector<const photoAsset*>> datedPhotos;
    std::vector<const photoAsset*> undatedPhotos;
    for (const photoAsset& photo : photos) {
        const std::string dayKey = dayKeyOf(photo.captured);
        if (dayKey.empty()) {
            undatedPhotos.push_back(&photo);
        } else {
            datedPhotos[dayKey].push_back(&photo);
        }
    }

    std::vector<dayBatch> batches;
    batches.reserve(datedPhotos.size() + (undatedPhotos.empty() ? 0 : 1));
    for (auto& [dayKey, group] : datedPhotos) {
        appendBatch(batches, dayKey, group);
    }
    if (!undatedPhotos.empty()) {
        appendBatch(batches, std::string(), undatedPhotos);
    }
    return batches;
}

}  // namespace pickpick::similarity
