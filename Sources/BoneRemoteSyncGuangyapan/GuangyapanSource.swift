import Foundation
import CryptoKit
import BoneRemoteSyncContent
import BoneRemoteSyncCore

/// 光鸭云盘开放平台的只读文件来源。宿主负责授权 UI 和安全凭据存储。
public actor GuangyapanSource: RemoteIDAddressableSource {
    public nonisolated let kind: RemoteSourceKind = .guangyapan
    public nonisolated let capabilities = RemoteCapabilities(idAddressing: true, maxConcurrentTransfers: 2)
    public nonisolated let configuration: GuangyapanConfiguration

    private let endpoints: GuangyapanEndpoints
    private let onTokenRefresh: (@Sendable (GuangyapanToken) throws -> Void)?
    private var session: Session?
    private var access: Access?
    private var account: User?
    private var refreshTask: Task<Access, any Error>?
    var cursors: [String: Cursor] = [:]
    var destinations = Set<String>()
    var downloads: [String: ContentHTTPClient] = [:]

    /// 回调在核对用户身份之后保存轮换后的凭据。保存失败时本次调用返回错误。
    public init(configuration: GuangyapanConfiguration,
                onTokenRefresh: (@Sendable (GuangyapanToken) throws -> Void)? = nil) {
        self.init(configuration: configuration, endpoints: .production, onTokenRefresh: onTokenRefresh)
    }

    init(configuration: GuangyapanConfiguration, endpoints: GuangyapanEndpoints,
         onTokenRefresh: (@Sendable (GuangyapanToken) throws -> Void)? = nil) {
        self.configuration = configuration
        self.endpoints = endpoints
        self.onTokenRefresh = onTokenRefresh
    }

    public func connect(_ credential: RemoteCredential) async throws {
        try await open(credential, expectedUserID: nil)
    }

    /// 按固定账号恢复连接，供已保存的来源使用。
    public func connect(_ credential: RemoteCredential, expectedUserID: String) async throws {
        guard GuangyapanConfiguration.validIdentifier(expectedUserID) else { throw GuangyapanError.invalidConfiguration }
        try await open(credential, expectedUserID: expectedUserID)
    }

    private func open(_ credential: RemoteCredential, expectedUserID: String?) async throws {
        invalidate()
        let initial = try Access(credential)
        let session = Session(http: try GuangyapanHTTP(configuration: configuration, endpoints: endpoints),
                              expectedUserID: expectedUserID)
        self.session = session
        access = initial
        do {
            let user: User = try await request(.user, session: session)
            try user.validate(expected: expectedUserID)
            try check(session)
            account = user
        } catch {
            if self.session?.id == session.id { invalidate() }
            throw error
        }
    }

    public func disconnect() async { invalidate() }

    public func connectedUserID() throws -> String { try context().userID }

    public func connectedBinding() throws -> RemoteSourceBinding {
        .init(kind: kind, identity: try context().namespace)
    }

    private func invalidate() {
        session?.http.cancel()
        refreshTask?.cancel()
        downloads.values.forEach { $0.cancel() }
        session = nil
        access = nil
        account = nil
        refreshTask = nil
        cursors.removeAll()
        // The previous operation releases its own staging destination after transport drains.
    }

    struct Session: Sendable {
        let id = UUID()
        let http: GuangyapanHTTP
        let expectedUserID: String?
    }

    struct Context: Sendable {
        let session: Session
        let userID: String
        let namespace: String

        var prefix: String { "guangyapan:" + namespace + ":" }
        var root: RemoteEntry { .init(id: prefix, path: "/", name: "", type: .directory) }

        func fileID(_ entryID: String) throws -> String? {
            guard entryID.hasPrefix(prefix) else { throw GuangyapanError.invalidReference }
            let id = String(entryID.dropFirst(prefix.count))
            if id.isEmpty { return nil }
            guard GuangyapanConfiguration.validIdentifier(id) else { throw GuangyapanError.invalidReference }
            return id
        }
    }

    func context() throws -> Context {
        guard let session, let account else { throw RemoteSyncError.notConnected }
        try check(session)
        let namespace = SHA256.hash(data: Data((configuration.clientID + "\0" + account.userId).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return .init(session: session, userID: account.userId, namespace: namespace)
    }

    func check(_ session: Session) throws {
        guard self.session?.id == session.id, !Task.isCancelled else { throw RemoteSyncError.cancelled }
    }

    func request<Value: Decodable & Sendable>(_ route: GuangyapanHTTP.Route, query: [URLQueryItem] = [],
                                             session: Session) async throws -> Value {
        try check(session)
        guard let access else { throw RemoteSyncError.notConnected }
        let current: Access
        if let expiry = access.expiresAt, expiry.timeIntervalSinceNow <= 30, access.refreshToken != nil {
            current = try await rotate(access, session: session)
        } else if access.expiresAt.map({ $0 <= Date() }) == true {
            throw Self.reauthorizationRequired
        } else { current = access }
        do {
            let value: Value = try await session.http.request(route, query: query, accessToken: current.token)
            try check(session)
            return value
        } catch RemoteSyncError.authenticationFailed {
            let replacement = try await rotate(current, session: session)
            let value: Value = try await session.http.request(route, query: query, accessToken: replacement.token)
            try check(session)
            return value
        }
    }

    private func rotate(_ stale: Access, session: Session) async throws -> Access {
        try check(session)
        if let access, access != stale { return access }
        let task: Task<Access, any Error>
        if let refreshTask { task = refreshTask }
        else {
            guard let refreshToken = stale.refreshToken else { throw Self.reauthorizationRequired }
            let expectedUserID = account?.userId ?? session.expectedUserID
            task = Task {
                defer { if self.session?.id == session.id { refreshTask = nil } }
                let replacement = try await GuangyapanOAuth.refresh(using: session.http, refreshToken: refreshToken)
                if let expectedUserID, expectedUserID != replacement.userID { throw GuangyapanError.identityChanged }
                let updated = try Access(replacement.credential)
                let user: User = try await session.http.request(.user, accessToken: updated.token)
                try user.validate(expected: replacement.userID)
                try check(session)
                do { try onTokenRefresh?(replacement) }
                catch { throw RemoteSyncError.secureStorageUnavailable }
                self.access = updated
                return updated
            }
            refreshTask = task
        }
        let result = try await task.value
        try check(session)
        return result
    }

    private static let reauthorizationRequired = RemoteSyncError.authenticationFailed(reason: "光鸭云盘需要重新授权")

    private struct Access: Equatable, Sendable {
        let token: String
        let refreshToken: String?
        let expiresAt: Date?

        init(_ credential: RemoteCredential) throws {
            guard case .oauth(let access, let refresh, let expiry) = credential,
                  GuangyapanConfiguration.validToken(access), refresh.map(GuangyapanConfiguration.validToken) ?? true,
                  expiry?.timeIntervalSinceReferenceDate.isFinite ?? true else {
                throw RemoteSyncError.authenticationFailed(reason: "光鸭云盘需要有效的 OAuth 凭据")
            }
            token = access
            refreshToken = refresh
            expiresAt = expiry
        }
    }

    private struct User: Decodable, Sendable {
        let userId: String

        func validate(expected: String?) throws {
            guard GuangyapanConfiguration.validIdentifier(userId) else { throw GuangyapanError.invalidResponse }
            if let expected, expected != userId { throw GuangyapanError.identityChanged }
        }
    }
}
