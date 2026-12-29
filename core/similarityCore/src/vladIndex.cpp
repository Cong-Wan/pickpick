// version: 1.0
// author: wilbur
// decription: 精确余弦扫描与确定性 HNSW 近邻检索实现

#include "vladIndex.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <utility>
#include <vector>

#if defined(__APPLE__)
#include <Accelerate/Accelerate.h>
#endif

#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#define PICKPICK_NEON 1
#else
#define PICKPICK_NEON 0
#endif

namespace pickpick::similarity {
namespace {

constexpr int kHnswM = 16;
constexpr int kHnswEfConstruction = 200;
constexpr std::uint64_t kHnswSeed = 20261223ull;
constexpr const char* kHnswVersion = "vlad-hnsw-m16-efc200-v1";

inline float dotF32(const float* left, const float* right, std::size_t count) {
    std::size_t index = 0;
    float sum = 0.0f;
#if PICKPICK_NEON
    float32x4_t s0 = vdupq_n_f32(0.0f);
    float32x4_t s1 = vdupq_n_f32(0.0f);
    float32x4_t s2 = vdupq_n_f32(0.0f);
    float32x4_t s3 = vdupq_n_f32(0.0f);
    for (; index + 16 <= count; index += 16) {
        s0 = vfmaq_f32(s0, vld1q_f32(left + index), vld1q_f32(right + index));
        s1 = vfmaq_f32(s1, vld1q_f32(left + index + 4), vld1q_f32(right + index + 4));
        s2 = vfmaq_f32(s2, vld1q_f32(left + index + 8), vld1q_f32(right + index + 8));
        s3 = vfmaq_f32(s3, vld1q_f32(left + index + 12), vld1q_f32(right + index + 12));
    }
    sum = vaddvq_f32(vaddq_f32(vaddq_f32(s0, s1), vaddq_f32(s2, s3)));
#endif
    for (; index < count; ++index) {
        sum += left[index] * right[index];
    }
    return sum;
}

struct vectorStore {
    const float* data = nullptr;
    std::size_t count = 0;
    std::size_t dims = 0;
    std::vector<double> invNorm;

    void prepare(const float* vectors, std::size_t vectorCount, std::size_t dimensions) {
        data = vectors;
        count = vectorCount;
        dims = dimensions;
        invNorm.assign(count, 0.0);
        for (std::size_t index = 0; index < count; ++index) {
            const float* row = data + index * dims;
            double sum = 0.0;
            for (std::size_t dim = 0; dim < dims; ++dim) {
                const double value = static_cast<double>(row[dim]);
                sum += value * value;
            }
            const double norm = std::sqrt(sum);
            invNorm[index] = norm > 0.0 ? 1.0 / norm : 0.0;
        }
    }

    inline float distance(std::uint32_t left, std::uint32_t right) const {
        const float dot = dotF32(data + static_cast<std::size_t>(left) * dims, data + static_cast<std::size_t>(right) * dims, dims);
        const double cosine = static_cast<double>(dot) * invNorm[left] * invNorm[right];
        return static_cast<float>(1.0 - cosine);
    }
};

struct candidate {
    float distance = 0.0f;
    std::uint32_t id = 0;
};

inline bool better(const candidate& left, const candidate& right) {
    if (left.distance != right.distance) {
        return left.distance < right.distance;
    }
    return left.id < right.id;
}

inline bool worse(const candidate& left, const candidate& right) {
    return better(right, left);
}

struct minHeap {
    std::vector<candidate> values;

    void clear() { values.clear(); }
    bool empty() const { return values.empty(); }
    void push(candidate item) {
        std::size_t index = values.size();
        values.push_back(item);
        while (index > 0) {
            const std::size_t parent = (index - 1) >> 1;
            if (!better(values[index], values[parent])) {
                break;
            }
            std::swap(values[index], values[parent]);
            index = parent;
        }
    }
    candidate top() const { return values.front(); }
    void pop() {
        const candidate last = values.back();
        values.pop_back();
        if (values.empty()) {
            return;
        }
        values[0] = last;
        std::size_t index = 0;
        const std::size_t size = values.size();
        while (true) {
            const std::size_t left = 2 * index + 1;
            if (left >= size) {
                break;
            }
            const std::size_t right = left + 1;
            std::size_t bestChild = left;
            if (right < size && better(values[right], values[left])) {
                bestChild = right;
            }
            if (!better(values[bestChild], values[index])) {
                break;
            }
            std::swap(values[index], values[bestChild]);
            index = bestChild;
        }
    }
};

struct maxHeap {
    std::vector<candidate> values;

