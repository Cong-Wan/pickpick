// version: 1.1
// author: wilbur
// decription: 照片对记录与分组结果的读写实现

#include "recordIo.h"

#include <cstdio>
#include <functional>
#include <map>
#include <ostream>
#include <istream>
#include <sstream>
#include <utility>

namespace pickpick::eval {
namespace {

using pickpick::similarity::analysisConfig;
using pickpick::similarity::dayResult;
using pickpick::similarity::geometryFailure;
using pickpick::similarity::geometryStatus;
using pickpick::similarity::pairReason;
using pickpick::similarity::pairRecord;
using pickpick::similarity::pairVerdict;
using pickpick::similarity::sourceKind;
using pickpick::similarity::stepState;

template <class Enum>
using nameTable = std::vector<std::pair<const char*, Enum>>;

template <class Enum>
const char* nameOf(const nameTable<Enum>& table, Enum value) {
    for (const auto& [name, item] : table) {
        if (item == value) {
            return name;
        }
    }
    return "unknown";
}

template <class Enum>
bool valueOf(const nameTable<Enum>& table, const std::string& name, Enum& value) {
    for (const auto& [itemName, item] : table) {
        if (name == itemName) {
            value = item;
            return true;
        }
    }
    return false;
}

const nameTable<pairVerdict>& verdictTable() {
    static const nameTable<pairVerdict> table = {{"similar", pairVerdict::similar},
                                                {"different", pairVerdict::different},
                                                {"uncertain", pairVerdict::uncertain},
                                                {"unavailable", pairVerdict::unavailable},
                                                {"skipped", pairVerdict::skipped}};
    return table;
}

const nameTable<pairReason>& reasonTable() {
    static const nameTable<pairReason> table = {
        {"identicalSource", pairReason::identicalSource},
        {"fusedScore", pairReason::fusedScore},
        {"layoutConflict", pairReason::layoutConflict},
        {"insufficientCoverage", pairReason::insufficientCoverage},
        {"transformOutOfRange", pairReason::transformOutOfRange},
        {"localStructureConflict", pairReason::localStructureConflict},
        {"insufficientMatches", pairReason::insufficientMatches},
        {"concentratedKeypoints", pairReason::concentratedKeypoints},
        {"unstableGeometry", pairReason::unstableGeometry},
        {"insufficientOverlapDetail", pairReason::insufficientOverlapDetail},
        {"insufficientEvidence", pairReason::insufficientEvidence},
        {"sourceUnavailable", pairReason::sourceUnavailable},
        {"computeFailed", pairReason::computeFailed},
        {"candidateSkipped", pairReason::candidateSkipped}};
    return table;
}

const nameTable<geometryStatus>& geometryStatusTable() {
    static const nameTable<geometryStatus> table = {{"notAttempted", geometryStatus::notAttempted},
                                                    {"noModel", geometryStatus::noModel},
                                                    {"modelFound", geometryStatus::modelFound}};
    return table;
}

const nameTable<geometryFailure>& geometryFailureTable() {
    static const nameTable<geometryFailure> table = {{"none", geometryFailure::none},
                                                    {"tooFewMatches", geometryFailure::tooFewMatches},
                                                    {"modelNotFound", geometryFailure::modelNotFound},
                                                    {"fewInliers", geometryFailure::fewInliers},
                                                    {"lowInlierRatio", geometryFailure::lowInlierRatio},
                                                    {"concentratedInliers", geometryFailure::concentratedInliers},
                                                    {"largeResidual", geometryFailure::largeResidual},
                                                    {"scaleOutOfRange", geometryFailure::scaleOutOfRange},
                                                    {"rotationOutOfRange", geometryFailure::rotationOutOfRange},
                                                    {"lowOverlap", geometryFailure::lowOverlap}};
    return table;
}

const nameTable<stepState>& stepStateTable() {
    static const nameTable<stepState> table = {{"notRun", stepState::notRun}, {"done", stepState::done}, {"failed", stepState::failed}};
    return table;
}

const nameTable<sourceKind>& sourceKindTable() {
    static const nameTable<sourceKind> table = {{"jpeg", sourceKind::jpeg}, {"rawPreview", sourceKind::rawPreview}, {"rawDecode", sourceKind::rawDecode}};
    return table;
}

std::string formatNumber(double value) {
    char text[40];
    std::snprintf(text, sizeof(text), "%.10g", value);
    return text;
}

std::string formatInt(long long value) {
    return std::to_string(value);
}

std::string formatBool(bool value) {
    return value ? "1" : "0";
}

std::string quoteCsv(const std::string& text) {
    if (text.find_first_of(",\"\n\r") == std::string::npos) {
        return text;
    }
    std::string quoted = "\"";
    for (char character : text) {
        if (character == '"') {
            quoted += '"';
        }
        quoted += character;
    }
    quoted += '"';
    return quoted;
}

std::vector<std::string> splitCsv(const std::string& line) {
    std::vector<std::string> cells;
    std::string cell;
    bool quoted = false;
    for (std::size_t index = 0; index < line.size(); ++index) {
        const char character = line[index];
        if (quoted) {
            if (character == '"') {
                if (index + 1 < line.size() && line[index + 1] == '"') {
                    cell += '"';
                    ++index;
                } else {
                    quoted = false;
                }
            } else {
                cell += character;
            }
        } else if (character == '"') {
            quoted = true;
        } else if (character == ',') {
            cells.push_back(cell);
            cell.clear();
        } else if (character != '\r') {
            cell += character;
        }
    }
    cells.push_back(cell);
    return cells;
}

using extractor = std::function<std::string(const pairRecord&)>;

const std::vector<std::pair<std::string, extractor>>& pairColumns() {
    static const std::vector<std::pair<std::string, extractor>> columns = {
        {"first", [](const pairRecord& record) { return record.first; }},
        {"second", [](const pairRecord& record) { return record.second; }},
        {"verdict", [](const pairRecord& record) { return verdictName(record.decision.verdict); }},
        {"reason", [](const pairRecord& record) { return reasonName(record.decision.reason); }},
        {"score", [](const pairRecord& record) { return formatNumber(record.decision.score); }},
        {"evidenceWeight", [](const pairRecord& record) { return formatNumber(record.decision.evidenceWeight); }},
        {"identicalSource", [](const pairRecord& record) { return formatBool(record.evidence.identicalSource); }},
        {"weakTextureUsed", [](const pairRecord& record) { return formatBool(record.evidence.weakTextureUsed); }},
        {"available", [](const pairRecord& record) { return formatBool(record.evidence.available); }},
        {"failureReason", [](const pairRecord& record) { return record.evidence.failureReason; }},
        {"colorSimilarity", [](const pairRecord& record) { return formatNumber(record.evidence.layout.colorSimilarity); }},
        {"gradientSimilarity", [](const pairRecord& record) { return formatNumber(record.evidence.layout.gradientSimilarity); }},
        {"colorScore", [](const pairRecord& record) { return formatNumber(record.decision.color.similarity); }},
        {"colorReliability", [](const pairRecord& record) { return formatNumber(record.decision.color.reliability); }},
        {"gradientScore", [](const pairRecord& record) { return formatNumber(record.decision.gradient.similarity); }},
        {"gradientReliability", [](const pairRecord& record) { return formatNumber(record.decision.gradient.reliability); }},
        {"localScore", [](const pairRecord& record) { return formatNumber(record.decision.local.similarity); }},
        {"localReliability", [](const pairRecord& record) { return formatNumber(record.decision.local.reliability); }},
        {"alignedScore", [](const pairRecord& record) { return formatNumber(record.decision.aligned.similarity); }},
        {"alignedReliability", [](const pairRecord& record) { return formatNumber(record.decision.aligned.reliability); }},
        {"firstExposureGood", [](const pairRecord& record) { return formatNumber(record.evidence.layout.firstQuality.exposureGood); }},
        {"firstMedianLuma", [](const pairRecord& record) { return formatNumber(record.evidence.layout.firstQuality.medianLuma); }},
        {"firstActiveCells", [](const pairRecord& record) { return formatInt(record.evidence.layout.firstQuality.activeCells); }},
        {"firstSharpness", [](const pairRecord& record) { return formatNumber(record.evidence.layout.firstQuality.sharpness); }},
        {"secondExposureGood", [](const pairRecord& record) { return formatNumber(record.evidence.layout.secondQuality.exposureGood); }},
        {"secondMedianLuma", [](const pairRecord& record) { return formatNumber(record.evidence.layout.secondQuality.medianLuma); }},
        {"secondActiveCells", [](const pairRecord& record) { return formatInt(record.evidence.layout.secondQuality.activeCells); }},
        {"secondSharpness", [](const pairRecord& record) { return formatNumber(record.evidence.layout.secondQuality.sharpness); }},
        {"geometryStatus", [](const pairRecord& record) { return geometryStatusName(record.evidence.geometry.status); }},
        {"geometryFailure", [](const pairRecord& record) { return geometryFailureName(record.evidence.geometry.failure); }},
        {"keypointsFirst", [](const pairRecord& record) { return formatInt(record.evidence.geometry.keypointsFirst); }},
        {"keypointsSecond", [](const pairRecord& record) { return formatInt(record.evidence.geometry.keypointsSecond); }},
        {"matches", [](const pairRecord& record) { return formatInt(record.evidence.geometry.matches); }},
        {"inliers", [](const pairRecord& record) { return formatInt(record.evidence.geometry.inliers); }},
        {"inlierRatio", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.inlierRatio); }},
        {"gridCells", [](const pairRecord& record) { return formatInt(record.evidence.geometry.gridCells); }},
        {"hullArea", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.hullArea); }},
        {"medianError", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.medianError); }},
        {"scale", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.scale); }},
        {"angleDegrees", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.angleDegrees); }},
        {"geometryOverlap", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.overlap); }},
        {"geometryTrusted", [](const pairRecord& record) { return formatBool(record.evidence.geometry.trusted); }},
        {"transform00", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.transform[0]); }},
        {"transform01", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.transform[1]); }},
        {"transform02", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.transform[2]); }},
        {"transform10", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.transform[3]); }},
        {"transform11", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.transform[4]); }},
        {"transform12", [](const pairRecord& record) { return formatNumber(record.evidence.geometry.transform[5]); }},
        {"structureAvailable", [](const pairRecord& record) { return formatBool(record.evidence.structure.available); }},
        {"structureOverlap", [](const pairRecord& record) { return formatNumber(record.evidence.structure.overlap); }},
        {"meanSsim", [](const pairRecord& record) { return formatNumber(record.evidence.structure.meanSsim); }},
        {"minCoarseSsim", [](const pairRecord& record) { return formatNumber(record.evidence.structure.minCoarseSsim); }},
        {"coarseWindows", [](const pairRecord& record) { return formatInt(record.evidence.structure.coarseWindows); }},
        {"lowCoarseWindows", [](const pairRecord& record) { return formatInt(record.evidence.structure.lowCoarseWindows); }},
        {"minFineSsim", [](const pairRecord& record) { return formatNumber(record.evidence.structure.minFineSsim); }},
        {"fineWindows", [](const pairRecord& record) { return formatInt(record.evidence.structure.fineWindows); }},
        {"lowFineWindows", [](const pairRecord& record) { return formatInt(record.evidence.structure.lowFineWindows); }},
        {"changedArea", [](const pairRecord& record) { return formatNumber(record.evidence.structure.changedArea); }},
        {"coarseChangedArea", [](const pairRecord& record) { return formatNumber(record.evidence.structure.coarseChangedArea); }},
        {"coarseMeanSsim", [](const pairRecord& record) { return formatNumber(record.evidence.structure.coarseMeanSsim); }},
        {"coarseMinSsim", [](const pairRecord& record) { return formatNumber(record.evidence.structure.coarseMinSsim); }},
        {"coarseScaleWindows", [](const pairRecord& record) { return formatInt(record.evidence.structure.coarseScaleWindows); }},
        {"skippedCoarseWindows", [](const pairRecord& record) { return formatInt(record.evidence.structure.skippedCoarseWindows); }},
        {"luminanceGain", [](const pairRecord& record) { return formatNumber(record.evidence.structure.luminanceGain); }},
        {"luminanceOffset", [](const pairRecord& record) { return formatNumber(record.evidence.structure.luminanceOffset); }},
        {"stepPreparation", [](const pairRecord& record) { return stepStateName(record.evidence.steps.preparation); }},
        {"stepMatching", [](const pairRecord& record) { return stepStateName(record.evidence.steps.matching); }},
        {"stepGeometry", [](const pairRecord& record) { return stepStateName(record.evidence.steps.geometry); }},
        {"stepAlignment", [](const pairRecord& record) { return stepStateName(record.evidence.steps.alignment); }},
        {"evidenceFingerprint", [](const pairRecord& record) { return record.evidenceFingerprint; }},
    };
    return columns;
}

