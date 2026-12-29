// version: 1.0
// author: wilbur
// decription: 只读句柄的打开、分段读取、版本复核与错误分类

import CoreGraphics
import Foundation
import ImageIO

enum fileChangeReason: String, Sendable {
    case permission
    case missing
    case link
    case type
    case identity
    case version

    var text: String {
        switch self {
        case .permission: return "无读取权限"
        case .missing: return "文件已不存在"
        case .link: return "路径是符号链接"
        case .type: return "不是普通文件"
        case .identity: return "文件身份已变化"
        case .version: return "文件版本属性已变化"
        }
    }
}

enum verifiedFileError: Error, Sendable {
    case changed(reason: fileChangeReason, stage: String, path: String, code: Int32)
    case resources(stage: String, path: String, code: Int32)
    case unreadable(stage: String, path: String, code: Int32)

    var path: String {
        switch self {
        case .changed(_, _, let path, _): return path
        case .resources(_, let path, _): return path
        case .unreadable(_, let path, _): return path
        }
    }

    var reason: String {
        switch self {
        case .changed(let reason, let stage, _, let code):
            return "\(reason.text)（\(stage)\(Self.errnoText(code))）"
        case .resources(let stage, _, let code):
            return "系统资源不足（\(stage)\(Self.errnoText(code))）"
        case .unreadable(let stage, _, let code):
            return "读取失败（\(stage)\(Self.errnoText(code))）"
        }
    }

    var message: String { "\(path)：\(reason)" }

    func targets(_ root: rootIdentity) -> Bool { path == root.path }

    private static func errnoText(_ code: Int32) -> String {
        code == 0 ? "" : "，errno \(code)"
    }

    static func classified(stage: String, path: String, code: Int32) -> verifiedFileError {
        switch code {
        case EMFILE, ENFILE, ENOMEM:
            return .resources(stage: stage, path: path, code: code)
        case EACCES, EPERM:
            return .changed(reason: .permission, stage: stage, path: path, code: code)
        case ENOENT, ENOTDIR:
            return .changed(reason: .missing, stage: stage, path: path, code: code)
        case ELOOP:
            return .changed(reason: .link, stage: stage, path: path, code: code)
        default:
            return .unreadable(stage: stage, path: path, code: code)
        }
    }

    func failure(_ changes: [inputChange] = []) -> libraryFailure {
        switch self {
        case .changed:
            return libraryFailure(code: .changed, message: message, inputChanges: changes)
        case .resources:
            return libraryFailure(code: .resources, message: message, inputChanges: changes)
        case .unreadable:
            return libraryFailure(code: .unreadable, message: message, inputChanges: changes)
        }
    }
}

enum taskBoundary {
    static func check() throws {
        try Task.checkCancellation()
    }

    static func check(changes: [inputChange]) throws {
        guard Task.isCancelled else { return }
        guard !changes.isEmpty else { throw CancellationError() }
        throw libraryFailure(code: .changed, message: "输入已变化，请重新导入图库", inputChanges: changes)
    }
}

private enum posix {
    static func retried(_ stage: String, _ path: String, _ body: () -> Int32) throws -> Int32 {
        while true {
            let (result, code) = (body(), errno)
            if result == -1 {
                if code == EINTR {
                    try taskBoundary.check()
                    continue
                }
                throw verifiedFileError.classified(stage: stage, path: path, code: code)
            }
            return result
        }
    }
}

final class verifiedFile: @unchecked Sendable {
    #if appFlowCheck
    enum observationPoint: Sendable { case beforeOpen, beforeVerification }
    @TaskLocal static var observe: (@Sendable (observationPoint, URL) throws -> Void)?
    #endif

    let url: URL
    let relativeName: String
    let version: fileVersion

    private let lock = NSLock()
    private var descriptor: Int32
    private var providerCount = 0
    private var readFailure: Int32?
    private var closing = false

    private init(url: URL, relativeName: String, version: fileVersion, descriptor: Int32) {
        self.url = url
        self.relativeName = relativeName
        self.version = version
        self.descriptor = descriptor
    }

    deinit { close() }

    var byteSize: UInt64 { version.byteSize }

