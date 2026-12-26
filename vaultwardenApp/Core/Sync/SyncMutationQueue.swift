import CryptoKit
import Foundation
import Security

nonisolated enum VaultMutationEntity: String, Codable, Sendable {
    case cipher
    case folder
    case send
    case sendPassword
}

nonisolated enum VaultMutationState: String, Codable, Sendable {
    case pending
    case conflicted
    case failed
}

/// A local projection is stored with the encrypted request so a cached `/sync`
/// response can never erase edits that have not reached the server yet.
nonisolated enum VaultMutationProjection: Codable, Sendable {
    case upsertItem(VaultItem)
    case trashItem(id: UUID, deletedAt: Date)
    case restoreItem(id: UUID)
    case archiveItem(id: UUID, archivedAt: Date)
    case unarchiveItem(id: UUID)
    case deleteItem(id: UUID)
    case upsertFolder(folder: VaultFolder, previousName: String?)
    case deleteFolder(id: UUID, name: String)
    case upsertSend(SendItem)
    case deleteSend(id: UUID)
}

nonisolated struct PreparedVaultMutation: Identifiable, Codable, Sendable {
    var id = UUID()
    let accountReference: String
    let entity: VaultMutationEntity
    var entityID: String
    var method: String
    var path: String
    var body: Data? = nil
    var projection: VaultMutationProjection
    var baseRevision: Date? = nil
    var createdAt = Date()
    var attemptCount = 0
    var revisionRetryCount = 0
    var nextAttemptAt = Date()
    var lastError: String?
    var state = VaultMutationState.pending

    var isCreate: Bool { method == "POST" }
}

/// Identity and revision the server assigned to an uploaded change.
nonisolated struct VaultMutationReceipt: Decodable, Equatable, Sendable {
    let id: String
    let revisionDate: String?
}

nonisolated enum MutationQueueError: LocalizedError {
    case invalidKey
    case invalidPayload
    case keychain(OSStatus)
    case random(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidKey: "The offline change queue key is invalid."
        case .invalidPayload: "The encrypted offline change queue is damaged."
        case let .keychain(status): "The offline change queue Keychain access failed (\(status))."
        case let .random(status): "The offline change queue key could not be generated (\(status))."
        }
    }
}

