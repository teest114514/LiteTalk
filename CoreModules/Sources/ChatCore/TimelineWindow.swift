/// Ordered, bounded presentation data. Trimming does not affect stored history.
public struct TimelineWindow<Row: Equatable, ID: Hashable> {
    public enum Direction { case older, newer }

    public private(set) var rows: [Row] = []
    public private(set) var hasOlder = false
    public private(set) var hasNewer = false
    private var direction: Direction = .newer
    private let id: (Row) -> ID
    private let ordered: (Row, Row) -> Bool

    public init(id: @escaping (Row) -> ID, ordered: @escaping (Row, Row) -> Bool) {
        self.id = id
        self.ordered = ordered
    }

    public var exceedsLimit: Bool { rows.count > 300 }

    public mutating func reset(_ rows: [Row], older: Bool, newer: Bool) {
        self.rows = rows
        hasOlder = older
        hasNewer = newer
        direction = .newer
    }

    public mutating func extend(_ page: [Row], direction: Direction, more: Bool) {
        self.direction = direction
        switch direction {
        case .older: hasOlder = more
        case .newer: hasNewer = more
        }
        if !page.isEmpty { rows = merge(rows, with: page) }
    }

    /// Input rows have already been reprojected and sorted off the main thread.
    public mutating func refresh(_ existing: [Row], latest: [Row], latestHasOlder: Bool, following: Bool) {
        if hasNewer {
            if existing.isEmpty {
                reset(latest, older: latestHasOlder, newer: false)
            } else {
                rows = existing
            }
            return
        }
        let incoming = Set(latest.map(id))
        if existing.isEmpty || !existing.contains(where: { incoming.contains(id($0)) }) {
            if !existing.isEmpty && !following {
                rows = existing
                hasNewer = true
            } else {
                reset(latest, older: latestHasOlder, newer: false)
            }
            return
        }
        rows = merge(existing, with: latest)
        if !latestHasOlder { hasOlder = false }
        direction = .newer
    }

    /// Keep the anchor plus a nearby band. Let the view call this only after
    /// dragging/deceleration has settled. Return whether leading rows moved.
    @discardableResult
    public mutating func compact(keeping anchor: ID?) -> Bool {
        let limit = 300
        guard exceedsLimit else { return false }
        let overflow = rows.count - limit
        let index = anchor.flatMap { key in rows.firstIndex { id($0) == key } }
        let preferred = direction == .older ? 0 : overflow
        // Protect a viewport-sized margin around the anchor, not just its ID.
        let first = index.map { anchorIndex in
            let minimum = max(0, anchorIndex + 31 - limit)
            let maximum = min(overflow, max(0, anchorIndex - 30))
            return min(maximum, max(minimum, preferred))
        } ?? preferred
        hasOlder = hasOlder || first > 0
        hasNewer = hasNewer || first + limit < rows.count
        rows = Array(rows[first..<(first + limit)])
        return first > 0
    }

    private func merge(_ original: [Row], with replacements: [Row]) -> [Row] {
        let replaced = Set(replacements.map(id))
        var result: [Row] = []
        result.reserveCapacity(original.count + replacements.count)
        var i = 0
        var j = 0
        while i < original.count || j < replacements.count {
            if i < original.count && replaced.contains(id(original[i])) { i += 1; continue }
            if j == replacements.count || (i < original.count && ordered(original[i], replacements[j])) {
                result.append(original[i]); i += 1
            } else {
                result.append(replacements[j]); j += 1
            }
        }
        return result
    }
}
