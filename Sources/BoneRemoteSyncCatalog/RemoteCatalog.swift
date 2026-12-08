import Foundation
import BoneRemoteSyncCore

/// Catalog 的配置、根目录选择、离线缓存和显式刷新协调器；不会自动启动后台同步或远端写操作。
public actor RemoteCatalog {
    public let store: SQLiteRemoteCatalogStore
    let sessions: RemoteCatalogSessionFactory
    private var activeRoots: Set<UUID> = []
    /// 创建 Catalog；sessions 负责按保存的来源绑定和权限打开会话。
    public init(store: SQLiteRemoteCatalogStore, sessions: RemoteCatalogSessionFactory) { self.store = store; self.sessions = sessions }

    /// Creates a new exclusive secret reference before switching the database binding.
    /// Rebinding never overwrites an existing secret. Old references remain for explicit host cleanup.
    @discardableResult
    /// 保存或替换网盘配置、凭据引用和多选访问权限（默认只读且读取必选）；使用 expectedRevision 防止丢失更新。
    public func saveSource(displayName: String, configuration: RemoteSourceConfiguration,
                           credential: RemoteCredential? = nil, permission: RemoteAccessPermission = .readOnly,
                           replacing sourceID: UUID? = nil,
                           expectedRevision: Int64? = nil) async throws -> RemoteSourceProfile {
        let correlationID = UUID()
        do {
            try configuration.validate()
            switch (configuration, credential) {
            case (.local, nil), (.webDAV, nil), (.webDAV, .some(.anonymous)),
                 (.webDAV, .some(.basic)), (.oneDrive, .some(.oauth)), (.iCloud, nil),
                 (.iCloud, .some(.anonymous)), (.baidu, .some(.oauth)), (.baidu, .some(.apiToken)),
                 (.guangyapan, .some(.oauth)): break
            default: throw RemoteCatalogError.invalidConfiguration
            }
            let previous: RemoteSourceProfile?
            if let sourceID {
                previous = try await store.profile(id: sourceID)
                guard expectedRevision == previous?.configurationRevision else { throw RemoteCatalogError.staleRevision }
            } else {
                guard expectedRevision == nil else { throw RemoteCatalogError.staleRevision }
                previous = nil
            }
            // Hold an exclusive use lease across the binding switch. Do not revoke a shared in-flight rotation.
            let oldLease: CatalogCredentialHandle?
            if let oldReference = previous?.credentialReference {
                oldLease = try CatalogCredentialCoordinator.shared.acquire(store: sessions.credentials, reference: oldReference)
            } else { oldLease = nil }
            defer { if let oldLease { CatalogCredentialCoordinator.shared.release(oldLease) } }
            let reference = credential.map { _ in UUID() }
            let profile = try RemoteSourceProfile(id: sourceID ?? UUID(), configurationRevision: (previous?.configurationRevision ?? 0) + 1,
                displayName: displayName, configuration: configuration, credentialReference: reference, permission: permission)
            if let credential, let reference { try sessions.credentials.insert(credential, reference: reference) }
            do {
                try Task.checkCancellation()
                try await store.saveProfile(profile, expectedRevision: expectedRevision)
                return profile
            } catch {
                // Compensate only our fresh exclusive item, and only with positive proof it is not referenced.
                // If the database cannot be read (or the process exits here), preserve the orphan for host reconciliation.
                if let reference, let profiles = try? await store.profiles(),
                   !profiles.contains(where: { $0.credentialReference == reference }) {
                    try? sessions.credentials.remove(reference: reference)
                }
                throw error
            }
        } catch {
            store.logger.record(error, component: .catalog, operation: .saveSource, correlationID: correlationID)
            throw error
        }
    }

    /// Connects with restored authorization, verifies the selection, then saves path + provider ID.
    @discardableResult
    /// 连接并验证来源目录后保存根目录选择和来源条目标识。
    public func selectRoot(sourceID: UUID, path: String, includeHidden: Bool = false,
                           defaultScope: RemoteCatalogRefreshScope = .children,
                           replacing rootID: UUID? = nil, expectedRevision: Int64? = nil) async throws -> RemoteCatalogRoot {
        let correlationID = UUID()
        do {
            try CatalogValidation.path(path)
            if let rootID {
                guard let expectedRevision, expectedRevision > 0, expectedRevision < Int64.max - 1 else { throw RemoteCatalogError.staleRevision }
                let old = try await store.selectionForManagement(id: rootID)
                guard old.sourceID == sourceID, old.selectionRevision == expectedRevision else { throw RemoteCatalogError.staleRevision }
            } else if expectedRevision != nil { throw RemoteCatalogError.staleRevision }
            let profile = try await store.profile(id: sourceID)
            let session = try await sessions.open(profile: profile)
            let entry: RemoteEntry
            do {
                entry = try await session.source.stat(path: path)
                guard entry.isDirectory, entry.path == path else { throw RemoteCatalogError.identityChanged }
                try Task.checkCancellation()
                await session.close()
            } catch { await session.close(); throw error }
            guard try await store.profile(id: sourceID) == profile else { throw RemoteCatalogError.staleRevision }
            if rootID == nil && expectedRevision != nil { throw RemoteCatalogError.staleRevision }
            let root = try RemoteCatalogRoot(id: rootID ?? UUID(), sourceID: sourceID, bindingID: profile.bindingID,
                selectionRevision: (expectedRevision ?? 0) + 1, path: path, entryID: entry.id,
                includeHidden: includeHidden, defaultScope: defaultScope)
            try await store.saveRoot(root, expectedRevision: expectedRevision)
            return root
        } catch {
            store.logger.record(error, component: .catalog, operation: .selectRoot, correlationID: correlationID)
            throw error
        }
    }

    /// Explicitly refreshes a directory or subtree. Cached queries never invoke this operation.
    /// 显式刷新目录或子树；缓存查询不会隐式触发网络操作。
    public func refresh(rootID: UUID, directory: String? = nil, options: RemoteCatalogRefreshOptions? = nil) async throws -> RemoteCatalogRefreshReport {
        var correlationID = UUID()
        do {
            guard activeRoots.insert(rootID).inserted else { throw RemoteCatalogError.busy }
            defer { activeRoots.remove(rootID) }
            try Task.checkCancellation()
            var root = try await store.root(id: rootID)
            let options = options ?? .init(scope: root.defaultScope)
            try options.validate()
            if directory == nil {
                root = try await recoverRootIfMissing(root)
            }
            let run = try await store.beginRun(rootID: rootID, path: directory ?? root.path, scope: options.scope)
            correlationID = run.id
            let coordinator = CatalogRefreshCoordinator(store: store, sessions: sessions, run: run, options: options)
            let report = await coordinator.runRefresh()
            // These are scan outcomes, not evidence that run bookkeeping has committed.
            store.logger.recordRefreshReport(report)
            do { try await store.finishRun(run, state: report.state.rawValue, failures: report.failures, storageSummary: report.storageSummary) }
            catch { try? await store.finishRun(run, state: "interrupted"); throw error }
            return report
        } catch {
            store.logger.record(error, component: .catalog, operation: .refresh, correlationID: correlationID)
            throw error
        }
    }
    /// Verifies the persisted selection before a root refresh. A missing selection falls back to `/`.
    /// Permission, authorization and network failures are preserved and never trigger fallback.
    private func recoverRootIfMissing(_ root: RemoteCatalogRoot) async throws -> RemoteCatalogRoot {
        guard root.path != "/" else { return root }
        let profile = try await store.profile(id: root.sourceID)
        guard profile.bindingID == root.bindingID else { throw RemoteCatalogError.staleRevision }
        let session = try await sessions.open(profile: profile)
        do {
            _ = try await session.source.stat(path: root.path)
            await session.close()
            return root
        } catch RemoteSyncError.notFound {
            do {
                let sourceRoot = try await session.source.stat(path: "/")
                guard sourceRoot.isDirectory, sourceRoot.path == "/" else { throw RemoteCatalogError.identityChanged }
                await session.close()
                let recovered = try RemoteCatalogRoot(
                    id: root.id, sourceID: root.sourceID, bindingID: profile.bindingID,
                    selectionRevision: root.selectionRevision + 1, path: "/", entryID: sourceRoot.id,
                    includeHidden: root.includeHidden, defaultScope: root.defaultScope
                )
                try await store.saveRoot(recovered, expectedRevision: root.selectionRevision)
                return recovered
            } catch {
                await session.close()
                throw error
            }
        } catch {
            await session.close()
            throw error
        }
    }

    /// 读取离线目录缓存，不连接网盘也不触发刷新。
    public func listCached(rootID: UUID, directory: String, query: RemoteCatalogQuery = .init()) async throws -> RemoteCatalogSnapshot {
        let correlationID = UUID()
        do {
            return try await store.listCached(rootID: rootID, directory: directory, query: query)
        } catch {
            store.logger.record(error, component: .catalog, operation: .listCached, correlationID: correlationID)
            throw error
        }
    }
    /// 查询指定 root 最近一次完整 subtree 扫描的统计快照。
    /// - Parameter rootID: Catalog 根目录 ID。
    /// - Returns: 尚未完成完整扫描时返回 `nil`。
    public func storageSummary(rootID: UUID) async throws -> RemoteCatalogStorageSummary? {
        try await store.storageSummary(rootID: rootID)
    }

    /// 在宿主完成远端上传、删除或移动后，将相关缓存标记为过期。
    /// - Parameters:
    ///   - rootID: 受影响的 Catalog 根目录 ID。
    ///   - directory: 发生变化的目录路径；省略时使用 root 路径。
    public func invalidateCache(rootID: UUID, directory: String? = nil) async throws {
        try await store.invalidateCache(rootID: rootID, directory: directory)
    }
}
