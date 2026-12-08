import Foundation
import BoneRemoteSyncContent
import BoneRemoteSyncCore

struct GuangyapanEndpoints: Sendable {
    let api: URL
    let account: URL
    let allowsLoopback: Bool

    static let production = Self(api: URL(string: "https://openapi.guangyapan.com")!,
                                 account: URL(string: "https://openapi-account.guangyapan.com")!,
                                 allowsLoopback: false)
}

struct GuangyapanHTTP: Sendable {
    enum Route: Sendable {
        case user, list, detail, downloadURL

        var path: [String] {
            switch self {
            case .user: ["openapi", "v1", "user", "get_user_info"]
            case .list: ["openapi", "v1", "file", "get_file_list"]
            case .detail: ["openapi", "v1", "file", "get_file_detail"]
            case .downloadURL: ["openapi", "v1", "file", "get_res_download_url"]
            }
        }
    }

    let configuration: GuangyapanConfiguration
    let endpoints: GuangyapanEndpoints
    private let listing: ContentHTTPClient
    private let metadata: ContentHTTPClient
    let account: ContentHTTPClient

    init(configuration: GuangyapanConfiguration, endpoints: GuangyapanEndpoints) throws {
        self.configuration = configuration
        self.endpoints = endpoints
        listing = try Self.client(for: endpoints.api, configuration: configuration,
                                  allowsLoopback: endpoints.allowsLoopback, interval: endpoints.allowsLoopback ? 0 : 0.2)
        metadata = try Self.client(for: endpoints.api, configuration: configuration,
                                   allowsLoopback: endpoints.allowsLoopback, interval: endpoints.allowsLoopback ? 0 : 0.5)
        account = try Self.client(for: endpoints.account, configuration: configuration, allowsLoopback: endpoints.allowsLoopback)
    }

    func cancel() {
        listing.cancel()
        metadata.cancel()
        account.cancel()
    }

    func request<Value: Decodable & Sendable>(_ route: Route, query: [URLQueryItem] = [], accessToken: String) async throws -> Value {
        do {
            let client = route == .list ? listing : metadata
            let url = try client.url(path: route.path, query: query)
            // Form-style query parsers treat a literal plus as a space.
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw GuangyapanError.invalidReference
            }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let encoded = components.url else { throw GuangyapanError.invalidReference }
            let response = try await client.send(url: encoded, headers: ["x-client-id": configuration.clientID], bearerToken: accessToken)
            let envelope = try Self.decode(Envelope<Value>.self, from: response.data)
            guard envelope.code == 0 else { throw Self.serviceError(envelope.code) }
            guard let value = envelope.data else { throw GuangyapanError.invalidResponse }
            return value
        } catch { throw Self.mapped(error) }
    }

    func fileClient(for signedURL: String) throws -> (ContentHTTPClient, URL) {
        guard !signedURL.contains("\\"), signedURL.utf8.count <= 32_768,
              signedURL.utf8.allSatisfy({ (33...126).contains($0) }),
              var components = URLComponents(string: signedURL), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              let url = components.url else { throw GuangyapanError.invalidResponse }
        components.path = "/"
        components.query = nil
        guard let origin = components.url else { throw GuangyapanError.invalidResponse }
        return (try Self.client(for: origin, configuration: configuration, allowsLoopback: endpoints.allowsLoopback), url)
    }

    static func client(for origin: URL, configuration: GuangyapanConfiguration, allowsLoopback: Bool,
                       interval: TimeInterval = 0, timeout: TimeInterval? = nil) throws -> ContentHTTPClient {
        let loopback = allowsLoopback && origin.host == "127.0.0.1"
        guard origin.scheme == "https" || (loopback && origin.scheme == "http") else {
            throw GuangyapanError.invalidResponse
        }
        return try ContentHTTPClient(configuration: .init(baseURL: origin, allowsInsecureHTTP: loopback,
                                                          timeout: timeout ?? configuration.timeout,
                                                          maxConcurrentRequests: 8, requestInterval: interval,
                                                          maxResponseBytes: 2 * 1024 * 1024))
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw GuangyapanError.invalidResponse }
    }

    static func serviceError(_ code: Int) -> any Error {
        switch code {
        case 101: RemoteSyncError.network("光鸭 OpenAPI 服务错误 (101)")
        case 111, 123, 128, 164, 167, 430: RemoteSyncError.permissionDenied(path: "光鸭云盘")
        case 117: RemoteSyncError.authenticationFailed(reason: "光鸭云盘访问令牌无效")
        case 146, 149: RemoteSyncError.notFound(path: "光鸭云盘条目")
        default: GuangyapanError.service(code: code)
        }
    }

    static func mapped(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError: RemoteSyncError.cancelled
        case ContentServerError.redirectRejected: GuangyapanError.redirectRejected
        case ContentServerError.resourceLimit: GuangyapanError.resourceLimit
        case ContentServerError.invalidReference: GuangyapanError.invalidReference
        case is ContentServerError: GuangyapanError.invalidResponse
        default: error
        }
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let code: Int
        let data: Value?

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            code = try values.decode(Int.self, forKey: .code)
            data = code == 0 ? try values.decodeIfPresent(Value.self, forKey: .data) : nil
        }

        private enum CodingKeys: String, CodingKey { case code, data }
    }
}
