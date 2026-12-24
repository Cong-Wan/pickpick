// version: 1.0
// author: wilbur
// decription: 导入与分析阶段单调计时、字节与回退诊断日志

import Dispatch
import Foundation

enum importTrace {
    private static let lock = NSLock()

    static func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    static func elapsedMs(_ nanoseconds: UInt64) -> String {
        String(format: "%.3f", Double(nanoseconds) / 1_000_000)
    }

    static func summary(_ counts: [String: Int]) -> String {
        guard !counts.isEmpty else { return "none" }
        return counts.keys.sorted()
            .map { "\($0):\(counts[$0] ?? 0)" }
            .joined(separator: ",")
    }

    static func log(_ event: String, _ fields: [(String, String)]) {
        let body = fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        let line = body.isEmpty
            ? "importTrace event=\(event) ns=\(now())\n"
            : "importTrace event=\(event) ns=\(now()) \(body)\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardError.write(data)
    }
}
