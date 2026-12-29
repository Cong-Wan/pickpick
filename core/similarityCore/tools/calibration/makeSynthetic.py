# version: 1.0
# author: wilbur
# decription: 临时脚本：由真实照片生成合成变体，用于验证设计文档场景表中的各类情况

import json
import os
import sys
from pathlib import Path

import cv2
import numpy as np

source = Path(sys.argv[1])
outDir = Path(sys.argv[2])
outDir.mkdir(parents=True, exist_ok=True)
bases = ["P1004659", "P1004660", "P1004692", "P1004716", "P1004749", "P1004764", "P1004785", "P1004803"]
manifest = []


def load(photoId):
    path = next(p for p in source.iterdir() if p.stem == photoId and p.suffix.lower() in (".jpg", ".jpeg"))
    image = cv2.imread(str(path), cv2.IMREAD_COLOR)
    return image, path


def save(image, name, mtime):
    path = outDir / f"{name}.JPG"
    cv2.imwrite(str(path), image, [cv2.IMWRITE_JPEG_QUALITY, 95])
    os.utime(path, (mtime, mtime))
    return path


images = {}
mtimes = {}
for photoId in bases:
    images[photoId], path = load(photoId)
    mtimes[photoId] = path.stat().st_mtime


def variant(image, other, kind, index):
    h, w = image.shape[:2]
    if kind == "move":
        matrix = cv2.getRotationMatrix2D(((w - 1) / 2, (h - 1) / 2), 2, 1.1)
        changed = cv2.warpAffine(image, matrix, (w, h), borderMode=cv2.BORDER_REFLECT_101)
        return cv2.convertScaleAbs(changed, alpha=0.9, beta=5)
    if kind == "dim":
        return cv2.convertScaleAbs(image, alpha=0.73, beta=0)
    if kind == "soft":
        return cv2.GaussianBlur(image, (0, 0), 1.8 * max(w, h) / 1280)
    if kind == "crop":
        matrix = cv2.getRotationMatrix2D(((w - 1) / 2, (h - 1) / 2), 0, 1.65)
        return cv2.warpAffine(image, matrix, (w, h), borderMode=cv2.BORDER_REFLECT_101)
    if kind == "lowContrast":
        return cv2.convertScaleAbs(image, alpha=0.25, beta=96)
    if kind == "flat":
        gradient = np.linspace(90, 150, w, dtype=np.float32)[None, :, None] + np.zeros((h, w, 3), np.float32)
        return np.clip(gradient, 0, 255).astype(np.uint8)
    if kind == "replaceQuarter":
        side = 4
    elif kind == "replaceHalf":
        side = 2
    elif kind == "replaceSmall":
        side = 8
    else:
        raise ValueError(kind)
    changed = image.copy()
    dx, dy = w // side, h // side
    if kind == "replaceSmall":
        x = int(w * (0.07 + 0.71 * ((index * 7 + 1) % 24) / 23))
        y = int(h * (0.06 + 0.73 * ((index * 13 + 9) % 24) / 23))
    else:
        x, y = (w - dx) // 2, (h - dy) // 2
    changed[y:y + dy, x:x + dx] = cv2.resize(other, (dx, dy), interpolation=cv2.INTER_AREA)
    return changed


for index, photoId in enumerate(bases):
    save(images[photoId], f"S_{photoId}_orig", mtimes[photoId])
    other = images[bases[(index + 3) % len(bases)]]
    for kind in ("move", "dim", "soft", "crop", "replaceQuarter", "replaceHalf", "replaceSmall", "lowContrast", "flat"):
        name = f"S_{photoId}_{kind}"
        save(variant(images[photoId], other, kind, index), name, mtimes[photoId])
        manifest.append({"base": photoId, "kind": kind, "first": f"S_{photoId}_orig", "second": name})

# 逐字节相同的两份文件
for name in ("S_dup_a", "S_dup_b"):
    save(images[bases[0]], name, mtimes[bases[0]])
manifest.append({"base": bases[0], "kind": "identical", "first": "S_dup_a", "second": "S_dup_b"})

(outDir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
print(len(manifest), "pairs")
