import Foundation

/// 精确的来源标识。来源、绑定、目录展示与配置提供方共用；操作仍须检查 capabilities。
public enum RemoteSourceKind: String, Sendable, Codable, CaseIterable, Hashable {
    case local
    case smb
    case webdav
    case ftp
    case sftp
    case nfs
    /// Microsoft OneDrive Personal；独立于其他厂商网盘。
    case oneDrive
    /// Google Drive，仅预留标识及图标，尚无内置适配器。
    case googleDrive
    /// 阿里云盘，仅预留标识及图标，尚无内置适配器。
    case aliyun
    /// iCloud Drive：本质是本地文件 + 协调器，不是网络协议。
    case iCloud
    /// 只读媒体源，不具备文件系统语义。
    case dlna
    /// OPDS 书库：专用链接浏览与只读文件获取，没有文件系统目录语义。
    case opds
    /// 百度网盘开放平台的应用目录来源。
    case baidu
    /// 自建漫画书库，使用专用内容 API。
    case komga
    /// 自建电子书和漫画书库，使用专用内容 API。
    case kavita
    /// 自建有声书和播客服务，使用专用内容及播放 API。
    case audiobookshelf
    /// 光鸭云盘开放平台的文件来源。
    case guangyapan

    /// 内容来源使用专用浏览 API；来源类型不代表文件目录浏览能力。
    /// The bundled icon filename used by the unified SDK. `nil` means this kind has no built-in artwork yet.
    public var iconResourceName: String? {
        switch self {
        case .webdav: "webdav"
        case .oneDrive: "onedrive"
        case .googleDrive: "google-drive"
        case .aliyun: "aliyun"
        case .iCloud: "icloud"
        case .baidu: "baidu"
        case .guangyapan: "guangyapan"
        case .local, .smb, .ftp, .sftp, .nfs, .dlna, .opds, .komga, .kavita, .audiobookshelf: nil
        }
    }

    /// A stable UI label for source pickers. Hosts may replace it with localized copy.
    public var displayName: String {
        switch self {
        case .local: "Local"
        case .smb: "SMB"
        case .webdav: "WebDAV"
        case .ftp: "FTP"
        case .sftp: "SFTP"
        case .nfs: "NFS"
        case .oneDrive: "OneDrive"
        case .googleDrive: "Google Drive"
        case .aliyun: "Aliyun Drive"
        case .iCloud: "iCloud Drive"
        case .dlna: "DLNA"
        case .opds: "OPDS"
        case .baidu: "Baidu Netdisk"
        case .komga: "Komga"
        case .kavita: "Kavita"
        case .audiobookshelf: "Audiobookshelf"
        case .guangyapan: "光鸭云盘"
        }
    }

    /// SDK 是否提供此来源的内置适配器；不表示账号已授权或服务已完成真实环境验收。
    /// 自定义适配器由宿主另行管理，不会改变此静态标记。
    public var hasBuiltInAdapter: Bool {
        switch self {
        case .local, .webdav, .oneDrive, .iCloud, .opds, .baidu, .komga, .kavita, .audiobookshelf, .guangyapan: true
        case .smb, .ftp, .sftp, .nfs, .dlna, .googleDrive, .aliyun: false
        }
    }
}

/// 统一来源契约。
///
/// 只有"读"的必备能力放在这里；写操作放在 `RemoteWritableSource`，
/// 这样只读来源（DLNA、只读网盘、iCloud 只读挂载）不会被迫实现空方法。
///
/// 实现建议用 `actor`，`kind` 与 `capabilities` 声明为 `nonisolated let`。
public protocol RemoteSource: Sendable {
    var kind: RemoteSourceKind { get }
    var capabilities: RemoteCapabilities { get }

    /// 建立会话。凭据错误使用 `RemoteSyncError.authenticationFailed`。
    /// 来源可另行公开结构化诊断错误；具体错误类型与恢复策略以来源合同为准。
    func connect(_ credential: RemoteCredential) async throws

    /// 释放连接与临时资源。重复调用必须安全。
    func disconnect() async

    /// 列出一层目录；非文件树来源可声明 list=false 并返回 unsupported。
    func list(path: String, request: RemoteListRequest) async throws -> RemoteListPage

    /// 查询来源文件描述。OPDS 返回会话中登记的描述，不保证实时远端元数据。
    func stat(path: String) async throws -> RemoteEntry

    /// 下载到本地文件。最终目标只安装完整内容；失败可保留来源约定的 staging/part。
    /// 取消或错误不能撤回已完成的原子安装。
    func download(
        _ entry: RemoteEntry,
        to destination: URL,
        options: RemoteDownloadOptions
    ) async throws -> RemoteEntry
}

public extension RemoteSource {
    func list(path: String) async throws -> RemoteListPage {
        try await list(path: path, request: .all)
    }

    /// 先 stat 再下载，顺带拿到真实大小与 etag 用于续传校验。
    @discardableResult
    func download(
        path: String,
        to destination: URL,
        options: RemoteDownloadOptions = RemoteDownloadOptions()
    ) async throws -> RemoteEntry {
        let entry = try await stat(path: path)
        guard !entry.isDirectory else {
            throw RemoteSyncError.unsupported(operation: "下载目录")
        }
        return try await download(entry, to: destination, options: options)
    }

    /// 顺序浏览子树，可产出来源返回的部分列表，不证明完整性。
    /// 需要完整扫描时使用带 `RemoteWalkOptions` 的 visitor 重载；不要据此流删除缺失条目。
    func walk(
        path: String,
        includeHidden: Bool = false
    ) -> AsyncThrowingStream<RemoteEntry, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var stack: [String] = [RemotePath.normalize(path)]
                    while let current = stack.popLast() {
                        var cursor: String?
                        repeat {
                            let page = try await list(
                                path: current,
                                request: RemoteListRequest(cursor: cursor, includeHidden: includeHidden)
                            )
                            for entry in page.entries {
                                continuation.yield(entry)
                                if entry.isDirectory, let childPath = entry.path {
                                    stack.append(childPath)
                                }
                            }
                            cursor = page.nextCursor
                        } while cursor != nil
                        try Task.checkCancellation()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// 可写来源。UI 依据 `capabilities` 决定展示哪些操作，实现方按需遵循本协议。
public protocol RemoteWritableSource: RemoteSource {
    func upload(
        from localURL: URL,
        to path: String,
        options: RemoteUploadOptions
    ) async throws -> RemoteEntry

    /// 递归创建目录；已经存在的目录视为成功。
    func makeDirectory(path: String) async throws

    /// 删除文件或递归删除目录。实现方必须拒绝删除来源根目录。
    func remove(path: String) async throws

    /// 移动文件或目录，不覆盖已存在目标；调用方需先创建目标父目录。
    func move(from sourcePath: String, to destinationPath: String) async throws
}

/// 可选的来源内复制能力。未提供复制接口的来源不能将 capabilities.copy 声明为 true。
/// 不要求所有可写来源实现复制，以兼容没有服务端复制 API 的网盘。
public protocol RemoteCopyingSource: RemoteWritableSource {
    /// 复制文件或目录，不覆盖已存在目标；调用方需先创建目标父目录。
    func copy(from sourcePath: String, to destinationPath: String) async throws
}