double toDouble(const std::string& text) {
    return text.empty() ? 0.0 : std::stod(text);
}

int toInt(const std::string& text) {
    return text.empty() ? 0 : std::stoi(text);
}

bool toBool(const std::string& text) {
    return text == "1" || text == "true";
}

std::string jsonString(const std::string& text) {
    std::string result = "\"";
    for (unsigned char character : text) {
        switch (character) {
            case '"':
                result += "\\\"";
                break;
            case '\\':
                result += "\\\\";
                break;
            case '\n':
                result += "\\n";
                break;
            case '\r':
                result += "\\r";
                break;
            case '\t':
                result += "\\t";
                break;
            default:
                if (character < 0x20) {
                    char escape[8];
                    std::snprintf(escape, sizeof(escape), "\\u%04x", character);
                    result += escape;
                } else {
                    result += static_cast<char>(character);
                }
        }
    }
    result += '"';
    return result;
}

void writeIdArray(std::ostream& out, const std::vector<pickpick::similarity::PhotoId>& ids) {
    out << '[';
    for (std::size_t index = 0; index < ids.size(); ++index) {
        if (index > 0) {
            out << ", ";
        }
        out << jsonString(ids[index]);
    }
    out << ']';
}

#define PICKPICK_INT_FIELDS(X)                                                                              \
    X(preprocess, detailLongEdge) X(preprocess, colorLongEdge) X(preprocess, registerLongEdge)               \
    X(preprocess, minSourceLongEdge) X(feature, maxKeypoints) X(feature, siftOctaveLayers)                    \
    X(feature, weakTextureKeypoints) X(match, minMatchesForModel) X(match, ransacMaxIterations)               \
    X(match, ransacRefineIterations) X(geometry, minInliers) X(geometry, minGridCells)                        \
    X(structure, ssimWindow) X(structure, maskErosion) X(structure, coarseWindowDivisions)                    \
    X(structure, coarseWindowSpan) X(structure, fineWindowDivisions) X(structure, fineWindowSpan)              \
    X(structure, coarseScaleDivisor) X(structure, minCoarseWindows) X(execution, featureThreads)               \
    X(execution, pairThreads) X(execution, tilePhotos)                                                       \
    X(retrieval, timeNeighborsPerSide) X(retrieval, timeWindowSeconds) X(retrieval, layoutTopK)               \
    X(retrieval, layoutExactPhotos) X(retrieval, vladTopK) X(retrieval, indexExactPhotos)                     \
    X(retrieval, pHashTopK) X(retrieval, pHashMaxDistance) X(retrieval, componentCompletionMaxPairs)            \
    X(retrieval, auditSampleMax) X(retrieval, auditPermille) X(retrieval, maxExpansionRounds)                   \
    X(retrieval, minPhotosForCandidates) X(retrieval, featureWindow)

