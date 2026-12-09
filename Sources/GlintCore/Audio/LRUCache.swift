import Foundation

/// Thread-safe, cost-bounded LRU cache for PCM audio buffers and waveform overviews.
public final class LRUCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private final class Node {
        let key: Key
        var value: Value
        var cost: Int
        weak var prev: Node?
        var next: Node?

        init(key: Key, value: Value, cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    private let lock = NSLock()
    private let maxTotalCost: Int
    private let maxCount: Int
    private var totalCost: Int = 0
    private var map: [Key: Node] = [:]
    private var head: Node? // Most recently used
    private var tail: Node? // Least recently used

    public init(maxTotalCost: Int, maxCount: Int = 1024) {
        self.maxTotalCost = max(1, maxTotalCost)
        self.maxCount = max(1, maxCount)
    }

    public var currentTotalCost: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalCost
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return map.count
    }

    public func value(forKey key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let node = map[key] else { return nil }
        moveToHead(node)
        return node.value
    }

    public func setValue(_ value: Value, forKey key: Key, cost: Int) {
        let effectiveCost = max(1, cost)
        guard effectiveCost <= maxTotalCost else {
            // Item alone exceeds entire cache budget; do not evict everything for it.
            return
        }

        lock.lock()
        defer { lock.unlock() }

        if let existing = map[key] {
            totalCost -= existing.cost
            existing.value = value
            existing.cost = effectiveCost
            totalCost += effectiveCost
            moveToHead(existing)
        } else {
            let node = Node(key: key, value: value, cost: effectiveCost)
            map[key] = node
            insertAtHead(node)
            totalCost += effectiveCost
        }

        evictIfNeeded()
    }

    public func removeValue(forKey key: Key) {
        lock.lock()
        defer { lock.unlock() }
        guard let node = map.removeValue(forKey: key) else { return }
        totalCost -= node.cost
        unlink(node)
    }

    deinit {
        removeAll()
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        // Iteratively break strong `next` chain to prevent deep recursive stack deallocation on large caches.
        var cursor = head
        while let node = cursor {
            cursor = node.next
            node.next = nil
        }
        map.removeAll()
        head = nil
        tail = nil
        totalCost = 0
    }

    /// Evicts least-recently-used entries until `totalCost <= targetCost`.
    public func trim(toCost targetCost: Int) {
        let clamped = max(0, targetCost)
        lock.lock()
        defer { lock.unlock() }
        while totalCost > clamped, let lru = tail {
            map.removeValue(forKey: lru.key)
            totalCost -= lru.cost
            unlink(lru)
        }
    }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func unlink(_ node: Node) {
        let p = node.prev
        let n = node.next
        p?.next = n
        n?.prev = p
        if head === node { head = n }
        if tail === node { tail = p }
        node.prev = nil
        node.next = nil
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        unlink(node)
        insertAtHead(node)
    }

    private func evictIfNeeded() {
        while (totalCost > maxTotalCost || map.count > maxCount), let lru = tail {
            map.removeValue(forKey: lru.key)
            totalCost -= lru.cost
            unlink(lru)
        }
    }
}
