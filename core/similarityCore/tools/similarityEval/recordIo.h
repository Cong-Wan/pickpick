// version: 1.0
// author: wilbur
// decription: 照片对记录与分组结果的读写、枚举名称与配置覆盖

#pragma once

#include <iosfwd>
#include <string>
#include <vector>

#include "similarityCore/analysisConfig.h"
#include "similarityCore/dayResult.h"
#include "similarityCore/pairRecord.h"

namespace pickpick::eval {

const char* verdictName(pickpick::similarity::pairVerdict verdict);
const char* reasonName(pickpick::similarity::pairReason reason);
const char* geometryStatusName(pickpick::similarity::geometryStatus status);
const char* geometryFailureName(pickpick::similarity::geometryFailure failure);
const char* stepStateName(pickpick::similarity::stepState state);
const char* sourceKindName(pickpick::similarity::sourceKind kind);
bool parseSourceKind(const std::string& name, pickpick::similarity::sourceKind& kind);

// 照片对记录的 CSV。列顺序固定，首行为列名。
void writePairCsvHeader(std::ostream& out);
void writePairCsvRow(std::ostream& out, const pickpick::similarity::pairRecord& record);
bool readPairCsv(std::istream& in, std::vector<pickpick::similarity::pairRecord>& records, std::string& error);

// 单图摘要的 CSV
void writePhotoCsv(std::ostream& out, const std::vector<pickpick::similarity::dayResult>& days);

struct resultHeader {
    std::string algorithmVersion;
    std::string featureFingerprint;
    std::string evidenceFingerprint;
    std::string configFingerprint;
};

// 分组快照的 JSON
void writeGroupsJson(std::ostream& out, const resultHeader& header, const std::vector<pickpick::similarity::dayResult>& days);

// 全部可覆盖的配置键
std::vector<std::string> configKeys();

// 把 "节.字段=值" 形式的覆盖项写入配置。键未知或值无法解析时返回假并写入 error。
bool applyConfigOverride(pickpick::similarity::analysisConfig& config, const std::string& key, const std::string& value, std::string& error);

}  // namespace pickpick::eval