#define PICKPICK_DOUBLE_FIELDS(X)                                                                            \
    X(feature, siftContrastThreshold) X(feature, siftEdgeThreshold) X(feature, siftSigma)                      \
    X(feature, weakTextureContrastThreshold) X(feature, activeCellRms) X(feature, layerWeightRoot)              \
    X(feature, layerWeightHalf) X(feature, layerWeightQuarter) X(match, ratioThreshold)                         \
    X(match, dedupeCellSize) X(match, ransacThreshold) X(match, ransacConfidence)                               \
    X(geometry, ratioCheckInliers)                                                                              \
    X(geometry, minInlierRatio) X(geometry, minHullArea) X(geometry, maxMedianError) X(geometry, minScale)       \
    X(geometry, maxScale) X(geometry, maxRotationDegrees) X(geometry, minOverlap) X(structure, ssimSigma)         \
    X(structure, ssimC1) X(structure, ssimC2) X(structure, minWindowValidFraction) X(structure, minWindowTexture) \
    X(structure, minSpreadForGain) X(structure, minGain) X(structure, maxGain) X(structure, maxOffset)            \
    X(structure, conflictWindowThreshold) X(structure, minOverlapForStatistics) X(fusion, weightColor)            \
    X(fusion, weightGradient) X(fusion, weightLocal) X(fusion, weightAligned) X(fusion, colorRampLow)              \
    X(fusion, colorRampHigh) X(fusion, gradientRampLow) X(fusion, gradientRampHigh) X(fusion, localFullRatio)       \
    X(fusion, alignedRampLow) X(fusion, alignedRampHigh) X(fusion, exposureShiftScale) X(fusion, exposureShiftFloor) \
    X(fusion, gradientActiveCellsFull) X(fusion, sharpnessFloor) X(fusion, localInliersFull)                         \
    X(fusion, localGridCellsFull) X(fusion, localInlierRatioFull) X(fusion, alignedErrorScale)                       \
    X(fusion, minEvidenceWeight) X(fusion, mergeThreshold) X(fusion, structureConflictArea)                           \
    X(fusion, structureConflictSeverity)                                                                              \
    X(fusion, layoutConflictColor) X(fusion, layoutConflictGradient)                                                 \
    X(fusion, minLayoutEvidence) X(retrieval, layoutMinColor) X(retrieval, layoutMinGradient)                         \
    X(retrieval, layoutBoundaryMargin) X(retrieval, layoutMinWeight) X(retrieval, maxCandidateRatio)                    \
    X(retrieval, scoreBoundaryMargin)

