# version: 1.0
# author: wilbur
# decription: 把分组结果或整批照片拼成带标注的缩略图联系表，用于人工核对

import argparse
import json
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageOps, ImageFont

jpegSuffixes = [".jpg", ".jpeg"]
labelHeight = 22


def loadFont(size):
    candidates = ["/System/Library/Fonts/Supplemental/Arial.ttf", "/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/SFNS.ttf"]
    for candidate in candidates:
        if Path(candidate).exists():
            try:
                return ImageFont.truetype(candidate, size)
            except OSError:
                continue
    return ImageFont.load_default()


def findPhoto(folder, photoId):
    for suffix in jpegSuffixes:
        for case in (suffix, suffix.upper()):
            path = folder / (photoId + case)
            if path.exists():
                return path
    return None


def loadThumb(path, thumbSize):
    image = Image.open(path)
    image.draft("RGB", (thumbSize * 2, thumbSize * 2))
    image = ImageOps.exif_transpose(image)
    image = image.convert("RGB")
    image.thumbnail((thumbSize, thumbSize), Image.Resampling.LANCZOS)
    return image


def captureLabel(path):
    try:
        exif = Image.open(path).getexif()
        value = exif.get(0x9003) or exif.get(0x0132)
        if value:
            return str(value)[11:19]
    except (OSError, ValueError):
        pass
    return ""


def drawCells(cells, columns, thumbSize, title, font):
    rows = (len(cells) + columns - 1) // columns
    cellWidth = thumbSize + 8
    cellHeight = thumbSize + labelHeight + 8
    sheet = Image.new("RGB", (columns * cellWidth + 8, rows * cellHeight + 34), (24, 24, 24))
    draw = ImageDraw.Draw(sheet)
    draw.text((8, 6), title, fill=(235, 235, 235), font=font)
    for index, (photoId, label, thumb) in enumerate(cells):
        column = index % columns
        row = index // columns
        left = 8 + column * cellWidth
        top = 34 + row * cellHeight
        if thumb is not None:
            sheet.paste(thumb, (left + (thumbSize - thumb.width) // 2, top + (thumbSize - thumb.height) // 2))
        else:
            draw.rectangle([left, top, left + thumbSize, top + thumbSize], outline=(160, 60, 60))
        draw.text((left + 2, top + thumbSize + 3), f"{photoId} {label}", fill=(220, 220, 220), font=font)
    return sheet


def buildCells(folder, photoIds, thumbSize, labels=None):
    cells = []
    for photoId in photoIds:
        path = findPhoto(folder, photoId)
        if path is None:
            cells.append((photoId, "缺失", None))
            continue
        label = labels.get(photoId, "") if labels else captureLabel(path)
        cells.append((photoId, label, loadThumb(path, thumbSize)))
    return cells


def writeGroupsSheets(groupsPath, folder, outDir, thumbSize, columns):
    data = json.loads(groupsPath.read_text(encoding="utf-8"))
    font = loadFont(14)
    written = []
    for day in data["days"]:
        dayKey = day["dayKey"] or "unknown"
        groupCells = []
        for group in day["similarGroups"]:
            for photoId in group["members"]:
                groupCells.append((photoId, f"{group['minPairScore']:.3f}", loadThumb(findPhoto(folder, photoId), thumbSize) if findPhoto(folder, photoId) else None))
        if groupCells:
            sheet = drawCells(groupCells, columns, thumbSize, f"{dayKey} 相似组 {len(day['similarGroups'])} 个，缩略图下方为组内最低分", font)
            path = outDir / f"groups_{dayKey}.jpg"
            sheet.save(path, quality=88)
            written.append(path)
        normalIds = day["normalMembers"]
        for page in range(0, len(normalIds), columns * 6):
            cells = buildCells(folder, normalIds[page:page + columns * 6], thumbSize)
            sheet = drawCells(cells, columns, thumbSize, f"{dayKey} 正常组 {page + 1}-{page + len(cells)} / {len(normalIds)}，标注为拍摄时间", font)
            path = outDir / f"normal_{dayKey}_{page // (columns * 6) + 1}.jpg"
            sheet.save(path, quality=88)
            written.append(path)
    return written


def writeAllSheets(folder, outDir, thumbSize, columns, perSheet):
    font = loadFont(14)
    photos = []
    for path in sorted(folder.iterdir()):
        if path.suffix.lower() in jpegSuffixes:
            photos.append((captureLabel(path), path.stem, path))
    photos.sort()
    written = []
    for page in range(0, len(photos), perSheet):
        cells = [(photoId, label, loadThumb(path, thumbSize)) for label, photoId, path in photos[page:page + perSheet]]
        sheet = drawCells(cells, columns, thumbSize, f"全部照片 {page + 1}-{page + len(cells)} / {len(photos)}，按拍摄时间排序", font)
        path = outDir / f"all_{page // perSheet + 1}.jpg"
        sheet.save(path, quality=88)
        written.append(path)
    return written


def main():
    parser = argparse.ArgumentParser(description="生成带标注的缩略图联系表")
    parser.add_argument("folder", type=Path, help="照片文件夹")
    parser.add_argument("outDir", type=Path, help="输出目录")
    parser.add_argument("--groups", type=Path, help="分组结果 groups.json")
    parser.add_argument("--all", action="store_true", help="按拍摄时间输出全部照片")
    parser.add_argument("--thumb", type=int, default=220, help="缩略图边长")
    parser.add_argument("--columns", type=int, default=8, help="每行列数")
    parser.add_argument("--per-sheet", type=int, default=48, help="每张联系表的照片数")
    args = parser.parse_args()
    if not args.folder.is_dir():
        print(f"文件夹不存在: {args.folder}", file=sys.stderr)
        return 2
    if args.groups is None and not args.all:
        print("需要 --groups 或 --all", file=sys.stderr)
        return 2
    args.outDir.mkdir(parents=True, exist_ok=True)
    written = []
    if args.groups is not None:
        written += writeGroupsSheets(args.groups, args.folder, args.outDir, args.thumb, args.columns)
    if args.all:
        written += writeAllSheets(args.folder, args.outDir, args.thumb, args.columns, args.per_sheet)
    for path in written:
        print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
