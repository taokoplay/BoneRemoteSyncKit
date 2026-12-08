#if os(macOS)
import Foundation
import Testing
import BoneRemoteSyncKit
import BoneRemoteSyncTestSupport
@testable import BoneRemoteSyncGuangyapan

struct GuangyapanFixture {
    let workspace: URL
    let endpoints: GuangyapanEndpoints
    let configuration: GuangyapanConfiguration
    private let process = Process()

    static let account = "fixture-account"
    static let fileID = "1835603479919075411"
    static let path = "/资料/样例 + %.json"
    static let payload = Data("{\"content\":\"光鸭云盘\"}\n".utf8)
    static let credential = RemoteCredential.oauth(accessToken: "fixture-old", refreshToken: "fixture-refresh", expiresAt: .distantFuture)

    init(_ scenario: String = "normal") throws {
        configuration = try .init(clientID: "fixture-app", timeout: 10)
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("BoneGuangyapan-\(UUID())")
        self.workspace = workspace
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        do {
            let script = try #require(Bundle.module.url(forResource: "server", withExtension: "py", subdirectory: "Fixtures"))
            process.executableURL = try PythonFixture.executableURL()
            process.arguments = ["-u", script.path, workspace.path, scenario]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let portFile = workspace.appendingPathComponent("port")
            let deadline = Date().addingTimeInterval(5)
            var address: URL?
            while process.isRunning && Date() < deadline {
                if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(text) {
                    address = URL(string: "http://127.0.0.1:\(port)")
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            let url = try #require(address)
            endpoints = .init(api: url, account: url, allowsLoopback: true)
        } catch {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: workspace)
            throw error
        }
    }

    func close() {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: workspace)
    }

    func source(onRefresh: (@Sendable (GuangyapanToken) throws -> Void)? = nil) -> GuangyapanSource {
        GuangyapanSource(configuration: configuration, endpoints: endpoints, onTokenRefresh: onRefresh)
    }

    func requests() throws -> [Request] {
        let log = workspace.appendingPathComponent("requests.jsonl")
        guard FileManager.default.fileExists(atPath: log.path) else { return [] }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(Request.self, from: Data($0.utf8)) }
    }

    func waitForRequest(_ route: String) async throws {
        for _ in 0..<200 {
            if try requests().contains(where: { $0.route == route }) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }

    struct Request: Decodable {
        let route: String
        let query: [String: String]?
        let body: [String: String]?
        let timestamp: TimeInterval
        let headers: [String: String]
    }
}
#endif