#define PICKPICK_SIZE_FIELDS(X) X(execution, memoryBudgetBytes)

}  // namespace

const char* verdictName(pairVerdict verdict) {
    return nameOf(verdictTable(), verdict);
}

const char* reasonName(pairReason reason) {
    return nameOf(reasonTable(), reason);
}

const char* geometryStatusName(geometryStatus status) {
    return nameOf(geometryStatusTable(), status);
}

const char* geometryFailureName(geometryFailure failure) {
    return nameOf(geometryFailureTable(), failure);
}

const char* stepStateName(stepState state) {
    return nameOf(stepStateTable(), state);
}

const char* sourceKindName(sourceKind kind) {
    return nameOf(sourceKindTable(), kind);
}

bool parseSourceKind(const std::string& name, sourceKind& kind) {
    return valueOf(sourceKindTable(), name, kind);
}

void writePairCsvHeader(std::ostream& out) {
    const auto& columns = pairColumns();
    for (std::size_t index = 0; index < columns.size(); ++index) {
        if (index > 0) {
            out << ',';
        }
        out << columns[index].first;
    }
    out << '\n';
}

void writePairCsvRow(std::ostream& out, const pairRecord& record) {
    const auto& columns = pairColumns();
    for (std::size_t index = 0; index < columns.size(); ++index) {
        if (index > 0) {
            out << ',';
        }
        out << quoteCsv(columns[index].second(record));
    }
    out << '\n';
}

