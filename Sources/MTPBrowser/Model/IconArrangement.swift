import Foundation
import CoreGraphics
import MTPKit

/// Finder's icon view “다음으로 정렬” choices.
enum IconArrangement: String, CaseIterable, Identifiable {
    case none        // 없음: icons stay where you put them
    case grid        // 자동 격자 정렬: free, but always snapped to the grid
    case name, kind, modified, created, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "없음"
        case .grid: "자동 격자 정렬"
        case .name: "이름"
        case .kind: "종류"
        case .modified: "수정일"
        case .created: "생성일"
        case .size: "크기"
        }
    }

    /// Free placement (positions are kept per folder) rather than a sorted grid.
    var isFree: Bool { self == .none || self == .grid }

    /// Keys usable for “아이콘 정리 방식” (one-off clean up in an order).
    static var keys: [IconArrangement] { [.name, .kind, .modified, .created, .size] }

    var sortOrder: [KeyPathComparator<MTPObject>]? {
        switch self {
        case .none, .grid: nil
        case .name: [KeyPathComparator(\MTPObject.name, comparator: .localizedStandard)]
        case .kind: [KeyPathComparator(\MTPObject.kindName, comparator: .localizedStandard)]
        case .modified: [KeyPathComparator(\MTPObject.sortDate, order: .reverse)]
        case .created: [KeyPathComparator(\MTPObject.sortCreated, order: .reverse)]
        case .size: [KeyPathComparator(\MTPObject.sortSize, order: .reverse)]
        }
    }
}

extension MTPObject {
    var sortCreated: Date { created ?? .distantPast }
}

/// Geometry of the icon grid (shared by the view and the clean-up commands).
struct IconGridMetrics {
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let columns: Int
    static let spacingX: CGFloat = 6
    static let spacingY: CGFloat = 14
    static let inset = CGPoint(x: 14, y: 16)

    init(iconSize: Double, width: CGFloat) {
        cellWidth = max(84, iconSize + 40)
        cellHeight = iconSize + 8 + 4 + 34
        let usable = max(cellWidth, width - Self.inset.x * 2)
        columns = max(1, Int((usable + Self.spacingX) / (cellWidth + Self.spacingX)))
    }

    func origin(col: Int, row: Int) -> CGPoint {
        CGPoint(x: Self.inset.x + CGFloat(col) * (cellWidth + Self.spacingX),
                y: Self.inset.y + CGFloat(row) * (cellHeight + Self.spacingY))
    }

    struct Cell: Hashable { var col: Int; var row: Int }

    /// Nearest grid cell to a cell origin (columns are not limited, so wide layouts survive).
    func cell(near p: CGPoint) -> Cell {
        Cell(col: max(0, Int(((p.x - Self.inset.x) / (cellWidth + Self.spacingX)).rounded())),
             row: max(0, Int(((p.y - Self.inset.y) / (cellHeight + Self.spacingY)).rounded())))
    }

    /// Nearest free cell to `p`, searching outwards ring by ring.
    func freeCell(near p: CGPoint, occupied: Set<Cell>) -> Cell {
        let c = cell(near: p)
        if !occupied.contains(c) { return c }
        for r in 1...400 {
            var best: Cell?
            var bestD = CGFloat.infinity
            for dy in -r...r {
                for dx in -r...r where abs(dx) == r || abs(dy) == r {
                    let n = Cell(col: c.col + dx, row: c.row + dy)
                    guard n.col >= 0, n.row >= 0, n.col < max(columns, c.col + 1), !occupied.contains(n) else { continue }
                    let o = origin(col: n.col, row: n.row)
                    let d = hypot(o.x - p.x, o.y - p.y)
                    if d < bestD { bestD = d; best = n }
                }
            }
            if let best { return best }
        }
        return c
    }

    /// First free cell in reading order.
    func nextFreeCell(occupied: Set<Cell>, from start: inout Int) -> Cell {
        while true {
            let c = Cell(col: start % columns, row: start / columns)
            start += 1
            if !occupied.contains(c) { return c }
        }
    }
}

extension BrowserModel {
    var iconMetrics: IconGridMetrics { IconGridMetrics(iconSize: iconSize, width: iconCanvasWidth) }

    /// Where each displayed item sits in free placement: its saved spot, or the next free
    /// grid cell (in the current sort order) for items that have never been placed.
    func resolvedIconPositions(for items: [MTPObject], metrics m: IconGridMetrics) -> [UInt32: CGPoint] {
        var result: [UInt32: CGPoint] = [:]
        var occupied = Set<IconGridMetrics.Cell>()
        for o in items { if let p = iconPositions[o.name] { result[o.handle] = p; occupied.insert(m.cell(near: p)) } }
        var cursor = 0
        for o in items where result[o.handle] == nil {
            let c = m.nextFreeCell(occupied: occupied, from: &cursor)
            occupied.insert(c)
            result[o.handle] = m.origin(col: c.col, row: c.row)
        }
        return result
    }

