import SwiftUI
import Combine

#if os(macOS)
@MainActor enum WorkspacePreferenceWrites {
    private struct Key: Hashable {
        let store: ObjectIdentifier
        let name: String
    }
    private struct Write: @unchecked Sendable {
        let id = UUID()
        let store: UserDefaults
        let key: String
        // UserDefaults property-list values are encoded before enqueuing.
        let value: Any
        func persist() { store.set(value, forKey: key) }
    }

    private static let queue = DispatchQueue(label: "CatLive workspace preferences", qos: .utility)
    private static var pending: [Key: Write] = [:]
    private static var scheduled: Task<Void, Never>?

    static func value(for key: String, store: UserDefaults) -> Any? {
        pending[Key(store: ObjectIdentifier(store), name: key)]?.value ?? store.object(forKey: key)
    }

    static func set(_ value: Any, for key: String, store: UserDefaults) {
        let identity = Key(store: ObjectIdentifier(store), name: key)
        pending[identity] = Write(store: store, key: key, value: value)
        scheduled?.cancel()
        scheduled = Task {
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled else { return }
            let batch = pending
            await withCheckedContinuation { continuation in
                queue.async {
                    for write in batch.values { write.persist() }
                    continuation.resume()
                }
            }
            for (key, write) in batch where pending[key]?.id == write.id {
                pending[key] = nil
            }
            DesktopPreferenceCache.shared.refresh()
        }
    }

    static func hasPendingValue(for key: String, store: UserDefaults) -> Bool {
        pending[Key(store: ObjectIdentifier(store), name: key)] != nil
    }

    static func flushForTermination() {
        scheduled?.cancel()
        let batch = pending
        queue.sync { for write in batch.values { write.persist() } }
        pending.removeAll()
    }
}

/// AppStorage invalidates every reader of a defaults suite on some macOS
/// versions. Workspace roots subscribe to the value of their own key instead.
@MainActor private protocol DesktopPreferenceObserver: AnyObject {
    func refresh()
}

@MainActor private final class DesktopPreferenceEntry<Value: Hashable>: ObservableObject, DesktopPreferenceObserver {
    @Published private(set) var value: Value
    private let read: () -> Value
    private let write: (Value) -> Void
    private let deferred: Bool
    private let isPending: () -> Bool

    init(read: @escaping () -> Value, write: @escaping (Value) -> Void,
         deferred: Bool, isPending: @escaping () -> Bool) {
        self.read = read
        self.write = write
        self.deferred = deferred
        self.isPending = isPending
        value = read()
    }

    func refresh() {
        guard !isPending() else { return }
        let latest = read()
        if value != latest { value = latest }
    }

    func save(_ newValue: Value) {
        if deferred {
            guard value != newValue else { return }
            write(newValue)
            value = newValue
        } else {
            write(newValue)
            refresh()
        }
    }
}

@MainActor private final class DesktopPreferenceCache {
    static let shared = DesktopPreferenceCache()
    private struct Key: Hashable {
        let domain: ObjectIdentifier
        let name: String
        let type: ObjectIdentifier
        let fallback: AnyHashable
    }
    private var entries: [Key: DesktopPreferenceObserver] = [:]

    private init() {
        for name in [UserDefaults.didChangeNotification, NSApplication.didBecomeActiveNotification] {
            // Defaults notifications can arrive on the writer's thread.
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.refresh() }
                } else {
                    DispatchQueue.main.async { self?.refresh() }
                }
            }
        }
    }

    fileprivate func refresh() {
        // Separate UserDefaults instances can address the same suite. Read each
        // unique workspace setting once, regardless of how many rows display it.
        for entry in entries.values { entry.refresh() }
    }

    func entry<Value: Hashable>(for key: String, store: UserDefaults, fallback: Value,
                                decode: @escaping (UserDefaults, String) -> Value?, encode: @escaping (Value) -> Any) -> DesktopPreferenceEntry<Value> {
        let identity = Key(domain: ObjectIdentifier(store), name: key, type: ObjectIdentifier(Value.self), fallback: AnyHashable(fallback))
        if let cached = entries[identity] as? DesktopPreferenceEntry<Value> { return cached }
        let panelPreference = key.hasPrefix("jaras.layout.mixer.") ||
            key.hasPrefix("jaras.remote.layout.mixer.") || key == "jaras.footerMixerHeight" || key == "jaras.layout.library.open"
        let deferred = panelPreference && store === WorkspaceLayoutPreferences.storage
        let entry = DesktopPreferenceEntry(read: { decode(store, key) ?? fallback }, write: { value in
            if deferred { WorkspacePreferenceWrites.set(encode(value), for: key, store: store) }
            else { store.set(encode(value), forKey: key) }
        }, deferred: deferred, isPending: {
            deferred && WorkspacePreferenceWrites.hasPendingValue(for: key, store: store)
        })
        entries[identity] = entry
        return entry
    }
}

@MainActor @propertyWrapper struct WorkspacePreference<Value: Hashable>: DynamicProperty {
    @ObservedObject private var entry: DesktopPreferenceEntry<Value>

    private init(_ fallback: Value, _ key: String, _ store: UserDefaults,
                 read: @escaping (UserDefaults, String) -> Value?, write: @escaping (Value) -> Any) {
        entry = DesktopPreferenceCache.shared.entry(for: key, store: store, fallback: fallback, decode: read, encode: write)
    }

    // Use the same typed conversions as AppStorage for older defaults written
    // as integers or strings. Missing values keep the declaring view's fallback.
    private init(_ fallback: Value, _ key: String, _ store: UserDefaults,
                 scalar: @escaping (UserDefaults, String) -> Value) {
        self.init(fallback, key, store, read: { $0.object(forKey: $1) == nil ? nil : scalar($0, $1) }, write: { $0 })
    }

    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value == Double {
        self.init(wrappedValue, key, store, scalar: { $0.double(forKey: $1) })
    }
    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value == Bool {
        self.init(wrappedValue, key, store, scalar: { $0.bool(forKey: $1) })
    }
    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value == Int {
        self.init(wrappedValue, key, store, scalar: { $0.integer(forKey: $1) })
    }
    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value == String {
        self.init(wrappedValue, key, store, read: { $0.string(forKey: $1) }, write: { $0 })
    }
    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value == Data {
        self.init(wrappedValue, key, store, read: { $0.data(forKey: $1) }, write: { $0 })
    }

    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value: RawRepresentable, Value.RawValue == String {
        self.init(wrappedValue, key, store, read: { $0.string(forKey: $1).flatMap(Value.init(rawValue:)) }, write: { $0.rawValue })
    }

    init(wrappedValue: Value, _ key: String, store: UserDefaults = .standard) where Value: RawRepresentable, Value.RawValue == Int {
        self.init(wrappedValue, key, store, read: { store, key in
            guard store.object(forKey: key) != nil else { return nil }
            return Value(rawValue: store.integer(forKey: key))
        }, write: { $0.rawValue })
    }

    var wrappedValue: Value {
        get { entry.value }
        nonmutating set { entry.save(newValue) }
    }

    var projectedValue: Binding<Value> { Binding(get: { entry.value }, set: { entry.save($0) }) }
    var values: AnyPublisher<Value, Never> { entry.$value.eraseToAnyPublisher() }
}
#else
typealias WorkspacePreference<Value> = AppStorage<Value>
#endif
