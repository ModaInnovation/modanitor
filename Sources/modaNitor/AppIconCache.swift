import AppKit
import Combine
import Foundation
import os

/// 应用图标的内存缓存。界面 `body` 只读这里，文件系统和 AppKit 取图标都在预热时做。
final class AppIconCache: ObservableObject, @unchecked Sendable {
    static let shared = AppIconCache()
    static let defaultLimit = 256

    typealias FileExists = @Sendable (String) -> Bool
    typealias IconLookup = @Sendable (String) -> NSImage?
    typealias ModifiedAt = @Sendable (String) -> TimeInterval?

    private struct Entry {
        var image: NSImage?
        var exists: Bool
        var modified: TimeInterval?
        var lastUsed: UInt64
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var clock: UInt64 = 0
        var generation: UInt64 = 0
        var fileChecks = 0
        var iconLookups = 0
    }

    private let storage = OSAllocatedUnfairLock(initialState: State())
    private let limit: Int
    private let fileExists: FileExists
    private let iconLookup: IconLookup
    private let modifiedAt: ModifiedAt

    init(
        limit: Int = AppIconCache.defaultLimit,
        fileExists: @escaping FileExists = { FileManager.default.fileExists(atPath: $0) },
        iconLookup: @escaping IconLookup = { NSWorkspace.shared.icon(forFile: $0) },
        modifiedAt: @escaping ModifiedAt = { AppIconCache.defaultModifiedAt($0) }
    ) {
        self.limit = max(1, limit)
        self.fileExists = fileExists
        self.iconLookup = iconLookup
        self.modifiedAt = modifiedAt
    }

    /// 只读内存。未命中时返回 nil，调用方不得在主线程补做文件或图标查找。
    func cachedImage(for path: String) -> NSImage? {
        storage.withLock { state in
            guard var entry = state.entries[path], entry.exists, let image = entry.image else { return nil }
            state.clock &+= 1
            entry.lastUsed = state.clock
            state.entries[path] = entry
            return image
        }
    }

    func contains(_ path: String) -> Bool {
        storage.withLock { $0.entries[path] != nil }
    }

    var count: Int { storage.withLock { $0.entries.count } }
    var fileCheckCount: Int { storage.withLock { $0.fileChecks } }
    var iconLookupCount: Int { storage.withLock { $0.iconLookups } }

    func resetCounters() {
        storage.withLock { state in
            state.fileChecks = 0
            state.iconLookups = 0
        }
    }

    /// 在后台解析图标。命中且修改时间未变时不再访问文件系统或 AppKit。
    func prewarm(_ paths: [String]) {
        var changed = false
        for path in paths where path.hasSuffix(".app") {
            if refresh(path) { changed = true }
        }
        if changed { notify() }
    }

    func invalidate(_ path: String) {
        let removed = storage.withLock { state -> Bool in
            state.generation &+= 1
            return state.entries.removeValue(forKey: path) != nil
        }
        if removed { notify() }
    }

    func invalidateAll() {
        storage.withLock { state in
            state.generation &+= 1
            state.entries.removeAll(keepingCapacity: true)
        }
        notify()
    }

    @discardableResult
    private func refresh(_ path: String) -> Bool {
        let snapshot = storage.withLock { state -> (cached: Entry?, generation: UInt64) in
            (state.entries[path], state.generation)
        }
        if let cached = snapshot.cached {
            storage.withLock { $0.fileChecks += 1 }
            let modified = modifiedAt(path)
            if cached.modified == modified {
                storage.withLock { state in
                    guard var entry = state.entries[path] else { return }
                    state.clock &+= 1
                    entry.lastUsed = state.clock
                    state.entries[path] = entry
                }
                return false
            }
        }

        storage.withLock { $0.fileChecks += 1 }
        let exists = fileExists(path)
        let modified = exists ? modifiedAt(path) : nil
        let image: NSImage?
        if exists {
            storage.withLock { $0.iconLookups += 1 }
            image = iconLookup(path)
        } else {
            image = nil
        }

        return storage.withLock { state in
            guard state.generation == snapshot.generation else { return false }
            state.clock &+= 1
            if state.entries[path] == nil, state.entries.count >= limit {
                evictOldest(&state)
            }
            state.entries[path] = Entry(image: image, exists: exists, modified: modified, lastUsed: state.clock)
            return true
        }
    }

    private func evictOldest(_ state: inout State) {
        guard let oldest = state.entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key else { return }
        state.entries.removeValue(forKey: oldest)
    }

    private func notify() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
        }
    }

    static func defaultModifiedAt(_ path: String) -> TimeInterval? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970
    }
}