bool readPairCsv(std::istream& in, std::vector<pairRecord>& records, std::string& error) {
    std::string line;
    if (!std::getline(in, line)) {
        error = "记录文件为空";
        return false;
    }
    std::map<std::string, std::size_t> columnIndex;
    const std::vector<std::string> header = splitCsv(line);
    for (std::size_t index = 0; index < header.size(); ++index) {
        columnIndex[header[index]] = index;
    }
    for (const auto& [name, extractorRef] : pairColumns()) {
        static_cast<void>(extractorRef);
        if (columnIndex.count(name) == 0) {
            error = "记录文件缺少列: " + name;
            return false;
        }
    }
    auto cell = [&](const std::vector<std::string>& cells, const char* name) -> const std::string& {
        static const std::string kEmpty;
        const auto found = columnIndex.find(name);
        if (found == columnIndex.end() || found->second >= cells.size()) {
            return kEmpty;
        }
        return cells[found->second];
    };

    std::size_t lineNumber = 1;
    try {
        while (std::getline(in, line)) {
            ++lineNumber;
            if (line.empty()) {
                continue;
            }
            const std::vector<std::string> cells = splitCsv(line);
            pairRecord record;
            record.first = cell(cells, "first");
            record.second = cell(cells, "second");
            record.evidenceFingerprint = cell(cells, "evidenceFingerprint");
            if (!valueOf(verdictTable(), cell(cells, "verdict"), record.decision.verdict) ||
                !valueOf(reasonTable(), cell(cells, "reason"), record.decision.reason) ||
                !valueOf(geometryStatusTable(), cell(cells, "geometryStatus"), record.evidence.geometry.status) ||
                !valueOf(geometryFailureTable(), cell(cells, "geometryFailure"), record.evidence.geometry.failure) ||
                !valueOf(stepStateTable(), cell(cells, "stepPreparation"), record.evidence.steps.preparation) ||
                !valueOf(stepStateTable(), cell(cells, "stepMatching"), record.evidence.steps.matching) ||
                !valueOf(stepStateTable(), cell(cells, "stepGeometry"), record.evidence.steps.geometry) ||
                !valueOf(stepStateTable(), cell(cells, "stepAlignment"), record.evidence.steps.alignment)) {
                error = "第 " + std::to_string(lineNumber) + " 行的枚举值无法识别";
                return false;
            }
            record.decision.score = toDouble(cell(cells, "score"));
            record.decision.evidenceWeight = toDouble(cell(cells, "evidenceWeight"));
            record.decision.color.similarity = toDouble(cell(cells, "colorScore"));
            record.decision.color.reliability = toDouble(cell(cells, "colorReliability"));
            record.decision.gradient.similarity = toDouble(cell(cells, "gradientScore"));
            record.decision.gradient.reliability = toDouble(cell(cells, "gradientReliability"));
            record.decision.local.similarity = toDouble(cell(cells, "localScore"));
            record.decision.local.reliability = toDouble(cell(cells, "localReliability"));
            record.decision.aligned.similarity = toDouble(cell(cells, "alignedScore"));
            record.decision.aligned.reliability = toDouble(cell(cells, "alignedReliability"));

            record.evidence.identicalSource = toBool(cell(cells, "identicalSource"));
            record.evidence.weakTextureUsed = toBool(cell(cells, "weakTextureUsed"));
            record.evidence.available = toBool(cell(cells, "available"));
            record.evidence.failureReason = cell(cells, "failureReason");
            record.evidence.layout.available = record.evidence.available;
            record.evidence.layout.colorSimilarity = toDouble(cell(cells, "colorSimilarity"));
            record.evidence.layout.gradientSimilarity = toDouble(cell(cells, "gradientSimilarity"));
            record.evidence.layout.firstQuality.exposureGood = toDouble(cell(cells, "firstExposureGood"));
            record.evidence.layout.firstQuality.medianLuma = toDouble(cell(cells, "firstMedianLuma"));
            record.evidence.layout.firstQuality.activeCells = toInt(cell(cells, "firstActiveCells"));
            record.evidence.layout.firstQuality.sharpness = toDouble(cell(cells, "firstSharpness"));
            record.evidence.layout.secondQuality.exposureGood = toDouble(cell(cells, "secondExposureGood"));
            record.evidence.layout.secondQuality.medianLuma = toDouble(cell(cells, "secondMedianLuma"));
            record.evidence.layout.secondQuality.activeCells = toInt(cell(cells, "secondActiveCells"));
            record.evidence.layout.secondQuality.sharpness = toDouble(cell(cells, "secondSharpness"));

            pickpick::similarity::geometryEvidence& geometry = record.evidence.geometry;
            geometry.keypointsFirst = toInt(cell(cells, "keypointsFirst"));
            geometry.keypointsSecond = toInt(cell(cells, "keypointsSecond"));
            geometry.matches = toInt(cell(cells, "matches"));
            geometry.inliers = toInt(cell(cells, "inliers"));
            geometry.inlierRatio = toDouble(cell(cells, "inlierRatio"));
            geometry.gridCells = toInt(cell(cells, "gridCells"));
            geometry.hullArea = toDouble(cell(cells, "hullArea"));
            geometry.medianError = toDouble(cell(cells, "medianError"));
            geometry.scale = toDouble(cell(cells, "scale"));
            geometry.angleDegrees = toDouble(cell(cells, "angleDegrees"));
            geometry.overlap = toDouble(cell(cells, "geometryOverlap"));
            geometry.trusted = toBool(cell(cells, "geometryTrusted"));
            for (std::size_t index = 0; index < 6; ++index) {
                static const char* const kTransformColumns[6] = {"transform00", "transform01", "transform02", "transform10", "transform11", "transform12"};
                geometry.transform[index] = toDouble(cell(cells, kTransformColumns[index]));
            }

            pickpick::similarity::structureEvidence& structure = record.evidence.structure;
            structure.available = toBool(cell(cells, "structureAvailable"));
            structure.overlap = toDouble(cell(cells, "structureOverlap"));
            structure.meanSsim = toDouble(cell(cells, "meanSsim"));
            structure.minCoarseSsim = toDouble(cell(cells, "minCoarseSsim"));
            structure.coarseWindows = toInt(cell(cells, "coarseWindows"));
            structure.lowCoarseWindows = toInt(cell(cells, "lowCoarseWindows"));
            structure.minFineSsim = toDouble(cell(cells, "minFineSsim"));
            structure.fineWindows = toInt(cell(cells, "fineWindows"));
            structure.lowFineWindows = toInt(cell(cells, "lowFineWindows"));
            structure.changedArea = toDouble(cell(cells, "changedArea"));
            structure.coarseChangedArea = toDouble(cell(cells, "coarseChangedArea"));
            structure.coarseMeanSsim = toDouble(cell(cells, "coarseMeanSsim"));
            structure.coarseMinSsim = toDouble(cell(cells, "coarseMinSsim"));
            structure.coarseScaleWindows = toInt(cell(cells, "coarseScaleWindows"));
            structure.skippedCoarseWindows = toInt(cell(cells, "skippedCoarseWindows"));
            structure.luminanceGain = toDouble(cell(cells, "luminanceGain"));
            structure.luminanceOffset = toDouble(cell(cells, "luminanceOffset"));
            records.push_back(std::move(record));
        }
    } catch (const std::exception& parseError) {
        error = "第 " + std::to_string(lineNumber) + " 行数值无法解析: " + std::string(parseError.what());
        return false;
    }
    return true;
}