    /// Icons dragged inside the window: move them by `delta` (snapped to the grid in 자동 격자 정렬).
    func moveIcons(_ handles: Set<UInt32>, by delta: CGSize) {
        let items = displayedItems
        let m = iconMetrics
        let current = resolvedIconPositions(for: items, metrics: m)
        let moving = items.filter { handles.contains($0.handle) }
        guard !moving.isEmpty else { return }
        var positions = iconPositions
        // Freeze everything that is currently auto-placed so nothing else jumps around.
        for o in items where positions[o.name] == nil { positions[o.name] = current[o.handle] }
        var occupied = Set(items.filter { !handles.contains($0.handle) }.compactMap { positions[$0.name].map(m.cell(near:)) })
        for o in moving {
            guard let p = current[o.handle] else { continue }
            let target = CGPoint(x: max(0, p.x + delta.width), y: max(0, p.y + delta.height))
            if iconArrangement == .grid {
                let c = m.freeCell(near: target, occupied: occupied)
                occupied.insert(c)
                positions[o.name] = m.origin(col: c.col, row: c.row)
            } else {
                positions[o.name] = target
            }
        }
        iconPositions = positions
        saveIconPositions()
    }

    /// 아이콘 정리 / 선택 항목 정리: snap icons to the nearest free grid cell, keeping the layout.
    func cleanUpIcons(selectedOnly: Bool = false) {
        guard viewMode == .icons else { return }
        if !iconArrangement.isFree { iconArrangement = .none }
        let items = displayedItems
        let m = iconMetrics
        let current = resolvedIconPositions(for: items, metrics: m)
        let targets = items.filter { !selectedOnly || selection.contains($0.handle) }
        let targetSet = Set(targets.map(\.handle))
        var positions = iconPositions
        for o in items where positions[o.name] == nil { positions[o.name] = current[o.handle] }
        var occupied = Set(items.filter { !targetSet.contains($0.handle) }.compactMap { positions[$0.name].map(m.cell(near:)) })
        // Top-to-bottom, left-to-right so the arrangement reads the same afterwards.
        let ordered = targets.sorted {
            let a = current[$0.handle] ?? .zero, b = current[$1.handle] ?? .zero
            return a.y != b.y ? a.y < b.y : a.x < b.x
        }
        for o in ordered {
            guard let p = current[o.handle] else { continue }
            var c = m.freeCell(near: p, occupied: occupied)
            if c.col >= m.columns { c = m.freeCell(near: m.origin(col: m.columns - 1, row: c.row), occupied: occupied) }
            occupied.insert(c)
            positions[o.name] = m.origin(col: c.col, row: c.row)
        }
        iconPositions = positions
        saveIconPositions()
    }

    /// 아이콘 정리 방식 › key: lay every icon out in that order once; placement stays free afterwards.
    func cleanUpIcons(by key: IconArrangement) {
        guard let order = key.sortOrder else { return }
        if !iconArrangement.isFree { iconArrangement = .none }
        var list = items.filter { showHidden || !$0.name.hasPrefix(".") }
        list.sort(using: order)
        if foldersFirst { list = list.filter(\.isFolder) + list.filter { !$0.isFolder } }
        let m = iconMetrics
        var positions = iconPositions
        for (i, o) in list.enumerated() {
            positions[o.name] = m.origin(col: i % m.columns, row: i / m.columns)
        }
        iconPositions = positions
        saveIconPositions()
    }

    // MARK: Persistence (per device folder, by item name)

    private var iconPositionsKey: String? {
        guard let l = location, let e = entry else { return nil }
        return "\(e.serial)/\(l.storageID)/" + l.path.map(\.name).joined(separator: "/")
    }

    func loadIconPositions() {
        guard let key = iconPositionsKey,
              let all = UserDefaults.standard.dictionary(forKey: "iconPositions") as? [String: [String: [Double]]],
              let folder = all[key] else { iconPositions = [:]; return }
        iconPositions = folder.compactMapValues { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
    }

    func saveIconPositions() {
        guard let key = iconPositionsKey else { return }
        var all = UserDefaults.standard.dictionary(forKey: "iconPositions") as? [String: [String: [Double]]] ?? [:]
        all[key] = iconPositions.mapValues { [Double($0.x), Double($0.y)] }
        UserDefaults.standard.set(all, forKey: "iconPositions")
    }
}