    void clear() { values.clear(); }
    void push(candidate item) {
        std::size_t index = values.size();
        values.push_back(item);
        while (index > 0) {
            const std::size_t parent = (index - 1) >> 1;
            if (!worse(values[index], values[parent])) {
                break;
            }
            std::swap(values[index], values[parent]);
            index = parent;
        }
    }
    candidate top() const { return values.front(); }
    void pop() {
        const candidate last = values.back();
        values.pop_back();
        if (values.empty()) {
            return;
        }
        values[0] = last;
        std::size_t index = 0;
        const std::size_t size = values.size();
        while (true) {
            const std::size_t left = 2 * index + 1;
            if (left >= size) {
                break;
            }
            const std::size_t right = left + 1;
            std::size_t bestChild = left;
            if (right < size && worse(values[right], values[left])) {
                bestChild = right;
            }
            if (!worse(values[bestChild], values[index])) {
                break;
            }
            std::swap(values[index], values[bestChild]);
            index = bestChild;
        }
    }
};

struct searchWorkspace {
    std::vector<std::uint32_t> visit;
    std::uint32_t stamp = 0;
    minHeap candidates;
    maxHeap results;
    std::vector<candidate> layerResult;

    explicit searchWorkspace(std::size_t count) : visit(count, 0) {}

    std::uint32_t nextStamp() {
        ++stamp;
        if (stamp == 0) {
            std::fill(visit.begin(), visit.end(), 0);
            stamp = 1;
        }
        return stamp;
    }
};

class hnswGraph {
public:
    hnswGraph(const vectorStore& store, int m, int efConstruction)
        : store_(store), m_(m), m0_(2 * m), efConstruction_(efConstruction),
          levelFactor_(1.0 / std::log(static_cast<double>(m))) {}

    void build() {
        const std::uint32_t count = static_cast<std::uint32_t>(store_.count);
        entry_ = 0;
        maxLevel_ = 0;
        levels_.assign(count, 0);
        upperBase_.assign(count, 0);
        link0_.clear();
        linkUpper_.clear();
        deg0_.clear();
        degUpper_.clear();
        if (count == 0) {
            return;
        }

        std::uint64_t rngState = kHnswSeed * 0x9e3779b97f4a7c15ull + 0xbf58476d1ce4e5b9ull;
        auto nextRandom = [&rngState]() -> std::uint64_t {
            rngState += 0x9e3779b97f4a7c15ull;
            std::uint64_t value = rngState;
            value = (value ^ (value >> 30)) * 0xbf58476d1ce4e5b9ull;
            value = (value ^ (value >> 27)) * 0x94d049bb133111ebull;
            return value ^ (value >> 31);
        };
        for (std::uint32_t node = 0; node < count; ++node) {
            const double uniform = (static_cast<double>(nextRandom() >> 11) + 0.5) / 9007199254740992.0;
            int level = static_cast<int>(std::floor(-std::log(uniform) * levelFactor_));
            level = std::max(0, std::min(30, level));
            levels_[node] = static_cast<std::uint8_t>(level);
        }
        std::uint32_t totalUpper = 0;
        for (std::uint32_t node = 0; node < count; ++node) {
            upperBase_[node] = totalUpper;
            totalUpper += levels_[node];
        }
        link0_.assign(static_cast<std::size_t>(count) * m0_, 0);
        deg0_.assign(count, 0);
        linkUpper_.assign(static_cast<std::size_t>(totalUpper) * m_, 0);
        degUpper_.assign(totalUpper, 0);

        entry_ = 0;
        maxLevel_ = levels_[0];
        if (count == 1) {
            return;
        }

        searchWorkspace workspace(count);
        for (std::uint32_t current = 1; current < count; ++current) {
            const int currentLevel = levels_[current];
            std::uint32_t entryPoint = entry_;
            float entryDistance = store_.distance(current, entryPoint);
            for (int layer = maxLevel_; layer > currentLevel; --layer) {
                greedyDescend(current, entryPoint, entryDistance, layer);
            }
            const int startLayer = std::min(currentLevel, maxLevel_);
            for (int layer = startLayer; layer >= 0; --layer) {
                const std::vector<candidate>& candidates = searchLayer(current, entryPoint, entryDistance, efConstruction_, layer, workspace);
                if (candidates.empty()) {
                    break;
                }
                const std::size_t maxLinks = layer == 0 ? static_cast<std::size_t>(m0_) : static_cast<std::size_t>(m_);
                const std::vector<candidate> selected = selectNeighbors(candidates, maxLinks);
                setNodeLinks(current, layer, selected);
                for (const candidate& neighbor : selected) {
                    addLink(neighbor.id, layer, current);
                }
                entryPoint = candidates.front().id;
                entryDistance = candidates.front().distance;
            }
            if (currentLevel > maxLevel_) {
                entry_ = current;
                maxLevel_ = currentLevel;
            }
        }
    }

