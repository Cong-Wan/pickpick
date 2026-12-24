// version: 1.1
// author: wilbur
// decription: 画布角落的 RGB 颜色直方图计算与曲线小框

import CoreGraphics
import SwiftUI

struct rgbHistogram: Equatable, Sendable {
    let red: [Float]
    let green: [Float]
    let blue: [Float]

    static let empty = rgbHistogram(red: [Float](repeating: 0, count: 256),
                                    green: [Float](repeating: 0, count: 256),
                                    blue: [Float](repeating: 0, count: 256))

    static func compute(from image: CGImage) -> rgbHistogram {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return .empty }
        let sampleSide = 512.0
        let scale = min(1.0, sampleSide / Double(max(width, height)))
        let sampledWidth = max(1, Int((Double(width) * scale).rounded()))
        let sampledHeight = max(1, Int((Double(height) * scale).rounded()))
        var bytes = [UInt8](repeating: 0, count: sampledWidth * sampledHeight * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base, width: sampledWidth, height: sampledHeight,
                                          bitsPerComponent: 8, bytesPerRow: sampledWidth * 4,
                                          space: colorSpace, bitmapInfo: bitmapInfo) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: sampledWidth, height: sampledHeight))
            return true
        }
        guard drawn else { return .empty }
        var red = [Int](repeating: 0, count: 256)
        var green = [Int](repeating: 0, count: 256)
        var blue = [Int](repeating: 0, count: 256)
        bytes.withUnsafeBytes { buffer in
            let pixels = buffer.bindMemory(to: UInt8.self)
            var index = 0
            let count = sampledWidth * sampledHeight
            for _ in 0..<count {
                let alpha = Int(pixels[index + 3])
                if alpha > 0 {
                    let r: Int
                    let g: Int
                    let b: Int
                    if alpha == 255 {
                        r = Int(pixels[index])
                        g = Int(pixels[index + 1])
                        b = Int(pixels[index + 2])
                    } else {
                        r = min(255, Int(pixels[index]) * 255 / alpha)
                        g = min(255, Int(pixels[index + 1]) * 255 / alpha)
                        b = min(255, Int(pixels[index + 2]) * 255 / alpha)
                    }
                    red[r] += 1
                    green[g] += 1
                    blue[b] += 1
                }
                index += 4
            }
        }
        let smoothedRed = smooth(red)
        let smoothedGreen = smooth(green)
        let smoothedBlue = smooth(blue)
        let scaleValue = normalization([smoothedRed, smoothedGreen, smoothedBlue])
        return rgbHistogram(red: normalize(smoothedRed, by: scaleValue),
                            green: normalize(smoothedGreen, by: scaleValue),
                            blue: normalize(smoothedBlue, by: scaleValue))
    }

    private static func smooth(_ counts: [Int]) -> [Float] {
        var result = [Float](repeating: 0, count: 256)
        for index in 0..<256 {
            let previous = counts[max(0, index - 1)]
            let next = counts[min(255, index + 1)]
            result[index] = Float(previous + counts[index] * 2 + next) / 4
        }
        return result
    }

    private static func normalization(_ channels: [[Float]]) -> Float {
        var values: [Float] = []
        for channel in channels {
            values.append(contentsOf: channel.filter { $0 > 0 })
        }
        guard !values.isEmpty else { return 1 }
        values.sort()
        let position = Int(Double(values.count - 1) * 0.985)
        return max(1, values[min(values.count - 1, max(0, position))])
    }

    private static func normalize(_ values: [Float], by scale: Float) -> [Float] {
        values.map { min(1, max(0, $0 / scale)) }
    }
}

let rgbHistogramBoxSize = CGSize(width: 138, height: 84)

struct rgbHistogramBox: View {
    let histogram: rgbHistogram

    private let channelColors: [Color] = [
        Color(red: 1.0, green: 0.36, blue: 0.36),
        Color(red: 0.36, green: 0.9, blue: 0.45),
        Color(red: 0.4, green: 0.62, blue: 1.0)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("RGB")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.7))
                .padding(.leading, 1)
            Canvas { context, size in
                guard size.width > 1, size.height > 1 else { return }
                for fraction in [0.25, 0.5, 0.75] {
                    var grid = Path()
                    let x = size.width * fraction
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(grid, with: .color(Color.white.opacity(0.08)), lineWidth: 0.5)
                }
                let channels = [histogram.red, histogram.green, histogram.blue]
                for (index, values) in channels.enumerated() {
                    let color = channelColors[index]
                    context.fill(areaPath(values, size: size), with: .color(color.opacity(0.16)))
                    context.stroke(linePath(values, size: size), with: .color(color.opacity(0.95)), lineWidth: 1.1)
                }
            }
        }
        .padding(EdgeInsets(top: 5, leading: 6, bottom: 6, trailing: 6))
        .frame(width: rgbHistogramBoxSize.width, height: rgbHistogramBoxSize.height)
        .background(Color.black.opacity(0.56), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(0.22), radius: 4, x: 0, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("RGB 颜色曲线")
    }

    private func linePath(_ values: [Float], size: CGSize) -> Path {
        var path = Path()
        for index in 0..<256 {
            let point = CGPoint(x: CGFloat(index) / 255 * size.width,
                                y: size.height - CGFloat(values[index]) * size.height)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }

    private func areaPath(_ values: [Float], size: CGSize) -> Path {
        var path = linePath(values, size: size)
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.addLine(to: CGPoint(x: 0, y: size.height))
        path.closeSubpath()
        return path
    }
}
