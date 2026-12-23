// version: 1.0
// author: wilbur
// decription: 离线示例图库的预置场景、资源核对与虚拟照片清单

import Foundation
import ImageIO

enum sampleLibraryLoader {
    struct scene: Sendable {
        let time: String
        let name: String
        let count: Int
    }

    struct day: Sendable {
        let date: String
        let scenes: [scene]
    }

    struct definition: Sendable {
        let id: String
        let name: String
        let cover: String
        let start: Int
        let days: [day]
    }

    static let definitions: [definition] = [
        definition(id: "alpineTrip", name: "山野之行", cover: "alpineLake", start: 4128, days: [
            day(date: "2026-06-18", scenes: [
                scene(time: "06:14", name: "alpineLake", count: 4),
                scene(time: "07:20", name: "hiker", count: 1),
                scene(time: "09:12", name: "boat", count: 2),
                scene(time: "16:47", name: "forest", count: 1),
                scene(time: "19:25", name: "sunset", count: 1)]),
            day(date: "2026-06-17", scenes: [
                scene(time: "05:41", name: "peak", count: 3),
                scene(time: "10:15", name: "pier", count: 1),
                scene(time: "17:34", name: "ridge", count: 2),
                scene(time: "22:08", name: "night", count: 1)]),
            day(date: "2026-06-16", scenes: [
                scene(time: "09:10", name: "valley", count: 1),
                scene(time: "14:32", name: "mountain", count: 2)])]),
        definition(id: "tokyoStreet", name: "东京街头", cover: "alley", start: 2670, days: [
            day(date: "2026-04-26", scenes: [
                scene(time: "15:43", name: "station", count: 1),
                scene(time: "17:10", name: "tower", count: 3),
                scene(time: "19:02", name: "street", count: 2),
                scene(time: "21:15", name: "alley", count: 1)]),
            day(date: "2026-04-25", scenes: [
                scene(time: "16:36", name: "skyline", count: 1),
                scene(time: "19:15", name: "lantern", count: 2),
                scene(time: "20:23", name: "neon", count: 1)])]),
        definition(id: "coastWalk", name: "海岸漫游", cover: "surfer", start: 1516, days: [
            day(date: "2026-02-12", scenes: [
                scene(time: "06:20", name: "beach", count: 1),
                scene(time: "07:40", name: "birds", count: 3),
                scene(time: "10:13", name: "surfer", count: 4),
                scene(time: "17:05", name: "foam", count: 1)]),
            day(date: "2026-02-11", scenes: [
                scene(time: "13:03", name: "horizon", count: 1),
                scene(time: "18:42", name: "dusk", count: 1)])])
    ]

    static let albums: [sampleAlbum] = definitions.map { definition in
        let count = definition.days.reduce(0) { $0 + $1.scenes.reduce(0) { $0 + $1.count } }
        return sampleAlbum(id: definition.id, name: definition.name, cover: definition.cover,
                           count: count, days: definition.days.count)
    }

    private static let sceneNames: [String] = {
        var names: [String] = []
        for definition in definitions {
            for day in definition.days {
                for scene in day.scenes where !names.contains(scene.name) {
                    names.append(scene.name)
                }
            }
        }
        return names
    }()

    private static let virtualTimeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

    static func load(id: String, resourceRoot: URL) async throws -> libraryManifest {
        guard let definition = definitions.first(where: { $0.id == id }) else {
            throw libraryFailure(code: .invalid, message: "未找到示例图库：\(id)", inputChanges: [])
        }
        let samplesRoot = resourceRoot.appendingPathComponent("samples", isDirectory: true)
        var urls: [String: URL] = [:]
        for name in sceneNames {
            try Task.checkCancellation()
            urls[name] = try verifiedURL(scene: name, samplesRoot: samplesRoot)
        }
        return try manifest(definition: definition, urls: urls)
    }

    private static func verifiedURL(scene: String, samplesRoot: URL) throws -> URL {
        let url = samplesRoot.appendingPathComponent("\(scene).webp", isDirectory: false)
        guard let data = try? Data(contentsOf: url) else {
            throw libraryFailure(code: .unreadable, message: "示例资源无法读取：\(scene).webp", inputChanges: [])
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw libraryFailure(code: .unreadable, message: "示例资源无法识别：\(scene).webp", inputChanges: [])
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard index < CGImageSourceGetCount(source) else {
            throw libraryFailure(code: .unreadable, message: "示例资源主图索引越界：\(scene).webp", inputChanges: [])
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary),
              image.width > 0, image.height > 0 else {
            throw libraryFailure(code: .unreadable, message: "示例资源无法解码：\(scene).webp", inputChanges: [])
        }
        return url
    }

    private static func manifest(definition: definition, urls: [String: URL]) throws -> libraryManifest {
        let libraryId = stableIdentity.id(["sampleLibrary", definition.id])
        var photos: [photoAsset] = []
        var number = definition.start
        for day in definition.days.reversed() {
            let date = day.date.split(separator: "-")
            guard date.count == 3, let year = Int(date[0]), let month = Int(date[1]), let dayOfMonth = Int(date[2]) else {
                throw libraryFailure(code: .invalid, message: "示例日期格式错误：\(day.date)", inputChanges: [])
            }
            for scene in day.scenes {
                let clock = scene.time.split(separator: ":")
                guard clock.count == 2, let hour = Int(clock[0]), let minute = Int(clock[1]),
                      let url = urls[scene.name], scene.count > 0 else {
                    throw libraryFailure(code: .invalid, message: "示例场景定义错误：\(day.date) \(scene.time) \(scene.name)",
                                        inputChanges: [])
                }
                for frame in 0..<scene.count {
                    let displayName = "DSC_\(number).JPG"
                    number += 1
                    photos.append(photoAsset(
                        id: stableIdentity.id([libraryId, scene.name, displayName]),
                        libraryId: libraryId,
                        displayName: displayName,
                        files: [],
                        captured: captureTime(source: .otherMetadata, year: year, month: month, day: dayOfMonth,
                                              hour: hour, minute: minute, second: frame, nanosecond: 0,
                                              utcOffsetMinutes: nil),
                        sample: sampleFrame(scene: scene.name, frame: frame, url: url)))
                }
            }
        }
        return libraryManifest(libraryId: libraryId, name: definition.name, root: nil, sampleId: definition.id,
                               timeZone: virtualTimeZone, photos: Array(photos.reversed()), warnings: [])
    }
}
