# version: 1.0
# author: wilbur
# decription: 用人工标注的期望相似组评估照片对记录，统计漏分、误合并与关键指标分布

import argparse
import csv
import json
import sys
from collections import Counter, defaultdict
from itertools import combinations
from pathlib import Path


def loadPairs(path):
    with path.open(encoding="utf-8", newline="") as file:
        return list(csv.DictReader(file))


def pairKey(first, second):
    return (first, second) if first < second else (second, first)


def quantile(values, fraction):
    if not values:
        return None
    ordered = sorted(values)
    position = fraction * (len(ordered) - 1)
    lower = int(position)
    upper = min(lower + 1, len(ordered) - 1)
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - lower)


def number(row, key):
    value = row.get(key, "")
    return float(value) if value not in ("", None) else 0.0


def brief(row):
    return (
        f"{row['first'][-4:]}-{row['second'][-4:]} {row['verdict']:<10} {row['reason']:<26} "
        f"S={number(row, 'score'):.3f} E={number(row, 'evidenceWeight'):.2f} "
        f"m={row['matches']:>4} in={row['inliers']:>4} cells={row['gridCells']:>2} area={number(row, 'hullArea'):.2f} "
        f"ov={number(row, 'structureOverlap'):.2f} ssim={number(row, 'meanSsim'):.3f} "
        f"coarse={number(row, 'minCoarseSsim'):.3f} fine={number(row, 'minFineSsim'):.3f} "
        f"col={number(row, 'colorSimilarity'):.2f} hog={number(row, 'gradientSimilarity'):.2f} "
        f"scale={number(row, 'scale'):.2f} ang={number(row, 'angleDegrees'):.1f} "
        f"sharp={min(number(row, 'firstSharpness'), number(row, 'secondSharpness')):.3f}"
    )


def main():
    parser = argparse.ArgumentParser(description="评估照片对记录与人工标注的一致性")
    parser.add_argument("pairs", type=Path, help="pairs.csv")
    parser.add_argument("labels", type=Path, help="labels.json")
    parser.add_argument("--show-missed", type=int, default=60, help="打印的漏分照片对数量上限")
    parser.add_argument("--show-merged", type=int, default=60, help="打印的误合并照片对数量上限")
    args = parser.parse_args()

    rows = loadPairs(args.pairs)
    labels = json.loads(args.labels.read_text(encoding="utf-8"))
    lookup = {pairKey(row["first"], row["second"]): row for row in rows}

    groupOf = {}
    for index, group in enumerate(labels["groups"]):
        for photoId in group:
            groupOf[photoId] = index

    expected = []
    for group in labels["groups"]:
        for left, right in combinations(sorted(group), 2):
            expected.append(pairKey(left, right))
    different = [pairKey(left, right) for left, right in labels.get("different", [])]

    expectedSet = set(expected)
    missed = [key for key in expected if key in lookup and lookup[key]["verdict"] != "similar"]
    missedMissing = [key for key in expected if key not in lookup]
    hit = [key for key in expected if key in lookup and lookup[key]["verdict"] == "similar"]

    labeledSimilar = [row for row in rows if row["verdict"] == "similar" and row["first"] in groupOf and row["second"] in groupOf]
    falseMerged = [row for row in labeledSimilar if groupOf[row["first"]] != groupOf[row["second"]]]
    unlabeledSimilar = [row for row in rows if row["verdict"] == "similar" and (row["first"] not in groupOf or row["second"] not in groupOf)]

    differentViolated = [key for key in different if key in lookup and lookup[key]["verdict"] == "similar"]
    differentVerdicts = Counter(lookup[key]["verdict"] for key in different if key in lookup)

    print(f"照片对记录 {len(rows)} 条；期望相似 {len(expected)} 对；标注为不同 {len(different)} 对")
    print(f"期望相似命中 {len(hit)} / {len(expected)}（{len(hit) / max(1, len(expected)):.1%}），漏分 {len(missed)}，记录缺失 {len(missedMissing)}")
    print(f"标注照片上的 similar 判定 {len(labeledSimilar)} 对，其中跨期望组 {len(falseMerged)} 对；未标注照片上的 similar 判定 {len(unlabeledSimilar)} 对")
    print(f"标注为不同的照片对判定分布: {dict(differentVerdicts)}，其中误判 similar {len(differentViolated)} 对")

    print("\n漏分的期望相似对（按综合分升序）:")
    for key in sorted(missed, key=lambda item: number(lookup[item], "score"))[: args.show_missed]:
        print("  " + brief(lookup[key]))

    print("\n跨期望组的 similar 判定:")
    for row in falseMerged[: args.show_merged]:
        print("  " + brief(row))

    print("\n未标注照片上的 similar 判定:")
    for row in unlabeledSimilar[: args.show_merged]:
        print("  " + brief(row))

    print("\n标注为不同却被判 similar 的照片对:")
    for key in differentViolated:
        print("  " + brief(lookup[key]))

    metricKeys = ["score", "evidenceWeight", "matches", "inliers", "inlierRatio", "gridCells", "hullArea", "medianError", "structureOverlap",
                  "meanSsim", "minCoarseSsim", "minFineSsim", "colorSimilarity", "gradientSimilarity", "scale", "angleDegrees"]
    print("\n指标分位数（最小 / 10% / 50% / 90% / 最大）:")
    for name, keys in (("期望相似且命中", hit), ("期望相似但漏分", missed)):
        print(f"  {name}（{len(keys)} 对）")
        for metric in metricKeys:
            values = [number(lookup[key], metric) for key in keys]
            if values:
                quantiles = [quantile(values, fraction) for fraction in (0, 0.1, 0.5, 0.9, 1)]
                print(f"    {metric:<18} " + " ".join(f"{value:8.3f}" for value in quantiles))

    reasons = Counter(lookup[key]["reason"] for key in missed)
    print(f"\n漏分原因分布: {dict(reasons)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
