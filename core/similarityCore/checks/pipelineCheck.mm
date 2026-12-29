// version: 1.0
// author: wilbur
// decription: 真实照片上的端到端集成检查：乱序稳定性、取消、内存预算、来源失败、逐字节相同与重新评分

#import <Foundation/Foundation.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <map>
#include <memory>
#include <random>
#include <set>
#include <sstream>
#include <string>
#include <vector>

#include "folderScanner.h"
#include "imageIoSource.h"
#include "recordIo.h"
#include "similarityCore/similarityAnalyzer.h"

using namespace pickpick::similarity;
using namespace pickpick::eval;

namespace {

int failureCount = 0;

void check(bool condition, const std::string& message) {
    if (condition) {
        std::printf("通过: %s\n", message.c_str());
    } else {
        ++failureCount;
        std::printf("失败: %s\n", message.c_str());
    }
}

std::string number(double value) {
    char text[40];
    std::snprintf(text, sizeof(text), "%.10g", value);
    return text;
}

// 把分组快照的全部字段写成文本，用于比较两次运行是否完全一致
std::string serialize(const std::vector<dayResult>& days) {
    std::ostringstream out;
    for (const dayResult& day : days) {
        out << "day " << day.dayKey << " fallback " << day.timeFallbackCount << '\n';
        for (const PhotoId& id : day.normalMembers) {
            out << "normal " << id << '\n';
        }
        for (const similarGroup& group : day.similarGroups) {
            out << "group " << group.groupId << ' ' << number(group.minPairScore) << ' ' << group.minPairFirst << ' ' << group.minPairSecond;
            for (const PhotoId& id : group.members) {
                out << ' ' << id;
            }
            out << '\n';
        }
        for (const failedPhoto& failure : day.failures) {
            out << "failure " << failure.photoId << ' ' << failure.reason << '\n';
        }
        for (const photoSummary& photo : day.photos) {
            out << "photo " << photo.photoId << ' ' << photo.analyzed << ' ' << sourceKindName(photo.usedSource) << ' ' << photo.sourceWidth << ' '
                << photo.sourceHeight << ' ' << photo.keypoints << ' ' << photo.weakKeypoints << ' ' << number(photo.quality.exposureGood) << ' '
                << number(photo.quality.medianLuma) << ' ' << photo.quality.activeCells << ' ' << number(photo.quality.sharpness) << '\n';
        }
        for (const pairRecord& record : day.pairs) {
            const pairEvidence& evidence = record.evidence;
            out << "pair " << record.first << ' ' << record.second << ' ' << verdictName(record.decision.verdict) << ' '
                << reasonName(record.decision.reason) << ' ' << number(record.decision.score) << ' ' << number(record.decision.evidenceWeight) << ' '
                << evidence.identicalSource << ' ' << evidence.weakTextureUsed << ' ' << evidence.available << ' '
                << number(evidence.layout.colorSimilarity) << ' ' << number(evidence.layout.gradientSimilarity) << ' '
                << geometryStatusName(evidence.geometry.status) << ' ' << geometryFailureName(evidence.geometry.failure) << ' '
                << evidence.geometry.matches << ' ' << evidence.geometry.inliers << ' ' << number(evidence.geometry.inlierRatio) << ' '
                << evidence.geometry.gridCells << ' ' << number(evidence.geometry.hullArea) << ' ' << number(evidence.geometry.medianError) << ' '
                << number(evidence.geometry.scale) << ' ' << number(evidence.geometry.angleDegrees) << ' ' << number(evidence.geometry.overlap) << ' '
                << evidence.geometry.trusted << ' ' << evidence.structure.available << ' ' << number(evidence.structure.meanSsim) << ' '
                << number(evidence.structure.minCoarseSsim) << ' ' << evidence.structure.coarseWindows << ' ' << evidence.structure.lowCoarseWindows
                << ' ' << number(evidence.structure.minFineSsim) << ' ' << evidence.structure.fineWindows << ' '
                << evidence.structure.skippedCoarseWindows << '\n';
        }
    }
    return out.str();
}

std::string groupSummary(const std::vector<dayResult>& days) {
    std::ostringstream out;
    for (const dayResult& day : days) {
        out << day.dayKey << ':';
        for (const similarGroup& group : day.similarGroups) {
            out << ' ' << group.groupId << '[';
            for (const PhotoId& id : group.members) {
                out << id << ' ';
            }
            out << ']';
        }
        out << '\n';
    }
    return out.str();
}

analysisResult runAnalysis(const std::vector<photoAsset>& photos, const analysisConfig& config, cancelToken* cancel = nullptr,
                           progressCallback progress = nullptr) {
    analysisRequest request;
    request.photos = photos;
    request.config = config;
    request.source = std::make_shared<imageIoSource>();
    request.cancel = cancel;
    request.progress = std::move(progress);
    return analyze(request);
}

// 每个 photoId 恰好出现一次；相似组内任意两张照片的判定都是 similar
bool groupsAreConsistent(const std::vector<dayResult>& days, std::string& problem) {
    for (const dayResult& day : days) {
        std::map<PhotoId, int> occurrences;
        for (const PhotoId& id : day.normalMembers) {
            occurrences[id] += 1;
        }
        for (const similarGroup& group : day.similarGroups) {
            for (const PhotoId& id : group.members) {
                occurrences[id] += 1;
            }
        }
        for (const auto& [id, count] : occurrences) {
            if (count != 1) {
                problem = "照片 " + id + " 出现 " + std::to_string(count) + " 次";
                return false;
            }
        }
        std::map<std::pair<PhotoId, PhotoId>, const pairRecord*> lookup;
        for (const pairRecord& record : day.pairs) {
            lookup[{record.first, record.second}] = &record;
        }
        for (const similarGroup& group : day.similarGroups) {
            double lowest = 2.0;
            for (std::size_t left = 0; left < group.members.size(); ++left) {
                for (std::size_t right = left + 1; right < group.members.size(); ++right) {
                    const PhotoId& first = group.members[left] < group.members[right] ? group.members[left] : group.members[right];
                    const PhotoId& second = group.members[left] < group.members[right] ? group.members[right] : group.members[left];
                    const auto found = lookup.find({first, second});
                    if (found == lookup.end() || found->second->decision.verdict != pairVerdict::similar) {
                        problem = "组 " + group.groupId + " 内 " + first + " 与 " + second + " 的判定不是 similar";
                        return false;
                    }
                    lowest = std::min(lowest, found->second->decision.score);
                }
            }
            if (std::fabs(lowest - group.minPairScore) > 1e-9) {
                problem = "组 " + group.groupId + " 的最低分与成员照片对不一致";
                return false;
            }
        }
    }
    return true;
}

}  // namespace

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        if (argc < 2 || argc > 3 || !argv[1][0]) {
            std::fprintf(stderr, "Usage: pipelineCheck <sample-directory> [count]\n");
            return 2;
        }
        const std::string folder = argv[1];
        const std::size_t photoCount = argc > 2 ? std::stoul(argv[2]) : 12;

        scanResult scanned = scanFolder(folder, scanOptions{});
        if (scanned.photos.size() < photoCount) {
            std::printf("失败: 文件夹中的照片不足 %zu 张\n", photoCount);
            return 1;
        }
        std::sort(scanned.photos.begin(), scanned.photos.end(), [](const photoAsset& left, const photoAsset& right) { return left.id < right.id; });
        std::vector<photoAsset> photos(scanned.photos.begin(), scanned.photos.begin() + static_cast<std::ptrdiff_t>(photoCount));
        std::printf("照片 %zu 张，来源 %s\n", photos.size(), folder.c_str());

        analysisConfig config;
        const analysisResult baseline = runAnalysis(photos, config);
        const std::string baselineText = serialize(baseline.days);
        std::string problem;
        check(groupsAreConsistent(baseline.days, problem), "基线分组：每个照片恰好出现一次，组内任意两张均 similar" + (problem.empty() ? "" : "（" + problem + "）"));

        std::vector<photoAsset> shuffled = photos;
        std::mt19937 generator(20261222);
        std::shuffle(shuffled.begin(), shuffled.end(), generator);
        const analysisResult shuffledResult = runAnalysis(shuffled, config);
        check(serialize(shuffledResult.days) == baselineText, "输入乱序后结果与基线完全一致");

        analysisConfig tinyBudget = config;
        tinyBudget.execution.memoryBudgetBytes = 4ull * 1024 * 1024;
        tinyBudget.execution.tilePhotos = 2;
        const analysisResult tiledResult = runAnalysis(photos, tinyBudget);
        check(serialize(tiledResult.days) == baselineText, "内存预算 4 MB、分块 2 张时结果与基线完全一致");

        {
            cancelToken cancel;
            cancel.cancel();
            bool cancelled = false;
            try {
                runAnalysis(photos, config, &cancel);
            } catch (const analysisCancelled&) {
                cancelled = true;
            }
            check(cancelled, "开始前取消时抛出 analysisCancelled");
        }
        {
            cancelToken cancel;
            std::size_t callbacks = 0;
            bool cancelled = false;
            try {
                runAnalysis(photos, config, &cancel, [&](const analysisProgress& progress) {
                    ++callbacks;
                    if (progress.photosDone > 0) {
                        cancel.cancel();
                    }
                });
            } catch (const analysisCancelled&) {
                cancelled = true;
            }
            check(cancelled && callbacks > 0, "特征提取完成后取消时抛出 analysisCancelled，不返回部分结果");
        }

        {
            std::vector<photoAsset> withClone = photos;
            photoAsset clone = photos.front();
            clone.id = photos.front().id + "-copy";
            for (sourceFile& file : clone.files) {
                file.contentDigest = "digest-" + file.path;
            }
            for (photoAsset& photo : withClone) {
                if (photo.id == photos.front().id) {
                    for (sourceFile& file : photo.files) {
                        file.contentDigest = "digest-" + file.path;
                    }
                }
            }
            withClone.push_back(clone);
            const analysisResult cloneResult = runAnalysis(withClone, config);
            bool found = false;
            for (const dayResult& day : cloneResult.days) {
                for (const pairRecord& record : day.pairs) {
                    const bool isClonePair = (record.first == photos.front().id && record.second == clone.id) ||
                                             (record.first == clone.id && record.second == photos.front().id);
                    if (isClonePair) {
                        found = record.decision.verdict == pairVerdict::similar && record.decision.reason == pairReason::identicalSource &&
                                record.decision.score == 1.0;
                    }
                }
            }
            check(found, "源文件摘要完全对应的两张照片直接判为 similar，原因为 identicalSource");
        }

        {
            std::vector<photoAsset> withBroken = photos;
            photoAsset broken = photos.back();
            broken.id = photos.back().id + "-broken";
            broken.files = {sourceFile{folder + "/not-exist.jpg", false, 0, 0, {}, 0, 0, 1}};
            withBroken.push_back(broken);
            const analysisResult brokenResult = runAnalysis(withBroken, config);
            bool listedAsFailure = false;
            bool inNormalGroup = false;
            bool pairsUnavailable = true;
            for (const dayResult& day : brokenResult.days) {
                for (const failedPhoto& failure : day.failures) {
                    listedAsFailure = listedAsFailure || failure.photoId == broken.id;
                }
                inNormalGroup = inNormalGroup || std::find(day.normalMembers.begin(), day.normalMembers.end(), broken.id) != day.normalMembers.end();
                for (const pairRecord& record : day.pairs) {
                    if (record.first == broken.id || record.second == broken.id) {
                        pairsUnavailable = pairsUnavailable && record.decision.verdict == pairVerdict::unavailable &&
                                           record.decision.reason == pairReason::sourceUnavailable;
                    }
                }
            }
            check(listedAsFailure && inNormalGroup && pairsUnavailable, "来源不可读的照片计入失败、进入正常组，相关照片对为 unavailable");
        }

        {
            std::vector<photoAsset> undated = photos;
            for (std::size_t index = 0; index < 3; ++index) {
                photoAsset copy = photos[index];
                copy.id = photos[index].id + "-undated";
                copy.captured = captureTime{};
                undated.push_back(copy);
            }
            const analysisResult undatedResult = runAnalysis(undated, config);
            bool foundDay = false;
            bool consistent = true;
            for (const dayResult& day : undatedResult.days) {
                if (!day.dayKey.empty()) {
                    continue;
                }
                foundDay = true;
                consistent = consistent && day.similarGroups.empty() && day.pairs.empty() && day.normalMembers.size() == 3;
                for (const PhotoId& id : day.normalMembers) {
                    consistent = consistent && id.size() > 8 && id.substr(id.size() - 8) == "-undated";
                }
            }
            check(foundDay && consistent, "日期未知的照片归入日期未知的正常组，不产生照片对和相似组");
        }

        {
            std::ostringstream csv;
            writePairCsvHeader(csv);
            for (const dayResult& day : baseline.days) {
                for (const pairRecord& record : day.pairs) {
                    writePairCsvRow(csv, record);
                }
            }
            std::istringstream input(csv.str());
            std::vector<pairRecord> records;
            std::string error;
            const bool parsed = readPairCsv(input, records, error);
            const std::vector<dayResult> replayed = parsed ? rescore(photos, records, config) : std::vector<dayResult>{};
            check(parsed && groupSummary(replayed) == groupSummary(baseline.days), "照片对记录经 CSV 往返后重新评分，分组与基线一致" + (parsed ? "" : "（" + error + "）"));

            analysisConfig strict = config;
            strict.fusion.mergeThreshold = 1.0;
            const std::vector<dayResult> strictDays = rescore(photos, records, strict);
            bool anyGroup = false;
            for (const dayResult& day : strictDays) {
                anyGroup = anyGroup || !day.similarGroups.empty();
            }
            check(!anyGroup, "合并阈值提高到 1.0 后不产生相似组");
        }

        if (failureCount == 0) {
            std::printf("全部通过\n");
            return 0;
        }
        std::printf("失败 %d 项\n", failureCount);
        return 1;
    }
}