    void search(std::uint32_t query, int count, int efSearch, searchWorkspace& workspace, std::vector<std::uint32_t>& out) const {
        out.clear();
        const std::uint32_t total = static_cast<std::uint32_t>(store_.count);
        if (total == 0 || count <= 0) {
            return;
        }
        std::uint32_t entryPoint = entry_;
        float entryDistance = store_.distance(query, entryPoint);
        for (int layer = maxLevel_; layer >= 1; --layer) {
            greedyDescend(query, entryPoint, entryDistance, layer);
        }
        const int ef = std::max(efSearch, count + 1);
        const std::vector<candidate>& result = searchLayer(query, entryPoint, entryDistance, ef, 0, workspace);
        out.reserve(static_cast<std::size_t>(count));
        for (const candidate& item : result) {
            if (item.id == query) {
                continue;
            }
            out.push_back(item.id);
            if (static_cast<int>(out.size()) >= count) {
                break;
            }
        }
    }

private:
    std::uint32_t* linksPointer(std::uint32_t node, int layer) {
        if (layer == 0) {
            return link0_.data() + static_cast<std::size_t>(node) * m0_;
        }
        return linkUpper_.data() + (static_cast<std::size_t>(upperBase_[node]) + static_cast<std::size_t>(layer - 1)) * m_;
    }

    const std::uint32_t* linksPointer(std::uint32_t node, int layer) const {
        if (layer == 0) {
            return link0_.data() + static_cast<std::size_t>(node) * m0_;
        }
        return linkUpper_.data() + (static_cast<std::size_t>(upperBase_[node]) + static_cast<std::size_t>(layer - 1)) * m_;
    }

    std::uint16_t& degreeAt(std::uint32_t node, int layer) {
        if (layer == 0) {
            return deg0_[node];
        }
        return degUpper_[static_cast<std::size_t>(upperBase_[node]) + static_cast<std::size_t>(layer - 1)];
    }

    std::uint16_t degreeAt(std::uint32_t node, int layer) const {
        if (layer == 0) {
            return deg0_[node];
        }
        return degUpper_[static_cast<std::size_t>(upperBase_[node]) + static_cast<std::size_t>(layer - 1)];
    }

    void greedyDescend(std::uint32_t query, std::uint32_t& entryPoint, float& entryDistance, int layer) const {
        bool changed = true;
        while (changed) {
            changed = false;
            const std::uint32_t* links = linksPointer(entryPoint, layer);
            const std::uint16_t degree = degreeAt(entryPoint, layer);
            std::uint32_t bestId = entryPoint;
            float bestDistance = entryDistance;
            for (std::uint16_t index = 0; index < degree; ++index) {
                const std::uint32_t neighbor = links[index];
                const float distance = store_.distance(query, neighbor);
                if (distance < bestDistance || (distance == bestDistance && neighbor < bestId)) {
                    bestDistance = distance;
                    bestId = neighbor;
                }
            }
            if (bestId != entryPoint) {
                entryPoint = bestId;
                entryDistance = bestDistance;
                changed = true;
            }
        }
    }