    static func open(_ url: URL, relativeName: String) throws -> verifiedFile {
        try openHandle(url, relativeName: relativeName, expected: nil)
    }

    static func open(_ source: sourceFile, root: rootIdentity? = nil) throws -> verifiedFile {
        if let root { try verifyRoot(root) }
        do {
            return try openHandle(source.url, relativeName: source.relativeName, expected: source.version)
        } catch let error as verifiedFileError {
            if case .changed = error, let root { try verifyRoot(root) }
            throw error
        }
    }

    static func inspect(_ url: URL, relativeName: String) throws -> fileVersion {
        let file = try openHandle(url, relativeName: relativeName, expected: nil)
        file.close()
        return file.version
    }

    static func inspectRoot(_ url: URL) throws -> rootIdentity {
        let canonical = try canonicalPath(url)
        var pathInfo = stat()
        try canonical.withCString { path in
            _ = try posix.retried("lstat", canonical) { lstat(path, &pathInfo) }
        }
        let pathType = fileType(pathInfo.st_mode)
        if pathType == UInt32(S_IFLNK) {
            throw verifiedFileError.changed(reason: .link, stage: "lstat", path: canonical, code: 0)
        }
        if pathType != UInt32(S_IFDIR) {
            throw verifiedFileError.changed(reason: .type, stage: "lstat", path: canonical, code: 0)
        }
        var handle: Int32 = -1
        try canonical.withCString { path in
            handle = try posix.retried("打开", canonical) {
                Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_DIRECTORY)
            }
        }
        defer { Darwin.close(handle) }
        var handleInfo = stat()
        _ = try posix.retried("fstat", canonical) { fstat(handle, &handleInfo) }
        guard fileType(handleInfo.st_mode) == UInt32(S_IFDIR) else {
            throw verifiedFileError.changed(reason: .type, stage: "fstat", path: canonical, code: 0)
        }
        let device = UInt64(bitPattern: Int64(handleInfo.st_dev))
        guard device == UInt64(bitPattern: Int64(pathInfo.st_dev)), handleInfo.st_ino == pathInfo.st_ino else {
            throw verifiedFileError.changed(reason: .identity, stage: "fstat", path: canonical, code: 0)
        }
        return rootIdentity(path: canonical, device: device, inode: handleInfo.st_ino)
    }

    static func verifyRoot(_ root: rootIdentity) throws {
        var info = stat()
        try root.path.withCString { path in
            _ = try posix.retried("lstat", root.path) { lstat(path, &info) }
        }
        let type = fileType(info.st_mode)
        if type == UInt32(S_IFLNK) {
            throw verifiedFileError.changed(reason: .link, stage: "根目录", path: root.path, code: 0)
        }
        if type != UInt32(S_IFDIR) {
            throw verifiedFileError.changed(reason: .type, stage: "根目录", path: root.path, code: 0)
        }
        guard UInt64(bitPattern: Int64(info.st_dev)) == root.device, info.st_ino == root.inode else {
            throw verifiedFileError.changed(reason: .identity, stage: "根目录", path: root.path, code: 0)
        }
    }

    func read(offset: UInt64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        guard offset <= UInt64(Int64.max), UInt64(length) <= UInt64(Int64.max) - offset else {
            throw verifiedFileError.unreadable(stage: "读取", path: url.path, code: EINVAL)
        }
        var bytes = Data(count: length)
        var total = 0
        try withDescriptor { handle in
            try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                guard let base = buffer.baseAddress else {
                    throw verifiedFileError.unreadable(stage: "读取", path: url.path, code: ENOMEM)
                }
                while total < length {
                    try taskBoundary.check()
                    let position = off_t(offset) + off_t(total)
                    let (count, code) = (pread(handle, base.advanced(by: total), length - total, position), errno)
                    if count < 0 {
                        if code == EINTR { continue }
                        throw verifiedFileError.classified(stage: "读取", path: url.path, code: code)
                    }
                    if count == 0 { break }
                    total += count
                }
            }
        }
        if total < length { bytes.count = total }
        return bytes
    }

    func readAll() throws -> Data {
        try read(offset: 0, length: Int(clamping: version.byteSize))
    }

    func dataProvider() -> CGDataProvider? {
        lock.lock()
        guard descriptor >= 0, !closing else {
            lock.unlock()
            return nil
        }
        providerCount += 1
        lock.unlock()
        let info = Unmanaged.passRetained(self).toOpaque()
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0,
            getBytePointer: nil,
            releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                guard let info else { return 0 }
                let file = Unmanaged<verifiedFile>.fromOpaque(info).takeUnretainedValue()
                return file.copyBytes(into: buffer, position: position, count: count)
            },
            releaseInfo: { info in
                guard let info else { return }
                let file = Unmanaged<verifiedFile>.fromOpaque(info).takeUnretainedValue()
                file.providerReleased()
                Unmanaged<verifiedFile>.fromOpaque(info).release()
            })
        guard let provider = CGDataProvider(directInfo: info, size: off_t(bitPattern: version.byteSize),
                                           callbacks: &callbacks) else {
            let file = Unmanaged<verifiedFile>.fromOpaque(info).takeUnretainedValue()
            file.providerReleased()
            Unmanaged<verifiedFile>.fromOpaque(info).release()
            return nil
        }
        return provider
    }

    func imageSource() -> CGImageSource? {
        guard let provider = dataProvider() else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        return CGImageSourceCreateWithDataProvider(provider, options as CFDictionary)
    }

    func revalidate(root: rootIdentity? = nil) throws {
        #if appFlowCheck
        try Self.observe?(.beforeVerification, url)
        #endif
        if let root { try Self.verifyRoot(root) }
        var handleInfo = stat()
        let readCode = try withDescriptor { handle in
            _ = try posix.retried("fstat", url.path) { fstat(handle, &handleInfo) }
            return readFailure
        }
        let handleType = verifiedFile.fileType(handleInfo.st_mode)
        guard handleType == UInt32(S_IFREG) else {
            throw verifiedFileError.changed(reason: .type, stage: "复核句柄", path: url.path, code: 0)
        }
        let current = verifiedFile.makeVersion(handleInfo)
        guard current.device == version.device, current.inode == version.inode else {
            throw verifiedFileError.changed(reason: .identity, stage: "复核句柄", path: url.path, code: 0)
        }
        guard current == version else {
            throw verifiedFileError.changed(reason: .version, stage: "复核句柄", path: url.path, code: 0)
        }
        var pathInfo = stat()
        try verifiedFile.withPath(url) { path in
            _ = try posix.retried("lstat", url.path) { lstat(path, &pathInfo) }
        }
        let pathType = verifiedFile.fileType(pathInfo.st_mode)
        if pathType == UInt32(S_IFLNK) {
            throw verifiedFileError.changed(reason: .link, stage: "复核路径", path: url.path, code: 0)
        }
        guard pathType == UInt32(S_IFREG) else {
            throw verifiedFileError.changed(reason: .type, stage: "复核路径", path: url.path, code: 0)
        }
        guard UInt64(bitPattern: Int64(pathInfo.st_dev)) == version.device, pathInfo.st_ino == version.inode else {
            throw verifiedFileError.changed(reason: .identity, stage: "复核路径", path: url.path, code: 0)
        }
        guard verifiedFile.makeVersion(pathInfo) == version else {
            throw verifiedFileError.changed(reason: .version, stage: "复核路径", path: url.path, code: 0)
        }
        if let root { try verifiedFile.verifyRoot(root) }
        if let readCode { throw verifiedFileError.classified(stage: "图像读取", path: url.path, code: readCode) }
    }

    func close() {
        lock.lock()
        closing = true
        if providerCount == 0, descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
        lock.unlock()
    }

    private static func openHandle(_ url: URL, relativeName: String, expected: fileVersion?) throws -> verifiedFile {
        var pathInfo = stat()
        try withPath(url) { path in
            _ = try posix.retried("lstat", url.path) { lstat(path, &pathInfo) }
        }
        let pathType = fileType(pathInfo.st_mode)
        if pathType == UInt32(S_IFLNK) {
            throw verifiedFileError.changed(reason: .link, stage: "lstat", path: url.path, code: 0)
        }
        if pathType != UInt32(S_IFREG) {
            throw verifiedFileError.changed(reason: .type, stage: "lstat", path: url.path, code: 0)
        }
        #if appFlowCheck
        try observe?(.beforeOpen, url)
        #endif
        try taskBoundary.check()
        var handle: Int32 = -1
        try withPath(url) { path in
            handle = try posix.retried("打开", url.path) {
                Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            }
        }
        do {
            var handleInfo = stat()
            _ = try posix.retried("fstat", url.path) { fstat(handle, &handleInfo) }
            guard fileType(handleInfo.st_mode) == UInt32(S_IFREG) else {
                throw verifiedFileError.changed(reason: .type, stage: "fstat", path: url.path, code: 0)
            }
            let device = UInt64(bitPattern: Int64(handleInfo.st_dev))
            guard device == UInt64(bitPattern: Int64(pathInfo.st_dev)), handleInfo.st_ino == pathInfo.st_ino else {
                throw verifiedFileError.changed(reason: .identity, stage: "fstat", path: url.path, code: 0)
            }
            let version = makeVersion(handleInfo)
            guard version == makeVersion(pathInfo) else {
                throw verifiedFileError.changed(reason: .version, stage: "打开后复核", path: url.path, code: 0)
            }
            if let expected {
                if version.device != expected.device || version.inode != expected.inode {
                    throw verifiedFileError.changed(reason: .identity, stage: "复核", path: url.path, code: 0)
                }
                if version.fileType != expected.fileType {
                    throw verifiedFileError.changed(reason: .type, stage: "复核", path: url.path, code: 0)
                }
                if version != expected {
                    throw verifiedFileError.changed(reason: .version, stage: "复核", path: url.path, code: 0)
                }
            }
            return verifiedFile(url: url, relativeName: relativeName, version: version, descriptor: handle)
        } catch {
            Darwin.close(handle)
            throw error
        }
    }

    private static func makeVersion(_ info: stat) -> fileVersion {
        fileVersion(device: UInt64(bitPattern: Int64(info.st_dev)),
                    inode: info.st_ino,
                    fileType: fileType(info.st_mode),
                    byteSize: UInt64(bitPattern: info.st_size),
                    modified: fileInstant(seconds: Int64(info.st_mtimespec.tv_sec), nanoseconds: info.st_mtimespec.tv_nsec),
                    changed: fileInstant(seconds: Int64(info.st_ctimespec.tv_sec), nanoseconds: info.st_ctimespec.tv_nsec))
    }

    private static func fileType(_ mode: UInt16) -> UInt32 {
        UInt32(mode) & UInt32(S_IFMT)
    }

    private static func canonicalPath(_ url: URL) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let resolved: UnsafeMutablePointer<CChar>? = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            return realpath(path, &buffer)
        }
        guard resolved != nil else {
            throw verifiedFileError.classified(stage: "解析路径", path: url.path, code: errno)
        }
        let end = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func withPath<T>(_ url: URL, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
        try url.withUnsafeFileSystemRepresentation { pointer in
            guard let pointer else {
                throw verifiedFileError.unreadable(stage: "路径", path: url.path, code: 0)
            }
            return try body(pointer)
        }
    }

    private func withDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else {
            throw verifiedFileError.unreadable(stage: "句柄", path: url.path, code: EBADF)
        }
        return try body(descriptor)
    }

    private func providerReleased() {
        lock.lock()
        providerCount -= 1
        if closing, providerCount == 0, descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
        lock.unlock()
    }

    private func copyBytes(into buffer: UnsafeMutableRawPointer, position: off_t, count: Int) -> Int {
        guard count > 0, position >= 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0, !closing, UInt64(position) < version.byteSize else { return 0 }
        let limit = min(count, Int(clamping: version.byteSize - UInt64(position)))
        var copied = 0
        while copied < limit {
            let (result, code) = (pread(descriptor, buffer.advanced(by: copied), limit - copied, position + off_t(copied)), errno)
            if result < 0 {
                if code == EINTR { continue }
                if readFailure == nil { readFailure = code }
                return copied
            }
            if result == 0 {
                if readFailure == nil { readFailure = EIO }
                break
            }
            copied += result
        }
        return copied
    }
}
