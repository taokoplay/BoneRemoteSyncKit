# 光鸭云盘

`BoneRemoteSyncGuangyapan` 自 `v0.10.0` 提供，由 `BoneRemoteSyncKit` 重导出。`RemoteSourceKind.guangyapan` 可用于来源选择器，`BoneRemoteSyncIcons.iconURL(for: .guangyapan)` 返回随包分发的 32×32 官网原图。[光鸭官网](https://www.guangyapan.com/) · [图标原文件](https://www.guangyapan.com/icon.png) · [官方 OpenAPI](https://app.guangyapan.com/pan/docs/open-api)

## 授权与连接

1. 申请光鸭开放平台的 `client_id`、`project_id` 和 `sign_secret`。宿主后端通过开放平台登记的出口 IP 签名调用 `POST /v1/auth/device/code`，将响应转给客户端。`sign_secret` 仅保存在宿主后端。
2. 客户端用 `JSONDecoder` 将响应解码为 `GuangyapanDeviceAuthorization`，拉起 `appAuthorizationURL`，或以 `verificationURIComplete` 展示二维码。通过 `GuangyapanOAuth.waitForAuthorization` 按官方间隔轮询，直到授权、到期或任务取消。
3. 把返回的 `GuangyapanToken.credential` 保存到宿主安全凭据存储。使用 `connect(_:expectedUserID:)` 核对业务接口返回的账号。已有 OAuth 令牌的宿主可以直接提供 `.oauth(accessToken:refreshToken:expiresAt:)`。

```swift
import Foundation
import BoneRemoteSyncKit

func connectGuangyapan(
    clientID: String,
    projectID: String,
    deviceID: String,
    deviceResponse: Data,
    present: (GuangyapanDeviceAuthorization) async throws -> Void,
    persist: @escaping @Sendable (GuangyapanToken) throws -> Void
) async throws -> GuangyapanSource {
    let configuration = try GuangyapanConfiguration(clientID: clientID)
    let authorization = try JSONDecoder().decode(GuangyapanDeviceAuthorization.self, from: deviceResponse)
    try await present(authorization)
    let token = try await GuangyapanOAuth(configuration: configuration)
        .waitForAuthorization(authorization, projectID: projectID, deviceID: deviceID)
    try persist(token)
    let source = GuangyapanSource(configuration: configuration, onTokenRefresh: persist)
    try await source.connect(token.credential, expectedUserID: token.userID)
    return source
}
```

业务请求携带 `x-client-id` 和 Bearer Token。来源在令牌接近到期或收到 `117` 时刷新，同一实例合并并发刷新。核对账号后，`onTokenRefresh` 将整份凭据写回安全存储。宿主应协调持有同一凭据的多个实例，避免竞争刷新。

## 浏览、下载与离线索引

- `list(path:request:)` 从 `/` 开始按路径浏览，调用方通过 `nextCursor` 消费分页。游标绑定会话、目录和分页选项。发现列表未覆盖全部条目时返回 `.partial`。
- `list(parentID:request:)` 与 `stat(id:)` 使用 SDK 返回的稳定 ID。按 ID 浏览时子项路径可能为 `nil`，按路径浏览会返回路径。`ctime` 和 `utime` 分别提供创建时间和更新时间，实际可用值取决于平台返回。
- `download(_:to:options:)` 下载原文件，校验传输长度并原子安装到目标。`connectedBinding()` 可用于 `RemoteBrowser.files` 与 Transfer。下载链接只在请求期间使用，文件服务器请求单独使用签名 URL。
- Catalog 使用 `.guangyapan(configuration:userID:)` 和凭据引用保存配置。`RemoteCatalogSessionFactory` 核对固定账号，轮换后的令牌写回同一安全凭据记录。

本版以官方默认开放的读取能力为范围。目录创建、重命名、移动与上传属于单独开通的应用权限，上传还依赖官方上传 SDK。完整文件下载提供字节进度与取消。`capabilities` 中的 Range、续传及强版本能力均为关闭。

## 验证

使用 `swift test --filter GuangyapanTests` 运行本地 HTTP 测试。真实连接验收需要已开通的光鸭应用及授权测试账号。