void writePhotoCsv(std::ostream& out, const std::vector<dayResult>& days) {
    out << "dayKey,photoId,analyzed,usedSource,sourceWidth,sourceHeight,keypoints,weakKeypoints,exposureGood,medianLuma,activeCells,sharpness\n";
    for (const dayResult& day : days) {
        for (const pickpick::similarity::photoSummary& photo : day.photos) {
            out << quoteCsv(day.dayKey) << ',' << quoteCsv(photo.photoId) << ',' << formatBool(photo.analyzed) << ','
                << sourceKindName(photo.usedSource) << ',' << formatInt(photo.sourceWidth) << ',' << formatInt(photo.sourceHeight) << ','
                << formatInt(photo.keypoints) << ',' << formatInt(photo.weakKeypoints) << ',' << formatNumber(photo.quality.exposureGood) << ','
                << formatNumber(photo.quality.medianLuma) << ',' << formatInt(photo.quality.activeCells) << ','
                << formatNumber(photo.quality.sharpness) << '\n';
        }
    }
}

void writeGroupsJson(std::ostream& out, const resultHeader& header, const std::vector<dayResult>& days) {
    out << "{\n";
    out << "  \"algorithmVersion\": " << jsonString(header.algorithmVersion) << ",\n";
    out << "  \"featureFingerprint\": " << jsonString(header.featureFingerprint) << ",\n";
    out << "  \"evidenceFingerprint\": " << jsonString(header.evidenceFingerprint) << ",\n";
    out << "  \"configFingerprint\": " << jsonString(header.configFingerprint) << ",\n";
    out << "  \"days\": [\n";
    for (std::size_t dayIndex = 0; dayIndex < days.size(); ++dayIndex) {
        const dayResult& day = days[dayIndex];
        out << "    {\n";
        out << "      \"dayKey\": " << jsonString(day.dayKey) << ",\n";
        out << "      \"timeFallbackCount\": " << day.timeFallbackCount << ",\n";
        out << "      \"normalMembers\": ";
        writeIdArray(out, day.normalMembers);
        out << ",\n";
        out << "      \"similarGroups\": [\n";
        for (std::size_t groupIndex = 0; groupIndex < day.similarGroups.size(); ++groupIndex) {
            const pickpick::similarity::similarGroup& group = day.similarGroups[groupIndex];
            out << "        {\"groupId\": " << jsonString(group.groupId) << ", \"members\": ";
            writeIdArray(out, group.members);
            out << ", \"minPairScore\": " << formatNumber(group.minPairScore) << ", \"minPairFirst\": " << jsonString(group.minPairFirst)
                << ", \"minPairSecond\": " << jsonString(group.minPairSecond) << "}";
            out << (groupIndex + 1 < day.similarGroups.size() ? ",\n" : "\n");
        }
        out << "      ],\n";
        out << "      \"failures\": [";
        for (std::size_t failureIndex = 0; failureIndex < day.failures.size(); ++failureIndex) {
            const pickpick::similarity::failedPhoto& failure = day.failures[failureIndex];
            out << (failureIndex > 0 ? ", " : "") << "{\"photoId\": " << jsonString(failure.photoId) << ", \"reason\": " << jsonString(failure.reason)
                << "}";
        }
        out << "]\n";
        out << "    }" << (dayIndex + 1 < days.size() ? ",\n" : "\n");
    }
    out << "  ]\n";
    out << "}\n";
}