    const std::vector<candidate>& searchLayer(std::uint32_t query, std::uint32_t entryPoint, float entryDistance, int ef, int layer,
                                              searchWorkspace& workspace) const {
        workspace.candidates.clear();
        workspace.results.clear();
        workspace.layerResult.clear();
        const std::uint32_t stamp = workspace.nextStamp();
        workspace.visit[entryPoint] = stamp;
        const candidate start{entryDistance, entryPoint};
        workspace.candidates.push(start);
        workspace.results.push(start);
        while (!workspace.candidates.empty()) {
            const candidate current = workspace.candidates.top();
            workspace.candidates.pop();
            if (static_cast<int>(workspace.results.values.size()) >= ef && worse(current, workspace.results.top())) {
                break;
            }
            const std::uint32_t* links = linksPointer(current.id, layer);
            const std::uint16_t degree = degreeAt(current.id, layer);
            for (std::uint16_t index = 0; index < degree; ++index) {
                const std::uint32_t neighbor = links[index];
                if (workspace.visit[neighbor] == stamp) {
                    continue;
                }
                workspace.visit[neighbor] = stamp;
                const float distance = store_.distance(query, neighbor);
                const candidate next{distance, neighbor};
                if (static_cast<int>(workspace.results.values.size()) < ef || better(next, workspace.results.top())) {
                    workspace.candidates.push(next);
                    workspace.results.push(next);
                    if (static_cast<int>(workspace.results.values.size()) > ef) {
                        workspace.results.pop();
                    }
                }
            }
        }
        workspace.layerResult.assign(workspace.results.values.begin(), workspace.results.values.end());
        std::sort(workspace.layerResult.begin(), workspace.layerResult.end(), better);
        return workspace.layerResult;
    }

    std::vector<candidate> selectNeighbors(const std::vector<candidate>& candidates, std::size_t maxLinks) const {
        if (candidates.size() <= maxLinks) {
            return candidates;
        }
        std::vector<candidate> result;
        std::vector<candidate> discarded;
        result.reserve(maxLinks);
        for (const candidate& item : candidates) {
            if (result.size() >= maxLinks) {
                break;
            }
            bool good = true;
            for (const candidate& chosen : result) {
                if (store_.distance(item.id, chosen.id) < item.distance) {
                    good = false;
                    break;
                }
            }
            if (good) {
                result.push_back(item);
            } else {
                discarded.push_back(item);
            }
        }
        for (const candidate& item : discarded) {
            if (result.size() >= maxLinks) {
                break;
            }
            result.push_back(item);
        }
        return result;
    }

    void setNodeLinks(std::uint32_t node, int layer, const std::vector<candidate>& selected) {
        std::uint32_t* links = linksPointer(node, layer);
        std::uint16_t& degree = degreeAt(node, layer);
        const std::size_t maxLinks = layer == 0 ? static_cast<std::size_t>(m0_) : static_cast<std::size_t>(m_);
        degree = static_cast<std::uint16_t>(selected.size());
        for (std::size_t index = 0; index < selected.size(); ++index) {
            links[index] = selected[index].id;
        }
        for (std::size_t index = selected.size(); index < maxLinks; ++index) {
            links[index] = 0;
        }
    }

    void addLink(std::uint32_t node, int layer, std::uint32_t newId) {
        std::uint32_t* links = linksPointer(node, layer);
        std::uint16_t& degree = degreeAt(node, layer);
        const std::size_t maxLinks = layer == 0 ? static_cast<std::size_t>(m0_) : static_cast<std::size_t>(m_);
        for (std::uint16_t index = 0; index < degree; ++index) {
            if (links[index] == newId) {
                return;
            }
        }
        if (degree < maxLinks) {
            links[degree++] = newId;
            return;
        }
        std::vector<candidate> candidates;
        candidates.reserve(degree + 1);
        for (std::uint16_t index = 0; index < degree; ++index) {
            candidates.push_back(candidate{store_.distance(node, links[index]), links[index]});
        }
        candidates.push_back(candidate{store_.distance(node, newId), newId});
        std::sort(candidates.begin(), candidates.end(), better);
        const std::vector<candidate> selected = selectNeighbors(candidates, maxLinks);
        degree = static_cast<std::uint16_t>(selected.size());
        for (std::size_t index = 0; index < selected.size(); ++index) {
            links[index] = selected[index].id;
        }
        for (std::size_t index = selected.size(); index < maxLinks; ++index) {
            links[index] = 0;
        }
    }

