// version: 1.0
// author: wilbur
// decription: 正常组卡片的全宽缩略带取样、像素对齐、高度与稀疏填充判定

import CoreGraphics
import Foundation

func normalCardTargetColumns(cardWidth: CGFloat) -> Int {
    guard cardWidth.isFinite, cardWidth > 0 else { return 1 }
    let target = Int((cardWidth / 120).rounded())
    return min(max(target, 1), 8)
}

func normalCardColumnCount(cardWidth: CGFloat, memberCount: Int) -> Int {
    guard memberCount > 0 else { return 0 }
    return min(normalCardTargetColumns(cardWidth: cardWidth), memberCount)
}

func normalCardSampleIds(_ memberIds: [String], columnCount: Int) -> [String] {
    guard columnCount > 0, !memberIds.isEmpty else { return [] }
    let count = min(columnCount, memberIds.count)
    if count == 1 { return [memberIds[0]] }
    let last = memberIds.count - 1
    return (0..<count).map { index in
        let position = Double(index) * Double(last) / Double(count - 1)
        return memberIds[Int(position.rounded())]
    }
}

func normalCardRibbonHeight(windowHeight: CGFloat) -> CGFloat {
    let proposed = windowHeight.isFinite ? windowHeight * 0.15 : 106
    return min(max(proposed, 106), 150)
}

func normalCardCellWidths(cardWidth: CGFloat, columnCount: Int, scale: CGFloat) -> [CGFloat] {
    guard columnCount > 0 else { return [] }
    let width = max(cardWidth, 0)
    guard columnCount > 1 else { return [width] }
    let gap: CGFloat = 2
    let totalGap = gap * CGFloat(columnCount - 1)
    guard width > totalGap else {
        let each = max((width - totalGap) / CGFloat(columnCount), 0)
        return Array(repeating: each, count: columnCount)
    }
    let validScale = scale.isFinite && scale > 0 ? scale : 1
    let cell = (width - totalGap) / CGFloat(columnCount)
    let step = cell + gap
    func aligned(_ value: CGFloat) -> CGFloat {
        (value * validScale).rounded() / validScale
    }
    var widths: [CGFloat] = []
    widths.reserveCapacity(columnCount)
    var previousEdge: CGFloat = 0
    for index in 1..<columnCount {
        let edge = min(aligned(CGFloat(index) * step), width)
        widths.append(max(edge - previousEdge - gap, 0))
        previousEdge = edge
    }
    widths.append(max(width - previousEdge, 0))
    return widths
}

func normalCardUsesSparseFill(cellWidth: CGFloat, cellHeight: CGFloat, imageAspect: CGFloat) -> Bool {
    guard cellWidth > 0, cellHeight > 0, imageAspect.isFinite, imageAspect > 0 else { return false }
    let cellAspect = cellWidth / cellHeight
    guard cellAspect > 1.5 else { return false }
    let visibleFraction = min(cellAspect / imageAspect, imageAspect / cellAspect)
    return visibleFraction < 0.8
}
