import Foundation
import BoneRemoteSyncContent
import BoneRemoteSyncCore

extension GuangyapanSource {
    /// 获取短期签名 URL，流式写入私有临时文件，校验后原子安装。
    @discardableResult
    public func download(_ entry: RemoteEntry, to destination: URL, options: RemoteDownloadOptions) async throws -> RemoteEntry {
        guard options.resumeFrom == nil, options.expectedETag == nil else {
            throw RemoteSyncError.unsupported(operation: "光鸭云盘完整文件下载")
        }
        let context = try context()
        guard let fileID = try context.fileID(entry.id), !entry.isDirectory else {
            throw RemoteSyncError.unsupported(operation: "下载目录")
        }
        do {
            let file = try ContentDownloadFile(destination: destination)
            guard destinations.insert(file.lockKey).inserted else { throw RemoteSyncError.conflict(path: destination.path) }
            defer { file.cleanup(); destinations.remove(file.lockKey) }
            try file.validate(overwrite: options.overwrite)
            let original = try await detail(fileID, context: context)
            let current = original.entry(context: context)
            let path = entry.path ?? "光鸭云盘条目"
            guard !current.isDirectory, entry.size.map({ $0 == current.size }) ?? true,
                  entry.modifiedAt == nil || current.modifiedAt == nil || entry.modifiedAt == current.modifiedAt else {
                throw RemoteSyncError.conflict(path: path)
            }
            let bytes: Int64
            do {
                bytes = try await stage(file, item: original, options: options, context: context)
            } catch RemoteSyncError.permissionDenied {
                // An expired CDN signature may return 403. Ask OpenAPI for a fresh URL once.
                bytes = try await stage(file, item: original, options: options, context: context)
            }
            let latest = try await detail(fileID, context: context)
            guard latest.resType == original.resType, latest.fileSize == original.fileSize, latest.utime == original.utime else {
                throw RemoteSyncError.conflict(path: path)
            }
            try check(context.session)
            try file.install(overwrite: options.overwrite, bytes: bytes)
            return current
        } catch { throw GuangyapanHTTP.mapped(error) }
    }

    private func stage(_ file: ContentDownloadFile, item: File, options: RemoteDownloadOptions, context: Context) async throws -> Int64 {
        let link: Link = try await request(.downloadURL, query: [.init(name: "fileId", value: item.fileId)], session: context.session)
        let (client, url) = try context.session.http.fileClient(for: link.signedURL)
        downloads[file.lockKey] = client
        defer { client.cancel(); downloads[file.lockKey] = nil }
        return try await client.downloadFile(url: url, file: file, expectedSize: item.fileSize, options: options)
    }

    private struct Link: Decodable, Sendable { let signedURL: String }
}
