import Foundation

/// Pressing one item in a selection keeps the group available for a drag.
/// A plain click collapses that selection only when the pointer is released.
public struct TimelinePointerSelection: Equatable {
    public private(set) var items: Set<UUID> = []
    public private(set) var anchor: UUID?
    private var pressed: UUID?
    private var additive = false
    private var active = false
    struct ItemSpan {
        let id: UUID
        let row: CGFloat
        let start: CGFloat
        let end: CGFloat
    }

    static func range(in spans: [ItemSpan], from anchor: UUID, to target: UUID, selected: Set<UUID> = []) -> Set<UUID> {
        guard anchor != target, let a = spans.first(where: { $0.id == anchor }),
              let b = spans.first(where: { $0.id == target }) else { return [target] }

        if a.row == b.row {
            func precedes(_ x: ItemSpan, _ y: ItemSpan) -> Bool {
                x.start == y.start ? x.id.uuidString < y.id.uuidString : x.start < y.start
            }
            let (first, last) = precedes(a, b) ? (a, b) : (b, a)
            var result = Set<UUID>()
            for item in spans where item.row == a.row && !precedes(item, first) && !precedes(last, item) {
                result.insert(item.id)
            }
            return result
        }

        let rows = min(a.row, b.row)...max(a.row, b.row)
        let source = selected.count > 1 ? spans.filter { $0.row == a.row && selected.contains($0.id) } : []
        var result: Set<UUID> = [anchor, target]
        if source.count < 2 {
            let start = min(a.start, b.start), end = max(a.end, b.end)
            for item in spans where rows.contains(item.row) && min(item.end, end) - max(item.start, start) > 1e-9 {
                result.insert(item.id)
            }
            return result
        }

        // Project the selected columns without filling gaps between separate clips.
        var columns: [Range<CGFloat>] = []
        for item in source.sorted(by: { $0.start < $1.start }) {
            result.insert(item.id)
            guard item.end - item.start > 1e-9 else { continue }
            if let last = columns.last, item.start <= last.upperBound {
                columns[columns.count - 1] = last.lowerBound..<max(last.upperBound, item.end)
            } else {
                columns.append(item.start..<item.end)
            }
        }
        for item in spans where item.row != a.row && rows.contains(item.row) {
            var low = 0, high = columns.count
            while low < high {
                let mid = low + (high - low) / 2
                if columns[mid].upperBound - item.start <= 1e-9 { low = mid + 1 } else { high = mid }
            }
            if low < columns.count, min(columns[low].upperBound, item.end) - max(columns[low].lowerBound, item.start) > 1e-9 {
                result.insert(item.id)
            }
        }
        return result
    }

    public init() {}
    public mutating func replace(_ ids: Set<UUID>, anchor: UUID? = nil) {
        items = ids
        self.anchor = anchor.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
    }
    public mutating func begin(_ item: UUID?, additive: Bool) {
        pressed = item; self.additive = additive; active = true
        guard let item else { return }
        anchor = item
        if additive {
            if !items.insert(item).inserted {
                items.remove(item)
                anchor = items.first
            }
        } else if !items.contains(item) { items = [item] }
    }
    public mutating func beginDrag() {
        if let pressed { items.insert(pressed); anchor = pressed }
    }
    public mutating func end(dragged: Bool) {
        guard active else { return }
        if !dragged && !additive { replace(pressed.map { [$0] } ?? []) }
        pressed = nil; active = false
    }
    public mutating func retain(_ available: Set<UUID>) {
        replace(items.intersection(available), anchor: anchor)
    }
}