std::vector<std::string> configKeys() {
    std::vector<std::string> keys;
#define X(section, member) keys.push_back(#section "." #member);
    PICKPICK_INT_FIELDS(X)
    PICKPICK_DOUBLE_FIELDS(X)
    PICKPICK_SIZE_FIELDS(X)
#undef X
    return keys;
}

bool applyConfigOverride(analysisConfig& config, const std::string& key, const std::string& value, std::string& error) {
    bool matched = false;
    try {
#define X(section, member)                                         \
    if (key == #section "." #member) {                             \
        config.section.member = static_cast<decltype(config.section.member)>(std::stod(value)); \
        matched = true;                                            \
    }
        PICKPICK_INT_FIELDS(X)
        PICKPICK_DOUBLE_FIELDS(X)
        PICKPICK_SIZE_FIELDS(X)
#undef X
    } catch (const std::exception&) {
        error = "配置值无法解析: " + key + "=" + value;
        return false;
    }
    if (!matched) {
        if (key == "retrieval.mode") {
            if (value == "full") {
                config.retrieval.mode = pickpick::similarity::retrievalMode::full;
                matched = true;
            } else if (value == "timeLayout") {
                config.retrieval.mode = pickpick::similarity::retrievalMode::timeLayout;
                matched = true;
            } else if (value == "hybrid") {
                config.retrieval.mode = pickpick::similarity::retrievalMode::hybrid;
                matched = true;
            } else {
                error = "retrieval.mode 只能是 full、timeLayout 或 hybrid";
                return false;
            }
        } else if (key == "retrieval.vladMutualOnly" || key == "retrieval.pHashEnabled" || key == "retrieval.componentCompletion") {
            if (value != "0" && value != "1") {
                error = "布尔配置只能是 0 或 1: " + key;
                return false;
            }
            const bool enabled = value == "1";
            if (key == "retrieval.vladMutualOnly") config.retrieval.vladMutualOnly = enabled;
            if (key == "retrieval.pHashEnabled") config.retrieval.pHashEnabled = enabled;
            if (key == "retrieval.componentCompletion") config.retrieval.componentCompletion = enabled;
            matched = true;
        }
    }
    if (!matched) {
        error = "未知配置项: " + key;
        return false;
    }
    return true;
}

}  // namespace pickpick::eval
