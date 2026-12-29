// version: 1.0
// author: wilbur
// decription: 图库分析的异步入口

protocol groupingProvider: Sendable {
    func analyze(
        request: groupingRequest,
        onProgress: @escaping @Sendable (groupingProgress) -> Void
    ) async throws -> groupingSnapshot
}