    const vectorStore& store_;
    int m_;
    int m0_;
    int efConstruction_;
    double levelFactor_;
    std::uint32_t entry_ = 0;
    int maxLevel_ = 0;
    std::vector<std::uint8_t> levels_;
    std::vector<std::uint32_t> upperBase_;
    std::vector<std::uint32_t> link0_;
    std::vector<std::uint16_t> deg0_;
    std::vector<std::uint32_t> linkUpper_;
    std::vector<std::uint16_t> degUpper_;
};

std::vector<std::vector<std::uint32_t>> exactNeighbors(const float* vectors, std::size_t count, std::size_t dims, int topK) {
    std::vector<std::vector<std::uint32_t>> result(count);
    if (count < 2 || topK <= 0) {
        return result;
    }
    const std::size_t limit = std::min<std::size_t>(static_cast<std::size_t>(topK), count - 1);
#if defined(__APPLE__)
    std::vector<float> scores(count * count, 0.0f);
#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#endif
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, static_cast<int>(count), static_cast<int>(count), static_cast<int>(dims), 1.0f,
                vectors, static_cast<int>(dims), vectors, static_cast<int>(dims), 0.0f, scores.data(), static_cast<int>(count));
#if defined(__clang__)
#pragma clang diagnostic pop
#endif
    for (std::size_t row = 0; row < count; ++row) {
        std::vector<std::pair<float, std::size_t>> rowScores;
        rowScores.reserve(count - 1);
        const float* scoreRow = scores.data() + row * count;
        for (std::size_t column = 0; column < count; ++column) {
            if (column == row) {
                continue;
            }
            rowScores.emplace_back(scoreRow[column], column);
        }
        std::partial_sort(rowScores.begin(), rowScores.begin() + static_cast<std::ptrdiff_t>(limit), rowScores.end(),
                          [](const auto& left, const auto& right) {
                              if (left.first != right.first) {
                                  return left.first > right.first;
                              }
                              return left.second < right.second;
                          });
        result[row].reserve(limit);
        for (std::size_t index = 0; index < limit; ++index) {
            result[row].push_back(static_cast<std::uint32_t>(rowScores[index].second));
        }
    }
#else
    for (std::size_t row = 0; row < count; ++row) {
        const float* query = vectors + row * dims;
        std::vector<std::pair<double, std::size_t>> rowScores;
        rowScores.reserve(count - 1);
        for (std::size_t column = 0; column < count; ++column) {
            if (column == row) {
                continue;
            }
            const float* other = vectors + column * dims;
            double dot = 0.0;
            for (std::size_t dim = 0; dim < dims; ++dim) {
                dot += static_cast<double>(query[dim]) * other[dim];
            }
            rowScores.emplace_back(dot, column);
        }
        const std::size_t limit = std::min<std::size_t>(static_cast<std::size_t>(topK), rowScores.size());
        std::partial_sort(rowScores.begin(), rowScores.begin() + static_cast<std::ptrdiff_t>(limit), rowScores.end(),
                          [](const auto& left, const auto& right) {
                              if (left.first != right.first) {
                                  return left.first > right.first;
                              }
                              return left.second < right.second;
                          });
        result[row].reserve(limit);
        for (std::size_t index = 0; index < limit; ++index) {
            result[row].push_back(static_cast<std::uint32_t>(rowScores[index].second));
        }
    }
#endif
    return result;
}

}  // namespace

vladNeighborSelection searchVladNeighbors(const float* vectors, std::size_t count, std::size_t dims, int topK, int exactPhotos) {
    vladNeighborSelection selection;
    if (count < 2 || topK <= 0 || vectors == nullptr) {
        selection.neighbors.resize(count);
        return selection;
    }
    if (exactPhotos <= 0 || count <= static_cast<std::size_t>(exactPhotos)) {
        selection.neighbors = exactNeighbors(vectors, count, dims, topK);
        selection.indexMode = "exact";
        selection.indexVersion = "vlad-exact-v1";
        selection.approximate = false;
        return selection;
    }
    vectorStore store;
    store.prepare(vectors, count, dims);
    hnswGraph graph(store, kHnswM, kHnswEfConstruction);
    graph.build();
    const int efSearch = count <= 2000 ? 16 : (count <= 6000 ? 256 : 512);
    selection.neighbors.resize(count);
    searchWorkspace workspace(count);
    for (std::size_t row = 0; row < count; ++row) {
        graph.search(static_cast<std::uint32_t>(row), topK, efSearch, workspace, selection.neighbors[row]);
    }
    selection.indexMode = "hnsw";
    selection.indexVersion = kHnswVersion;
    selection.approximate = true;
    return selection;
}

}  // namespace pickpick::similarity
