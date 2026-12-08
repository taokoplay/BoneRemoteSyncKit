import Foundation

/// 光鸭开放平台分配的公开应用 ID，以及单次请求超时。
public struct GuangyapanConfiguration: Sendable, Codable, Equatable {
    public let clientID: String
    public let timeout: TimeInterval

    public init(clientID: String, timeout: TimeInterval = 60) throws {
        guard Self.validIdentifier(clientID), timeout.isFinite, timeout > 0, timeout <= 86_400 else {
            throw GuangyapanError.invalidConfiguration
        }
        self.clientID = clientID
        self.timeout = timeout
    }

    private enum CodingKeys: String, CodingKey { case clientID, timeout }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(clientID: values.decode(String.self, forKey: .clientID),
                      timeout: values.decode(TimeInterval.self, forKey: .timeout))
    }

    package static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && value != "." && value != ".."
            && value.utf8.allSatisfy { (33...126).contains($0) && ![47, 92, 58].contains($0) }
    }

    static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 32_768 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

/// 结构化错误不携带服务端响应正文、下载链接或凭据。
public enum GuangyapanError: Error, Sendable, Equatable {
    case invalidConfiguration
    case invalidResponse
    case invalidReference
    case invalidCursor
    case resourceLimit
    case identityChanged
    case authorizationExpired
    case redirectRejected
    case service(code: Int)
}
