import Foundation
import BoneRemoteSyncCore

extension GuangyapanSource {
    public func list(path: String, request: RemoteListRequest) async throws -> RemoteListPage {
        try validate(path: path)
        return try await list(.path(path), request: request)
    }

    public func list(parentID: String, request: RemoteListRequest) async throws -> RemoteListPage {
        try await list(.id(parentID), request: request)
    }

    public func stat(path: String) async throws -> RemoteEntry {
        try validate(path: path)
        let context = try context()
        let resolved = try await resolve(path, context: context)
        guard let fileID = resolved.fileID else { return context.root }
        let fresh = try await detail(fileID, context: context)
        guard fresh.fileName == resolved.file?.fileName, fresh.resType == resolved.file?.resType,
              fresh.parentId == nil || fresh.parentId == resolved.parentID || (fresh.parentId == "0" && resolved.parentID == nil) else {
            throw RemoteSyncError.conflict(path: path)
        }
        return fresh.entry(context: context, path: path, listModifiedAt: resolved.file?.utime)
    }

    public func stat(id: String) async throws -> RemoteEntry {
        let context = try context()
        guard let fileID = try context.fileID(id) else { return context.root }
        return try await detail(fileID, context: context).entry(context: context)
    }

    private func list(_ target: ListingTarget, request: RemoteListRequest) async throws -> RemoteListPage {
        try request.validate()
        let context = try context()
        let pageSize = min(request.limit ?? 20, 100)
        var cursor: Cursor
        if let token = request.cursor {
            guard let saved = cursors[token], saved.target == target, saved.limit == request.limit,
                  saved.includeHidden == request.includeHidden else { throw GuangyapanError.invalidCursor }
            cursor = saved
            cursors[token] = nil
        } else {
            let parentID: String?
            let path: String?
            switch target {
            case .path(let value):
                let found = try await resolve(value, context: context)
                guard found.file?.resType != 1 else { throw RemoteSyncError.unsupported(operation: "光鸭云盘列表需要目录") }
                parentID = found.fileID
                path = value
            case .id(let id):
                parentID = try context.fileID(id)
                if let parentID {
                    guard try await detail(parentID, context: context).resType == 2 else {
                        throw RemoteSyncError.unsupported(operation: "光鸭云盘列表需要目录")
                    }
                }
                path = parentID == nil ? "/" : nil
            }
            cursor = .init(target: target, parentID: parentID, path: path, limit: request.limit, includeHidden: request.includeHidden)
        }
        let result = try await listing(parentID: cursor.parentID, page: cursor.page, size: pageSize, context: context)
        let offset = cursor.page * pageSize
        let consumed = offset + result.list.count
        let hasMore = consumed < result.total && result.list.count == pageSize
        let totalChanged = cursor.total.map { $0 != result.total } ?? false
        let coverage: RemoteListingCoverage = consumed > result.total || totalChanged || (consumed < result.total && !hasMore)
            ? .partial : .complete
        cursor.total = result.total
        var entries: [RemoteEntry] = []
        for file in result.list {
            guard cursor.seenIDs.insert(file.fileId).inserted, cursor.seenNames.insert(file.fileName).inserted else {
                throw GuangyapanError.invalidResponse
            }
            if request.includeHidden || !file.fileName.hasPrefix(".") {
                let path = cursor.path.map { $0 == "/" ? "/" + file.fileName : $0 + "/" + file.fileName }
                entries.append(file.entry(context: context, path: path))
            }
        }
        try check(context.session)
        var next: String?
        if hasMore {
            cursor.page += 1
            guard cursor.seenIDs.count < Self.maxDirectoryEntries else { throw GuangyapanError.resourceLimit }
            // Keep memory bounded even if callers abandon pages.
            if cursors.count >= 128, let oldest = cursors.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                cursors[oldest] = nil
            }
            let token = UUID().uuidString
            cursors[token] = cursor
            next = token
        }
        return .init(coverage: coverage, entries: entries, nextCursor: next)
    }

    private func resolve(_ path: String, context: Context) async throws -> ResolvedPath {
        var resolved = ResolvedPath(file: nil, parentID: nil)
        for name in path.split(separator: "/") {
            guard resolved.file?.resType != 1 else { throw RemoteSyncError.notFound(path: path) }
            let parentID = resolved.fileID
            let file = try await child(named: name, of: parentID, path: path, context: context)
            resolved = .init(file: file, parentID: parentID)
        }
        return resolved
    }

    private func child(named name: Substring, of parentID: String?, path: String, context: Context) async throws -> File {
        let pageSize = 100
        for number in 0..<(Self.maxDirectoryEntries / pageSize) {
            let response = try await listing(parentID: parentID, page: number, size: pageSize, context: context)
            let matches = response.list.filter { $0.fileName == name }
            if matches.count > 1 { throw GuangyapanError.invalidResponse }
            if let match = matches.first { return match }
            let consumed = number * pageSize + response.list.count
            if consumed == response.total { throw RemoteSyncError.notFound(path: path) }
            guard consumed < response.total, response.list.count == pageSize else { throw GuangyapanError.invalidResponse }
        }
        throw GuangyapanError.resourceLimit
    }

    private func listing(parentID: String?, page: Int, size: Int, context: Context) async throws -> Listing {
        guard page <= Self.maxDirectoryEntries / size else { throw GuangyapanError.resourceLimit }
        var query = [URLQueryItem(name: "page", value: String(page)), .init(name: "pageSize", value: String(size)),
                     .init(name: "orderBy", value: "0"), .init(name: "sortType", value: "0")]
        if let parentID { query.append(.init(name: "parentId", value: parentID)) }
        let result: Listing = try await self.request(.list, query: query, session: context.session)
        guard result.total >= 0, result.list.count <= size else { throw GuangyapanError.invalidResponse }
        for file in result.list {
            try file.validate()
            if let parentID, let reported = file.parentId, parentID != reported { throw GuangyapanError.invalidResponse }
            if file.fileId == parentID { throw GuangyapanError.invalidResponse }
        }
        return result
    }

    func detail(_ fileID: String, context: Context) async throws -> File {
        let result: Detail = try await request(.detail, query: [.init(name: "fileId", value: fileID)], session: context.session)
        guard result.fileInfo.fileId == fileID else { throw GuangyapanError.invalidResponse }
        try result.fileInfo.validate()
        return result.fileInfo
    }

    private func validate(path: String) throws {
        guard path.utf8.count <= 8192, path == RemotePath.normalize(path), path.split(separator: "/").count <= 128,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw GuangyapanError.invalidReference
        }
    }

    private static let maxDirectoryEntries = 100_000

    enum ListingTarget: Equatable, Sendable { case path(String), id(String) }
    struct Cursor: Sendable {
        let target: ListingTarget
        let parentID: String?
        let path: String?
        let limit: Int?
        let includeHidden: Bool
        let createdAt = ProcessInfo.processInfo.systemUptime
        var page = 0
        var total: Int?
        var seenIDs = Set<String>()
        var seenNames = Set<String>()
    }

    private struct ResolvedPath {
        let file: File?
        let parentID: String?
        var fileID: String? { file?.fileId }
    }

    private struct Listing: Decodable, Sendable {
        let total: Int
        let list: [File]
    }

    private struct Detail: Decodable, Sendable { let fileInfo: File }

    struct File: Decodable, Sendable {
        let fileId: String
        let fileName: String
        let fileSize: Int64?
        let resType: Int
        let ctime: Int64?
        let utime: Int64?
        let mineType: String?
        private let parentID: String?

        var parentId: String? { parentID.flatMap { $0.isEmpty ? nil : $0 } }

        private enum CodingKeys: String, CodingKey {
            case fileId, fileName, fileSize, resType, ctime, utime, mineType
            case parentID = "parentId"
        }

        func validate() throws {
            guard GuangyapanConfiguration.validIdentifier(fileId), !fileName.isEmpty, fileName.utf8.count <= 1024,
                  fileName != ".", fileName != "..", !fileName.contains("/"), !fileName.contains("\\"),
                  !fileName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  parentId.map(GuangyapanConfiguration.validIdentifier) ?? true,
                  resType == 2 || (resType == 1 && fileSize.map { $0 >= 0 } == true) else {
                throw GuangyapanError.invalidResponse
            }
        }

        func entry(context: Context, path: String? = nil, listModifiedAt: Int64? = nil) -> RemoteEntry {
            let mediaType = mineType.flatMap { type in
                !type.isEmpty && type.utf8.count <= 1024 && !type.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                    ? type : nil
            }
            return .init(id: context.prefix + fileId, path: path, name: fileName, type: resType == 2 ? .directory : .file,
                         size: resType == 2 ? nil : fileSize, modifiedAt: Self.date(utime ?? listModifiedAt),
                         contentType: resType == 2 ? nil : mediaType, createdAt: Self.date(ctime))
        }

        private static func date(_ seconds: Int64?) -> Date? {
            guard let seconds, (1...253_402_300_799).contains(seconds) else { return nil }
            return .init(timeIntervalSince1970: TimeInterval(seconds))
        }
    }
}
