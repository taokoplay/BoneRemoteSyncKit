#if os(macOS)
import Foundation
import Testing
import BoneRemoteSyncKit
import BoneRemoteSyncTestSupport
@testable import BoneRemoteSyncGuangyapan
@testable import BoneRemoteSyncCatalog

@Suite(.enabled(if: PythonFixture.isAvailable, "需要 Python 3"))
struct GuangyapanTests {
    @Test func paginationPathAndStableIDs() async throws {
        let fixture = try GuangyapanFixture()
        defer { fixture.close() }
        let source = fixture.source()
        try await source.connect(GuangyapanFixture.credential, expectedUserID: GuangyapanFixture.account)
        let root = try await source.stat(path: "/")
        #expect(root.isDirectory && root.path == "/")
        let request = RemoteListRequest(limit: 1)
        let first = try await source.list(path: "/", request: request)
        #expect(first.entries.isEmpty && first.coverage == .complete)
        let next = request.nextPage(cursor: try #require(first.nextCursor))
        await #expect(throws: GuangyapanError.invalidCursor) { try await source.list(parentID: root.id, request: next) }
        await #expect(throws: GuangyapanError.invalidCursor) {
            try await source.list(path: "/", request: .init(cursor: next.cursor, limit: 1, includeHidden: true))
        }
        let second = try await source.list(path: "/", request: next)
        let folder = try #require(second.entries.first)
        #expect(folder.path == "/资料")
        await #expect(throws: GuangyapanError.invalidCursor) { try await source.list(path: "/", request: next) }
        let third = try await source.list(path: "/", request: request.nextPage(cursor: try #require(second.nextCursor)))
        #expect(third.isLastPage && third.entries.first?.name == "空")
        let file = try #require(try await source.list(parentID: folder.id).entries.first)
        #expect(file.id.hasSuffix(GuangyapanFixture.fileID) && file.path == nil)
        #expect(file.size == Int64(GuangyapanFixture.payload.count) && file.contentType == "application/json")
        #expect(file.createdAt == Date(timeIntervalSince1970: 1762845661))
        #expect(file.modifiedAt == Date(timeIntervalSince1970: 1762931573))
        #expect(try await source.stat(path: GuangyapanFixture.path).id == file.id)
        #expect(try await source.stat(id: file.id) == file)
        #expect(try fixture.requests().contains { $0.query?["parentId"] == "dir+&item" })

        let binding = try await source.connectedBinding()
        try await source.connect(.oauth(accessToken: "fixture-other", refreshToken: nil, expiresAt: nil))
        #expect(try await source.connectedBinding() != binding)
        await #expect(throws: GuangyapanError.invalidReference) { try await source.stat(id: file.id) }
    }

    @Test func shortPageIsPartialAndRateLimitIsNormalized() async throws {
        let partial = try GuangyapanFixture("partial")
        defer { partial.close() }
        let source = partial.source()
        try await source.connect(GuangyapanFixture.credential)
        let page = try await source.list(path: "/")
        #expect(page.coverage == .partial && page.nextCursor == nil && page.entries.count == 2)
        let limited = try GuangyapanFixture("rate-limit")
        defer { limited.close() }
        let busy = limited.source()
        try await busy.connect(GuangyapanFixture.credential)
        await #expect(throws: RemoteSyncError.rateLimited(retryAfter: 3)) { try await busy.list(path: "/") }
    }

    @Test func devicePollingHonorsIntervalAndVerifiesAccount() async throws {
        let fixture = try GuangyapanFixture()
        defer { fixture.close() }
        let auth = try deviceAuthorization(expiresIn: 10)
        let link = try #require(URLComponents(url: auth.appAuthorizationURL, resolvingAgainstBaseURL: false))
        #expect(link.scheme == "gyp" && link.host == "auth" && link.queryItems?.first?.value == auth.verificationURIComplete.absoluteString)
        #expect(!String(reflecting: auth).contains("secret-device-code"))
        let oauth = GuangyapanOAuth(configuration: fixture.configuration, endpoints: fixture.endpoints)
        let token = try await oauth.waitForAuthorization(auth, projectID: "fixture-project", deviceID: "fixture-device")
        #expect(token.userID == GuangyapanFixture.account)
        let polls = try fixture.requests().filter { $0.route.hasSuffix(":device_code") }
        #expect(polls.count == 2)
        #expect(try #require(polls.last).timestamp - #require(polls.first).timestamp >= 1)
        let source = fixture.source()
        try await source.connect(token.credential, expectedUserID: token.userID)
        await #expect(throws: GuangyapanError.authorizationExpired) {
            try await oauth.waitForAuthorization(deviceAuthorization(expiresIn: 1), projectID: "fixture-project", deviceID: "fixture-device")
        }
        #expect(try fixture.requests().filter { $0.route.hasSuffix(":device_code") }.count == 2)
    }

    @Test(arguments: ["refresh", "refresh-other"])
    func refreshChecksIdentityAndRetriesOnce(_ scenario: String) async throws {
        let fixture = try GuangyapanFixture(scenario)
        defer { fixture.close() }
        let store = FixtureCredentials()
        let reference = UUID()
        try store.insert(GuangyapanFixture.credential, reference: reference)
        let source = fixture.source { try store.replace($0.credential, reference: reference) }
        try await source.connect(GuangyapanFixture.credential, expectedUserID: GuangyapanFixture.account)
        if scenario == "refresh-other" {
            await #expect(throws: GuangyapanError.identityChanged) { try await source.list(path: "/") }
            #expect(try store.read(reference: reference) == GuangyapanFixture.credential)
            #expect(try fixture.requests().allSatisfy { $0.headers["authorization"] != "Bearer fixture-new" })
        } else {
            async let first = source.list(path: "/")
            async let second = source.list(path: "/")
            let pages = try await [first, second]
            #expect(pages.allSatisfy { $0.entries.count == 2 })
            guard case .oauth(let access, let refresh, let expiresAt)? = try store.read(reference: reference) else {
                Issue.record("Expected rotated OAuth credential")
                return
            }
            #expect(access == "fixture-new" && refresh == "fixture-rotated")
            #expect(expiresAt.map { $0.timeIntervalSinceNow > 1_700 } == true)
        }
        #expect(try fixture.requests().filter { $0.route == "refresh_token" }.count == 1)
    }

    @Test(arguments: ["normal", "expired-link"])
    func browsesAndDownloadsOriginalFileViaTransfer(_ scenario: String) async throws {
        let fixture = try GuangyapanFixture(scenario)
        defer { fixture.close() }
        let source = fixture.source()
        try await source.connect(GuangyapanFixture.credential)
        let binding = try await source.connectedBinding()
        let browser = try RemoteBrowser.files(source, binding: binding) { try await source.connectedBinding() }
        let folders = try await browser.browse()
        let folder = try #require(folders.items.first { $0.metadata.title == "资料" })
        let item = try #require(try await browser.browse(in: folder).items.first)
        let option = try #require(try await browser.downloadOptions(for: item).first)
        let reference = try await browser.prepareDownload(option)
        #expect(reference.source == binding)
        let materializer = RemoteFileMaterializer(source: source, sourceBinding: binding,
                                                  cacheDirectory: fixture.workspace.appendingPathComponent("cache"))
        let coordinator = RemoteTransferCoordinator(materializer: materializer)
        let id = await coordinator.submit(RemoteTransferRequest(reference: reference))
        let lease = try await coordinator.wait(for: id)
        #expect(try await lease.withAccess { try Data(contentsOf: $0) } == GuangyapanFixture.payload)
        await coordinator.shutdown()
        await materializer.shutdown()
        await browser.close()
        let requests = try fixture.requests()
        let downloads = requests.filter { $0.route == "part%2Fone" }
        #expect(downloads.count == (scenario == "expired-link" ? 2 : 1))
        #expect(downloads.allSatisfy { $0.headers["authorization"] == nil && $0.headers["x-client-id"] == nil && $0.headers["cookie"] == nil })
    }

    @Test(arguments: ["bad-length", "redirect", "changed"])
    func failedDownloadPreservesExistingFile(_ scenario: String) async throws {
        let fixture = try GuangyapanFixture(scenario)
        defer { fixture.close() }
        let source = fixture.source()
        try await source.connect(GuangyapanFixture.credential)
        let entry = try await source.stat(path: GuangyapanFixture.path)
        let destination = fixture.workspace.appendingPathComponent("output")
        let old = Data("existing".utf8)
        try old.write(to: destination)
        do {
            try await source.download(entry, to: destination, options: .init())
            Issue.record("Expected the download to fail")
        } catch {
            switch scenario {
            case "bad-length": #expect(error as? RemoteSyncError == .integrityMismatch(path: "Content resource"))
            case "redirect": #expect(error as? GuangyapanError == .redirectRejected)
            default: #expect(error as? RemoteSyncError == .conflict(path: GuangyapanFixture.path))
            }
        }
        #expect(try Data(contentsOf: destination) == old)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.workspace.path).allSatisfy { !$0.hasSuffix(".tmp") })
        #expect(try !fixture.requests().contains { $0.route == "leak" })
    }

    @Test func disconnectCancelsInFlightDownload() async throws {
        let fixture = try GuangyapanFixture("slow")
        defer { fixture.close() }
        let source = fixture.source()
        try await source.connect(GuangyapanFixture.credential)
        let entry = try await source.stat(path: GuangyapanFixture.path)
        let url = fixture.workspace.appendingPathComponent("cancelled")
        let download = Task { try await source.download(entry, to: url, options: .init()) }
        defer { download.cancel() }
        try await fixture.waitForRequest("part%2Fone")
        await source.disconnect()
        await #expect(throws: RemoteSyncError.cancelled) { try await download.value }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func catalogRefreshStoresRotatedTokenAndIndexesFiles() async throws {
        let fixture = try GuangyapanFixture("keep-refresh")
        defer { fixture.close() }
        let credentials = FixtureCredentials()
        let endpoints = fixture.endpoints
        let factory = RemoteCatalogSessionFactory(credentials: credentials, baiduSourceFactory: {
            BaiduDriveSource(configuration: $0, refreshToken: $1)
        }, guangyapanSourceFactory: { GuangyapanSource(configuration: $0, endpoints: endpoints, onTokenRefresh: $1) })
        let store = try SQLiteRemoteCatalogStore(databaseURL: fixture.workspace.appendingPathComponent("catalog.sqlite"))
        let catalog = RemoteCatalog(store: store, sessions: factory)
        let profile = try await catalog.saveSource(displayName: "光鸭测试",
            configuration: .guangyapan(configuration: fixture.configuration, userID: GuangyapanFixture.account),
            credential: .oauth(accessToken: "fixture-old", refreshToken: "fixture-refresh", expiresAt: .distantPast))
        let root = try await catalog.selectRoot(sourceID: profile.id, path: "/")
        let result = try await catalog.refresh(rootID: root.id, options: .init(scope: .subtree))
        #expect(result.state == .success)
        #expect(try await catalog.listCached(rootID: root.id, directory: "/资料").entries.count == 1)
        let reference = try #require(profile.credentialReference)
        guard case .oauth(let access, let refresh, _)? = try credentials.read(reference: reference) else {
            Issue.record("Expected OAuth credential in the original store reference")
            return
        }
        #expect(access == "fixture-new" && refresh == "fixture-refresh")
        #expect(try fixture.requests().filter { $0.route == "refresh_token" }.count == 1)
        try await store.close()
    }

    private func deviceAuthorization(expiresIn: Int) throws -> GuangyapanDeviceAuthorization {
        let json = """
        {"device_code":"secret-device-code","user_code":"ABCD","interval":1,"expires_in":\(expiresIn),
         "verification_url":"https://openapi-account.guangyapan.com/__/auth/device/?client_id=fixture-app",
         "verification_uri_complete":"https://openapi-account.guangyapan.com/__/auth/device/?client_id=fixture-app&scope=user%20offline&user_code=ABCD"}
        """
        return try JSONDecoder().decode(GuangyapanDeviceAuthorization.self, from: Data(json.utf8))
    }
}

private final class FixtureCredentials: RemoteCredentialStore, @unchecked Sendable {
    let coordinationID = UUID().uuidString
    private let lock = NSLock()
    private var values: [UUID: RemoteCredential] = [:]
    func read(reference: UUID) throws -> RemoteCredential? { lock.withLock { values[reference] } }
    func insert(_ credential: RemoteCredential, reference: UUID) throws {
        try lock.withLock {
            guard values[reference] == nil else { throw RemoteCredentialStoreError.alreadyExists }
            values[reference] = credential
        }
    }
    func replace(_ credential: RemoteCredential, reference: UUID) throws {
        try lock.withLock {
            guard values[reference] != nil else { throw RemoteCredentialStoreError.missing }
            values[reference] = credential
        }
    }
    func remove(reference: UUID) throws { _ = lock.withLock { values.removeValue(forKey: reference) } }
}
#endif
