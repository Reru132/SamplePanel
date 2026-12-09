import CoreFoundation
import Foundation

/// Fixed-capacity binary min-heap retaining the best `limit` elements under `precedes(a, b)` (`a` better than `b`).
/// Appends without heapifying while `count < limit`; heapifies lazily on the first `limit + 1`-th candidate so
/// selective queries pay O(N) instead of O(N log K). The worst retained element sits at `worst`.
internal struct TopKHeap<Element> {
    let limit: Int
    private var storage: [Element] = []
    private var isHeapified = false

    init(limit: Int) {
        self.limit = max(0, limit)
        storage.reserveCapacity(min(self.limit, 256))
    }

    var isFull: Bool { storage.count >= limit }
    var isEmpty: Bool { storage.isEmpty }
    var count: Int { storage.count }

    /// Ensures the worst retained element is at index 0 and returns it (non-nil iff `count > 0`).
    @inline(__always)
    mutating func worst(precedes: (Element, Element) -> Bool) -> Element? {
        guard !storage.isEmpty else { return nil }
        if !isHeapified { heapify(precedes: precedes) }
        return storage[0]
    }

    @inline(__always)
    mutating func appendUnchecked(_ element: Element) {
        storage.append(element)
    }

    @inline(__always)
    mutating func replaceWorst(with element: Element, precedes: (Element, Element) -> Bool) {
        storage[0] = element
        siftDown(0, precedes: precedes)
    }

    /// Inserts `element` if the heap has room or if `element` beats the current worst retained item.
    @inline(__always)
    mutating func insert(_ element: Element, precedes: (Element, Element) -> Bool) {
        guard limit > 0 else { return }
        if storage.count < limit {
            storage.append(element)
        } else {
            if !isHeapified { heapify(precedes: precedes) }
            if precedes(element, storage[0]) {
                storage[0] = element
                siftDown(0, precedes: precedes)
            }
        }
    }

    mutating func drainSorted(precedes: (Element, Element) -> Bool) -> [Element] {
        storage.sort(by: precedes)
        let out = storage
        storage = []
        isHeapified = false
        return out
    }

    private mutating func heapify(precedes: (Element, Element) -> Bool) {
        isHeapified = true
        for i in stride(from: (storage.count >> 1) - 1, through: 0, by: -1) {
            siftDown(i, precedes: precedes)
        }
    }

    @inline(__always)
    private mutating func siftDown(_ startIdx: Int, precedes: (Element, Element) -> Bool) {
        let n = storage.count
        var idx = startIdx
        while true {
            let left = (idx << 1) + 1
            if left >= n { break }
            let right = left + 1
            var worst = left
            if right < n && precedes(storage[left], storage[right]) { worst = right }
            if precedes(storage[idx], storage[worst]) {
                storage.swapAt(idx, worst)
                idx = worst
            } else { break }
        }
    }
}

/// Locale-faithful Finder natural-sort comparator (`String.localizedStandardCompare` semantics) avoiding
/// repeated Objective-C `NSString` bridging and allowing zero-copy UTF-8 comparisons directly from C buffers.
internal struct NaturalSortComparator {
    static let options: CFStringCompareFlags = [
        .compareCaseInsensitive,
        .compareNumerically,
        .compareWidthInsensitive,
        .compareForcedOrdering
    ]

    let locale: CFLocale?

    init() {
        self.locale = CFLocaleCopyCurrent()
    }

    @inline(__always)
    func compare(_ a: CFString, _ b: CFString) -> CFComparisonResult {
        let range = CFRange(location: 0, length: CFStringGetLength(a))
        return CFStringCompareWithOptionsAndLocale(a, b, range, Self.options, locale)
    }

    /// Compares a raw UTF-8 byte buffer against an already-bridged `CFString` without allocating a Swift `String`.
    /// Falls back to decoding if the bytes are not valid UTF-8.
    @inline(__always)
    func compareUTF8(_ ptr: UnsafePointer<UInt8>, length: Int, to other: CFString) -> CFComparisonResult {
        if let cf = CFStringCreateWithBytesNoCopy(
            kCFAllocatorDefault, ptr, length, CFStringBuiltInEncodings.UTF8.rawValue, false, kCFAllocatorNull
        ) {
            return compare(cf, other)
        }
        let str = String(decoding: UnsafeBufferPointer(start: ptr, count: length), as: UTF8.self)
        return compare(str as CFString, other)
    }

    /// Sorts `items` in-place by natural order of `key(item)`, bridging each key to `CFString` once (O(N) bridges).
    static func sortInPlace<T>(_ items: inout [T], by key: (T) -> String) {
        guard items.count > 1 else { return }
        let cmp = NaturalSortComparator()
        let keys = items.map { key($0) as CFString }
        let order = keys.indices.sorted { cmp.compare(keys[$0], keys[$1]) == .compareLessThan }
        let original = items
        for (dst, src) in order.enumerated() {
            items[dst] = original[src]
        }
    }
}
