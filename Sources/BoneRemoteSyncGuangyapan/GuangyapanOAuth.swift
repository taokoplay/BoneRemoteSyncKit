import Foundation
import BoneRemoteSyncContent
import BoneRemoteSyncCore

/// 宿主后端签发并转交给客户端的光鸭设备授权信息。
public struct GuangyapanDeviceAuthorization: Sendable, Decodable, CustomStringConvertible, CustomDebugStringConvertible {
    public let userCode: String
    public let verificationURL: URL
    public let verificationURIComplete: URL
    public let appAuthorizationURL: URL
    public let interval: TimeInterval
    let deviceCode: String
    let deadline: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code", userCode = "user_code", expiresIn = "expires_in", interval
        case verificationURL = "verification_url", verificationURIComplete = "verification_uri_complete"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceCode = try values.decode(String.self, forKey: .deviceCode)
        userCode = try values.decode(String.self, forKey: .userCode)
        let expiresIn = try values.decode(Int.self, forKey: .expiresIn)
        let seconds = try values.decode(Int.self, forKey: .interval)
        guard GuangyapanConfiguration.validToken(deviceCode), GuangyapanConfiguration.validIdentifier(userCode),
              expiresIn > 0, expiresIn <= 86_400, seconds > 0, seconds <= expiresIn else {
            throw GuangyapanError.invalidResponse
        }
        verificationURL = try Self.verificationURL(values.decode(String.self, forKey: .verificationURL))
        verificationURIComplete = try Self.verificationURL(values.decode(String.self, forKey: .verificationURIComplete))
        var app = URLComponents()
        app.scheme = "gyp"
        app.host = "auth"
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = verificationURIComplete.absoluteString.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw GuangyapanError.invalidResponse
        }
        app.percentEncodedQuery = "url=" + encoded
        guard let appURL = app.url else { throw GuangyapanError.invalidResponse }
        appAuthorizationURL = appURL
        interval = TimeInterval(seconds)
        deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(expiresIn)
    }

    public var description: String { "GuangyapanDeviceAuthorization(***)" }
    public var debugDescription: String { description }

    private static func verificationURL(_ text: String) throws -> URL {
        guard text.utf8.count <= 8192, text.utf8.allSatisfy({ (33...126).contains($0) }), !text.contains("\\"),
              let parts = URLComponents(string: text), parts.scheme == "https",
              parts.host == GuangyapanEndpoints.production.account.host, parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil, parts.fragment == nil, let url = parts.url else {
            throw GuangyapanError.invalidResponse
        }
        return url
    }
}

/// 设备授权或刷新得到的用户与 OAuth 凭据。由宿主保存在安全凭据存储中。
public struct GuangyapanToken: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let userID: String
    public let credential: RemoteCredential

    public var description: String { "GuangyapanToken(***)" }
    public var debugDescription: String { description }
}

public struct GuangyapanOAuth: Sendable {
    private let configuration: GuangyapanConfiguration
    private let endpoints: GuangyapanEndpoints

    public init(configuration: GuangyapanConfiguration) {
        self.init(configuration: configuration, endpoints: .production)
    }

    init(configuration: GuangyapanConfiguration, endpoints: GuangyapanEndpoints) {
        self.configuration = configuration
        self.endpoints = endpoints
    }

    /// 宿主展示授权页后调用，按设备响应的间隔轮询直到授权、到期或取消。
    public func waitForAuthorization(_ authorization: GuangyapanDeviceAuthorization, projectID: String,
                                     deviceID: String) async throws -> GuangyapanToken {
        guard GuangyapanConfiguration.validIdentifier(projectID), GuangyapanConfiguration.validIdentifier(deviceID) else {
            throw GuangyapanError.invalidConfiguration
        }
        let body = ["client_id": configuration.clientID, "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                    "device_code": authorization.deviceCode]
        let headers = ["x-client-id": configuration.clientID, "x-project-id": projectID, "x-device-id": deviceID]
        do {
            while true {
                try Task.checkCancellation()
                let remaining = authorization.deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw GuangyapanError.authorizationExpired }
                let delay = min(remaining, authorization.interval)
                try await Task.sleep(nanoseconds: UInt64((delay * 1_000_000_000).rounded(.up)))
                let requestBudget = authorization.deadline - ProcessInfo.processInfo.systemUptime
                guard requestBudget > 0 else { throw GuangyapanError.authorizationExpired }
                let client = try GuangyapanHTTP.client(for: endpoints.account, configuration: configuration,
                                                       allowsLoopback: endpoints.allowsLoopback,
                                                       timeout: min(configuration.timeout, requestBudget))
                let response = try await Self.exchange(client: client, headers: headers, body: body)
                guard ProcessInfo.processInfo.systemUptime < authorization.deadline else { throw GuangyapanError.authorizationExpired }
                if String(decoding: response.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "authorization_pending" {
                    continue
                }
                return try Self.token(from: response)
            }
        } catch {
            if !Task.isCancelled, ProcessInfo.processInfo.systemUptime >= authorization.deadline {
                throw GuangyapanError.authorizationExpired
            }
            throw GuangyapanHTTP.mapped(error)
        }
    }

    static func refresh(using http: GuangyapanHTTP, refreshToken: String) async throws -> GuangyapanToken {
        let clientID = http.configuration.clientID
        let response = try await exchange(client: http.account, headers: ["x-client-id": clientID],
                                          body: ["client_id": clientID, "grant_type": "refresh_token", "refresh_token": refreshToken])
        return try token(from: response, previousRefreshToken: refreshToken)
    }

    private static func exchange(client: ContentHTTPClient, headers: [String: String],
                                 body: [String: String]) async throws -> ContentHTTPResponse {
        do {
            return try await client.send(path: ["v1", "auth", "token"], method: "POST",
                                         body: JSONEncoder().encode(body), headers: headers, kind: .oauthToken)
        } catch { throw GuangyapanHTTP.mapped(error) }
    }

    private static func token(from response: ContentHTTPResponse, previousRefreshToken: String? = nil) throws -> GuangyapanToken {
        let denied = RemoteSyncError.authenticationFailed(reason: "光鸭授权失败，请重新授权")
        let reply: TokenReply
        do { reply = try GuangyapanHTTP.decode(TokenReply.self, from: response.data) }
        catch {
            if response.response.statusCode == 400 { throw denied }
            throw error
        }
        if let code = reply.code, code != 0 { throw GuangyapanHTTP.serviceError(code) }
        guard response.response.statusCode == 200, reply.error == nil else { throw denied }
        guard reply.tokenType?.lowercased() == "bearer", let access = reply.accessToken,
              GuangyapanConfiguration.validToken(access), let refresh = reply.refreshToken ?? previousRefreshToken,
              GuangyapanConfiguration.validToken(refresh), let sub = reply.sub, GuangyapanConfiguration.validIdentifier(sub),
              let expiry = reply.expiresIn, expiry > 0, expiry <= 31_536_000 else { throw GuangyapanError.invalidResponse }
        return .init(userID: sub, credential: .oauth(accessToken: access, refreshToken: refresh,
                                                      expiresAt: Date().addingTimeInterval(TimeInterval(expiry))))
    }

    private struct TokenReply: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let expiresIn: Int?
        let tokenType: String?
        let sub: String?
        let code: Int?
        let error: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in", tokenType = "token_type"
            case sub, code, error
        }
    }
}