actor SyncMutationQueue {
    private let keychainService = "xyz.0xmwehehe.vaultwardenApp.mutation-queue"

    private var inFlightID: UUID?
    /// Lets an edit prepared before the next sync target the item the server just created.
    private var createdReceipts: [String: VaultMutationReceipt] = [:]

    func enqueue(_ mutation: PreparedVaultMutation) throws {
        var mutation = mutation
        if let receipt = createdReceipts[createdKey(mutation)] {
            mutation.retarget(to: receipt)
        }
        var values = try load(reference: mutation.accountReference)

        // An upload in progress is never replaced: its completion would discard the newer edit.
        if let index = values.lastIndex(where: { $0.isSameEntity(as: mutation) && $0.state == .pending }),
           values[index].id != inFlightID,
           values[index].canBeReplaced(by: mutation) {
            if values[index].isCreate, mutation.isDeleteProjection {
                values.remove(at: index)
            } else {
                values[index] = values[index].replaced(by: mutation)
            }
        } else {
            values.append(mutation)
        }
        try save(values, reference: mutation.accountReference)
    }

    func all(reference: String) throws -> [PreparedVaultMutation] {
        try load(reference: reference)
    }

    /// Marks the oldest sendable change as in flight. Later changes to an entity wait for earlier ones.
    func claimNext(
        reference: String,
        excluding attempted: Set<UUID>,
        at date: Date = Date()
    ) throws -> PreparedVaultMutation? {
        let pending = try load(reference: reference)
            .filter { $0.state == .pending }
            .sorted { $0.createdAt < $1.createdAt }
        for (index, mutation) in pending.enumerated() {
            guard !attempted.contains(mutation.id), mutation.nextAttemptAt <= date,
                  !pending[..<index].contains(where: { $0.isSameEntity(as: mutation) }) else { continue }
            inFlightID = mutation.id
            return mutation
        }
        return nil
    }

    func update(_ mutation: PreparedVaultMutation) throws {
        var values = try load(reference: mutation.accountReference)
        guard let index = values.firstIndex(where: { $0.id == mutation.id }) else { return }
        values[index] = mutation
        try save(values, reference: mutation.accountReference)
    }

    /// Removes an uploaded change and points any newer change to the same entity at the server's result.
    func complete(_ mutation: PreparedVaultMutation, receipt: VaultMutationReceipt?) throws {
        inFlightID = nil
        if mutation.isCreate, let receipt { createdReceipts[createdKey(mutation)] = receipt }
        var values = try load(reference: mutation.accountReference)
        values.removeAll { $0.id == mutation.id }
        if let receipt {
            for index in values.indices where values[index].isSameEntity(as: mutation) {
                values[index].retarget(to: receipt)
            }
        }
        try save(values, reference: mutation.accountReference)
    }

    /// Returns an unsent change to the queue, letting a newer edit made during the upload replace it.
    func release(_ mutation: PreparedVaultMutation) throws {
        inFlightID = nil
        var values = try load(reference: mutation.accountReference)
        guard let index = values.firstIndex(where: { $0.id == mutation.id }) else { return }
        values[index] = mutation
        if let newer = values.indices.first(where: {
            $0 != index && values[$0].isSameEntity(as: mutation) && values[$0].createdAt >= mutation.createdAt
        }), mutation.canBeReplaced(by: values[newer]) {
            values[index] = mutation.replaced(by: values[newer])
            values.remove(at: newer)
        }
        try save(values, reference: mutation.accountReference)
    }

    func remove(id: UUID, reference: String) throws {
        if inFlightID == id { inFlightID = nil }
        var values = try load(reference: reference)
        values.removeAll { $0.id == id }
        try save(values, reference: reference)
    }

    func resetBlocked(reference: String) throws {
        var values = try load(reference: reference)
        for index in values.indices where values[index].state != .pending {
            values[index].state = .pending
            values[index].nextAttemptAt = Date()
            values[index].lastError = nil
        }
        try save(values, reference: reference)
    }

    func delete(reference: String) throws {
        let url = try queueURL(reference: reference)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let status = SecItemDelete(keyQuery(reference: reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MutationQueueError.keychain(status)
        }
    }

    private func createdKey(_ mutation: PreparedVaultMutation) -> String {
        "\(mutation.accountReference)|\(mutation.entity.rawValue)|\(mutation.entityID)"
    }

    private func load(reference: String) throws -> [PreparedVaultMutation] {
        let url = try queueURL(reference: reference)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let encrypted = try Data(contentsOf: url)
        let key = try queueKey(reference: reference, createIfMissing: false)
        guard let box = try? AES.GCM.SealedBox(combined: encrypted),
              let data = try? AES.GCM.open(box, using: key),
              let values = try? JSONDecoder().decode([PreparedVaultMutation].self, from: data) else {
            throw MutationQueueError.invalidPayload
        }
        return values
    }

    private func save(_ values: [PreparedVaultMutation], reference: String) throws {
        let url = try queueURL(reference: reference)
        if values.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        let data = try JSONEncoder().encode(values)
        let key = try queueKey(reference: reference, createIfMissing: true)
        let sealed = try AES.GCM.seal(data, using: key)
        guard let combined = sealed.combined else { throw MutationQueueError.invalidPayload }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try combined.write(to: url, options: ClientPlatform.encryptedFileWritingOptions)
    }

    private func queueURL(reference: String) throws -> URL {
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let digest = SHA256.hash(data: Data(reference.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("MutationQueue", isDirectory: true)
            .appendingPathComponent("\(digest).queue", isDirectory: false)
    }

    private func queueKey(reference: String, createIfMissing: Bool) throws -> SymmetricKey {
        var query = keyQuery(reference: reference)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, data.count == 32 else { throw MutationQueueError.invalidKey }
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, createIfMissing else { throw MutationQueueError.keychain(status) }

        var bytes = [UInt8](repeating: 0, count: 32)
        let randomStatus = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard randomStatus == errSecSuccess else { throw MutationQueueError.random(randomStatus) }
        let data = Data(bytes)
        var add = keyQuery(reference: reference)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw MutationQueueError.keychain(addStatus) }
        return SymmetricKey(data: data)
    }

    private func keyQuery(reference: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: reference
        ]
    }
}

private extension PreparedVaultMutation {
    nonisolated var isDeleteProjection: Bool {
        switch projection {
        case .deleteItem, .deleteFolder, .deleteSend: true
        default: false
        }
    }

    nonisolated func isSameEntity(as other: PreparedVaultMutation) -> Bool {
        entity == other.entity && entityID == other.entityID
    }

    /// Archive, trash and restore do not carry the item's fields, so they must not replace an edit.
    nonisolated func canBeReplaced(by newer: PreparedVaultMutation) -> Bool {
        isCreate || newer.isDeleteProjection || (method == newer.method && path == newer.path)
    }

    nonisolated func replaced(by newer: PreparedVaultMutation) -> PreparedVaultMutation {
        var replacement = newer
        replacement.id = id
        replacement.createdAt = createdAt
        if isCreate {
            replacement.method = method
            replacement.path = path
        }
        return replacement
    }

    nonisolated mutating func retarget(to receipt: VaultMutationReceipt) {
        if isCreate {
            method = "PUT"
            path += "/\(receipt.id)"
        } else {
            path = path.replacingOccurrences(of: entityID, with: receipt.id)
        }
        entityID = receipt.id
        if let serverID = UUID(uuidString: receipt.id) { projection = projection.replacingID(with: serverID) }

        guard entity == .cipher, let revisionDate = receipt.revisionDate, let body,
              var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
        object["lastKnownRevisionDate"] = revisionDate
        self.body = (try? JSONSerialization.data(withJSONObject: object)) ?? body
        baseRevision = ServerDateParser.parse(revisionDate) ?? baseRevision
    }
}

private extension VaultMutationProjection {
    nonisolated func replacingID(with id: UUID) -> VaultMutationProjection {
        switch self {
        case var .upsertItem(item):
            item.id = id
            return .upsertItem(item)
        case let .trashItem(_, deletedAt): return .trashItem(id: id, deletedAt: deletedAt)
        case .restoreItem: return .restoreItem(id: id)
        case let .archiveItem(_, archivedAt): return .archiveItem(id: id, archivedAt: archivedAt)
        case .unarchiveItem: return .unarchiveItem(id: id)
        case .deleteItem: return .deleteItem(id: id)
        case .upsertFolder(var folder, let previousName):
            folder.id = id
            return .upsertFolder(folder: folder, previousName: previousName)
        case let .deleteFolder(_, name): return .deleteFolder(id: id, name: name)
        case var .upsertSend(send):
            send.id = id
            return .upsertSend(send)
        case .deleteSend: return .deleteSend(id: id)
        }
    }
}
