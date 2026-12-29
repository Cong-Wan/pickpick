// version: 1.0
// author: wilbur
// decription: 相似度核心的来源读取、版本复核与错误上报接口

#pragma once

#import "similarityResources.h"
#include "similarityCore/imageSource.h"
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace pickpick::bridge {

struct fileInstant {
    std::int64_t seconds;
    int nanoseconds;
};

struct fileStamp {
    std::uint64_t device;
    std::uint64_t inode;
    std::uint32_t fileType;
    std::uint64_t byteSize;
    std::optional<fileInstant> modified;
    std::optional<fileInstant> changed;
};

struct sourceManifest {
    std::string rootPath;
    std::uint64_t rootDevice;
    std::uint64_t rootInode;
    std::unordered_map<std::string, fileStamp> stampsByPath;
#if defined(appFlowCheck)
    std::function<void(const char*, const std::string&)> observe;
#endif
};

using failureSink = std::function<void(int code, const std::string& message, const std::string& changedPath)>;

class platformImageSource : public similarity::imageSource {
public:
    virtual void verifyBatch() = 0;
};

std::shared_ptr<platformImageSource> makePlatformSource(
    sourceManifest manifest, NSUUID *requestId, id<similarityBridgeResources> resources,
    std::function<bool()> cancelled, failureSink reportFailure);

}  // namespace pickpick::bridge
