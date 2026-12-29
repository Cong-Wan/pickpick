// version: 1.2
// author: wilbur
// decription: 离线评估工具入口：扫描文件夹、运行分析、写出照片对记录与分组

#import <Foundation/Foundation.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "dayPartitioner.h"
#include "folderScanner.h"
#include "imageIoSource.h"
#include "recordIo.h"
#include "similarityCore/similarityAnalyzer.h"
#include "similarityCore/version.h"

using namespace pickpick::similarity;
using namespace pickpick::eval;

namespace {

struct options {
    std::string folder;
    std::string outDir = "similarityOut";
    std::vector<std::pair<std::string, std::string>> overrides;
    std::string forcedSource;
    std::set<std::string> ids;
    std::size_t count = 0;
    int threads = 0;
    double budgetMb = 0;
    bool digest = false;
    std::string rescorePath;
    bool listConfig = false;
    bool writeFiles = true;
    bool quiet = false;
};

void printUsage() {
    std::printf(
        "用法: similarityEval <文件夹> [选项]\n"
        "  --out <目录>          输出目录，默认 ./similarityOut\n"
        "  --set <键=值>         覆盖配置项，可重复；用 --list-config 查看全部键\n"
        "  --list-config         列出全部配置键\n"
        "  --source <种类>       强制图像来源: jpeg | rawPreview | rawDecode\n"
        "  --ids <id1,id2,...>   只分析指定照片\n"
        "  --count <n>           只分析按日期、时间、ID 排序后的前 n 张\n"
        "  --threads <n>         照片对比较线程数\n"
        "  --budget-mb <n>       特征内存预算（MB）\n"
        "  --digest              计算文件 SHA-256，用于逐字节确认相同\n"
        "  --rescore <pairs.csv> 读取已有照片对记录，只重新评分与聚类\n"
        "  --no-files            不写输出文件\n"
        "  --quiet               不打印进度\n");
}

std::vector<std::string> splitList(const std::string& text) {
    std::vector<std::string> items;
    std::string item;
    for (char character : text) {
        if (character == ',') {
            if (!item.empty()) {
                items.push_back(item);
            }
            item.clear();
        } else {
            item += character;
        }
    }
    if (!item.empty()) {
        items.push_back(item);
    }
    return items;
}

bool parseArguments(int argc, const char* argv[], options& result) {
    for (int index = 1; index < argc; ++index) {
        const std::string argument = argv[index];
        auto next = [&](std::string& target) {
            if (index + 1 >= argc) {
                std::fprintf(stderr, "选项 %s 缺少取值\n", argument.c_str());
                return false;
            }
            target = argv[++index];
            return true;
        };
        std::string value;
        if (argument == "--out") {
            if (!next(result.outDir)) return false;
        } else if (argument == "--set") {
            if (!next(value)) return false;
            const std::size_t split = value.find('=');
            if (split == std::string::npos) {
                std::fprintf(stderr, "--set 需要 键=值 形式: %s\n", value.c_str());
                return false;
            }
            result.overrides.emplace_back(value.substr(0, split), value.substr(split + 1));
        } else if (argument == "--list-config") {
            result.listConfig = true;
        } else if (argument == "--source") {
            if (!next(result.forcedSource)) return false;
        } else if (argument == "--ids") {
            if (!next(value)) return false;
            for (const std::string& id : splitList(value)) {
                result.ids.insert(id);
            }
        } else if (argument == "--count") {
            if (!next(value)) return false;
            result.count = std::stoul(value);
        } else if (argument == "--threads") {
            if (!next(value)) return false;
            result.threads = std::stoi(value);
        } else if (argument == "--budget-mb") {
            if (!next(value)) return false;
            result.budgetMb = std::stod(value);
        } else if (argument == "--digest") {
            result.digest = true;
        } else if (argument == "--rescore") {
            if (!next(result.rescorePath)) return false;
        } else if (argument == "--no-files") {
            result.writeFiles = false;
        } else if (argument == "--quiet") {
            result.quiet = true;
        } else if (argument == "--help" || argument == "-h") {
            printUsage();
            return false;
        } else if (argument.rfind("--", 0) == 0) {
            std::fprintf(stderr, "未知选项: %s\n", argument.c_str());
            return false;
        } else if (result.folder.empty()) {
            result.folder = argument;
        } else {
            std::fprintf(stderr, "多余的参数: %s\n", argument.c_str());
            return false;
        }
    }
    return true;
}

std::vector<photoAsset> selectPhotos(std::vector<photoAsset> photos, const options& settings) {
    if (!settings.ids.empty()) {
        std::vector<photoAsset> selected;
        std::set<std::string> found;
        for (photoAsset& photo : photos) {
            if (settings.ids.count(photo.id) > 0) {
                found.insert(photo.id);
                selected.push_back(std::move(photo));
            }
        }
        for (const std::string& id : settings.ids) {
            if (found.count(id) == 0) {
                std::fprintf(stderr, "警告: 找不到照片 %s\n", id.c_str());
            }
        }
        photos = std::move(selected);
    }
    if (settings.count > 0 && photos.size() > settings.count) {
        std::vector<photoAsset> ordered;
        for (const dayBatch& batch : partitionByDay(photos)) {
            for (const photoAsset& photo : batch.photos) {
                ordered.push_back(photo);
            }
        }
        ordered.resize(settings.count);
        photos = std::move(ordered);
    }
    return photos;
}

void printSummary(const std::vector<dayResult>& days, double seconds) {
    std::size_t photoTotal = 0;
    std::size_t pairTotal = 0;
    for (const dayResult& day : days) {
        photoTotal += day.photos.size();
        pairTotal += day.retrieval.totalPairs > 0 ? day.retrieval.totalPairs : day.pairs.size();
    }
    if (photoTotal == 0) {
        for (const dayResult& day : days) {
            photoTotal += day.normalMembers.size();
            for (const similarGroup& group : day.similarGroups) {
                photoTotal += group.members.size();
            }
        }
    }
    std::printf("照片 %zu 张，日期 %zu 个，照片对 %zu 对，耗时 %.1f 秒\n", photoTotal, days.size(), pairTotal, seconds);

    std::map<std::string, std::size_t> verdictCounts;
    std::map<std::string, std::size_t> reasonCounts;
    for (const dayResult& day : days) {
        for (const pairRecord& record : day.pairs) {
            verdictCounts[verdictName(record.decision.verdict)] += 1;
            reasonCounts[reasonName(record.decision.reason)] += 1;
        }
    }
    std::printf("判定统计:");
    for (const char* name : {"similar", "different", "uncertain", "unavailable"}) {
        std::printf(" %s %zu", name, verdictCounts[name]);
    }
    std::printf("\n原因统计:\n");
    for (const auto& [name, count] : reasonCounts) {
        std::printf("  %-28s %zu\n", name.c_str(), count);
    }

    for (const dayResult& day : days) {
        std::printf("日期 %s：相似组 %zu 个，正常组 %zu 张，失败 %zu 张，时间回退 %zu 张\n", day.dayKey.empty() ? "未知" : day.dayKey.c_str(),
                    day.similarGroups.size(), day.normalMembers.size(), day.failures.size(), day.timeFallbackCount);
        if (day.retrieval.mode != "full") {
            std::printf("  检索 mode=%s total=%zu compared=%zu skipped=%zu candidate=%zu completion=%zu audit=%zu time=%zu layout=%zu vlad=%zu pHash=%zu index=%s/%s\n",
                        day.retrieval.mode.c_str(), day.retrieval.totalPairs, day.retrieval.comparedPairs, day.retrieval.skippedPairs,
                        day.retrieval.candidatePairs, day.retrieval.componentCompletionPairs, day.retrieval.auditPairs,
                        day.retrieval.timePairs, day.retrieval.layoutPairs, day.retrieval.vladPairs, day.retrieval.pHashPairs,
                        day.retrieval.indexMode.c_str(), day.retrieval.indexVersion.c_str());
            if (!day.retrieval.fallbackReason.empty()) {
                std::printf("  回退原因: %s\n", day.retrieval.fallbackReason.c_str());
            }
        }
        for (const similarGroup& group : day.similarGroups) {
            std::printf("  %s 最低分 %.3f  成员", group.groupId.c_str(), group.minPairScore);
            for (const PhotoId& member : group.members) {
                std::printf(" %s", member.c_str());
            }
            std::printf("\n");
        }
        for (const failedPhoto& failure : day.failures) {
            std::printf("  失败 %s: %s\n", failure.photoId.c_str(), failure.reason.c_str());
        }
    }
}

void writeOutputs(const options& settings, const resultHeader& header, const std::vector<dayResult>& days) {
    std::error_code code;
    std::filesystem::create_directories(settings.outDir, code);
    if (code) {
        std::fprintf(stderr, "无法创建输出目录 %s: %s\n", settings.outDir.c_str(), code.message().c_str());
        return;
    }
    const std::filesystem::path base(settings.outDir);
    {
        std::ofstream pairs(base / "pairs.csv");
        writePairCsvHeader(pairs);
        for (const dayResult& day : days) {
            for (const pairRecord& record : day.pairs) {
                writePairCsvRow(pairs, record);
            }
        }
    }
    {
        std::ofstream photos(base / "photos.csv");
        writePhotoCsv(photos, days);
    }
    {
        std::ofstream groups(base / "groups.json");
        writeGroupsJson(groups, header, days);
    }
    std::printf("输出目录: %s（pairs.csv、photos.csv、groups.json）\n", settings.outDir.c_str());
}

}  // namespace

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        options settings;
        if (!parseArguments(argc, argv, settings)) {
            return 2;
        }
        if (settings.listConfig) {
            for (const std::string& key : configKeys()) {
                std::printf("%s\n", key.c_str());
            }
            return 0;
        }
        if (settings.folder.empty()) {
            printUsage();
            return 2;
        }

        analysisConfig config;
        for (const auto& [key, value] : settings.overrides) {
            std::string error;
            if (!applyConfigOverride(config, key, value, error)) {
                std::fprintf(stderr, "%s\n", error.c_str());
                return 2;
            }
        }
        if (!settings.forcedSource.empty()) {
            sourceKind kind = sourceKind::jpeg;
            if (!parseSourceKind(settings.forcedSource, kind)) {
                std::fprintf(stderr, "未知来源种类: %s\n", settings.forcedSource.c_str());
                return 2;
            }
            config.preprocess.sourceOrder = {kind};
        }
        if (settings.threads > 0) {
            config.execution.pairThreads = settings.threads;
        }
        if (settings.budgetMb > 0) {
            config.execution.memoryBudgetBytes = static_cast<std::size_t>(settings.budgetMb * 1024 * 1024);
        }
        try {
            config.validate();
        } catch (const std::exception& error) {
            std::fprintf(stderr, "%s\n", error.what());
            return 2;
        }

        scanOptions scanSettings;
        scanSettings.digest = settings.digest;
        scanResult scanned = scanFolder(settings.folder, scanSettings);
        for (const std::string& warning : scanned.warnings) {
            std::fprintf(stderr, "警告: %s\n", warning.c_str());
        }
        std::vector<photoAsset> photos = selectPhotos(std::move(scanned.photos), settings);
        if (photos.empty()) {
            std::fprintf(stderr, "没有可分析的照片\n");
            return 1;
        }

        resultHeader header;
        header.algorithmVersion = kAlgorithmVersion;
        header.featureFingerprint = featureFingerprint(config);
        header.evidenceFingerprint = evidenceFingerprint(config);
        header.configFingerprint = configFingerprint(config);

        const auto started = std::chrono::steady_clock::now();
        std::vector<dayResult> days;
        try {
            if (!settings.rescorePath.empty()) {
                std::ifstream input(settings.rescorePath);
                if (!input) {
                    std::fprintf(stderr, "无法打开记录文件: %s\n", settings.rescorePath.c_str());
                    return 1;
                }
                std::vector<pairRecord> records;
                std::string error;
                if (!readPairCsv(input, records, error)) {
                    std::fprintf(stderr, "%s\n", error.c_str());
                    return 1;
                }
                std::printf("读取记录 %zu 条\n", records.size());
                days = rescore(photos, records, config);
            } else {
                analysisRequest request;
                request.photos = photos;
                request.config = config;
                request.source = std::make_shared<imageIoSource>();
                std::atomic<long long> lastPrint{0};
                if (!settings.quiet) {
                    request.progress = [&lastPrint](const analysisProgress& progress) {
                        const long long now = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
                        long long previous = lastPrint.load();
                        if (now - previous < 1000 || !lastPrint.compare_exchange_strong(previous, now)) {
                            return;
                        }
                        std::fprintf(stderr, "\r日期 %zu/%zu  照片 %zu/%zu  照片对 %zu/%zu", progress.daysDone, progress.daysTotal, progress.photosDone,
                                     progress.photosTotal, progress.pairsDone, progress.pairsTotal);
                        std::fflush(stderr);
                    };
                }
                const analysisResult result = analyze(request);
                days = std::move(result.days);
                if (!settings.quiet) {
                    std::fprintf(stderr, "\r%40s\r", "");
                }
            }
        } catch (const std::exception& error) {
            std::fprintf(stderr, "分析失败: %s\n", error.what());
            return 1;
        }
        const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();

        printSummary(days, seconds);
        if (settings.writeFiles) {
            writeOutputs(settings, header, days);
        }
        return 0;
    }
}
