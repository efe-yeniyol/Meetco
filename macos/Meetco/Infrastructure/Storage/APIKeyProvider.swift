import Foundation
import Observation

/// Thread-safe, in-memory cache in front of the Keychain so the key is read once per launch.
/// A failed read (for example a locked keychain at login) is not cached: it is retried after
/// `retryInterval`, so the app recovers without a relaunch and without hammering the Keychain.
final class APIKeyProvider: @unchecked Sendable {
    static let retryInterval: TimeInterval = 15

    private let store: APIKeyStoring
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var cached: String?
    private var loaded = false
    private var retryAfter: Date?

    init(store: APIKeyStoring, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.now = now
    }

    /// Returns the configured key, or nil. Never logs the value.
    func currentKey() -> String? {
        lock.withLock {
            if !loaded, retryAfter.map({ now() >= $0 }) ?? true {
                do {
                    cached = try store.loadAPIKey()
                    loaded = true
                    retryAfter = nil
                } catch {
                    Log.storage.error("Unable to read API key from Keychain: \(error.localizedDescription, privacy: .public)")
                    cached = nil
                    retryAfter = now().addingTimeInterval(Self.retryInterval)
                }
            }
            return cached
        }
    }

    var hasKey: Bool {
        guard let key = currentKey() else { return false }
        return !key.isEmpty
    }

    func save(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try store.saveAPIKey(trimmed)
        lock.withLock {
            cached = trimmed
            loaded = true
        }
    }

    func delete() throws {
        try store.deleteAPIKey()
        lock.withLock {
            cached = nil
            loaded = true
        }
    }

    /// "sk-…abcd" style preview for the UI.
    static func maskedPreview(of key: String) -> String {
        guard key.count > 8 else { return String(repeating: "•", count: key.count) }
        return "\(key.prefix(3))…\(key.suffix(4))"
    }
}

/// One `APIKeyProvider` per assistant provider, each backed by its own Keychain item.
/// OpenAI's provider is the same instance transcription uses.
final class APIKeyRegistry: Sendable {
    private let providers: [AssistantProvider: APIKeyProvider]

    init(openAI: APIKeyProvider, store: (AssistantProvider) -> APIKeyStoring) {
        var providers: [AssistantProvider: APIKeyProvider] = [.openAI: openAI]
        for provider in AssistantProvider.allCases where provider != .openAI {
            providers[provider] = APIKeyProvider(store: store(provider))
        }
        self.providers = providers
    }

    func keyProvider(for provider: AssistantProvider) -> APIKeyProvider {
        providers[provider]!
    }

    /// Whether `provider` can be called: it has a key, or needs none.
    func isReady(_ provider: AssistantProvider) -> Bool {
        !provider.requiresAPIKey || keyProvider(for: provider).hasKey
    }
}
