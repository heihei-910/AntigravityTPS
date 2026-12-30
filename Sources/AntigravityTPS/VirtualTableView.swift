import AppKit
import SwiftUI

struct TableColumnSpec {
    var id: String
    var title: String
    var width: CGFloat
    var minWidth: CGFloat
    var maxWidth: CGFloat
    var resizesWithTable: Bool
    var alignment: NSTextAlignment
    var monospacedDigits: Bool
    var isAccent: Bool

    init(
        id: String,
        title: String,
        width: CGFloat,
        minWidth: CGFloat? = nil,
        maxWidth: CGFloat = 1000,
        resizesWithTable: Bool = false,
        alignment: NSTextAlignment = .left,
        monospacedDigits: Bool = false,
        isAccent: Bool = false
    ) {
        self.id = id
        self.title = title
        self.width = width
        self.minWidth = minWidth ?? min(width, 60)
        self.maxWidth = maxWidth
        self.resizesWithTable = resizesWithTable
        self.alignment = alignment
        self.monospacedDigits = monospacedDigits
        self.isAccent = isAccent
    }
}

struct VirtualCellValue {
    var text: String
    var tooltip: String?
    var color: NSColor?
    var bold: Bool

    init(_ text: String, tooltip: String? = nil, color: NSColor? = nil, bold: Bool = false) {
        self.text = text
        self.tooltip = tooltip
        self.color = color
        self.bold = bold
    }
}

/// LRU page-cached virtual data source so `NSTableView` renders 100,000+ SQLite rows
/// at 120fps while keeping at most ~1,600 rows in memory.
final class PagedSQLiteRowProvider<Row> {
    private let pageSize = 200
    private let maxCachedPages = 8
    private var pages: [Int: [Row]] = [:]
    private var pageOrder: [Int] = []
    private var inflightPages: Set<Int> = []
    private let prefetchQueue = DispatchQueue(label: "local.antigravity.tps.prefetch", qos: .userInitiated)
    private let lock = NSLock()
    private let fetchPage: (Int, Int) -> [Row]
    private(set) var totalCount: Int
    private var generation = 0

    init(totalCount: Int, fetchPage: @escaping (Int, Int) -> [Row]) {
        self.totalCount = totalCount
        self.fetchPage = fetchPage
    }

    func reset(totalCount: Int) {
        lock.lock()
        self.totalCount = totalCount
        generation &+= 1
        pages.removeAll(keepingCapacity: true)
        pageOrder.removeAll(keepingCapacity: true)
        inflightPages.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    private func prefetchIfNeeded(pageIndex: Int) {
        let maxPage = max(0, (totalCount - 1) / pageSize)
        guard pageIndex >= 0 && pageIndex <= maxPage else { return }
        lock.lock()
        guard pages[pageIndex] == nil && !inflightPages.contains(pageIndex) else {
            lock.unlock()
            return
        }
        inflightPages.insert(pageIndex)
        let gen = generation
        lock.unlock()

        let fetcher = fetchPage
        let offset = pageIndex * pageSize
        let limit = pageSize
        prefetchQueue.async { [weak self] in
            let rows = fetcher(offset, limit)
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.inflightPages.remove(pageIndex)
            guard self.generation == gen else { return }
            self.storeLocked(pageIndex: pageIndex, rows: rows)
        }
    }

    private func storeLocked(pageIndex: Int, rows: [Row]) {
        pages[pageIndex] = rows
        if let pos = pageOrder.firstIndex(of: pageIndex) { pageOrder.remove(at: pos) }
        pageOrder.append(pageIndex)
        while pageOrder.count > maxCachedPages {
            let evicted = pageOrder.removeFirst()
            pages.removeValue(forKey: evicted)
        }
    }

    func row(at index: Int) -> Row? {
        guard index >= 0 && index < totalCount else { return nil }
        let pageIndex = index / pageSize
        let offsetInPage = index % pageSize

        // Trigger async neighbor prefetch once past 50% of current page
        if offsetInPage >= pageSize / 2 { prefetchIfNeeded(pageIndex: pageIndex + 1) }
        if offsetInPage < pageSize / 4 && pageIndex > 0 { prefetchIfNeeded(pageIndex: pageIndex - 1) }

        lock.lock()
        if let cached = pages[pageIndex] {
            if let pos = pageOrder.firstIndex(of: pageIndex) { pageOrder.remove(at: pos) }
            pageOrder.append(pageIndex)
            lock.unlock()
            return offsetInPage < cached.count ? cached[offsetInPage] : nil
        }
        lock.unlock()

        let fetched = fetchPage(pageIndex * pageSize, pageSize)
        lock.lock()
        storeLocked(pageIndex: pageIndex, rows: fetched)
        lock.unlock()
        return offsetInPage < fetched.count ? fetched[offsetInPage] : nil
    }
}

/// High-performance AppKit `NSTableView` wrapper with true cell reuse and zero SwiftUI diffing.
struct VirtualTableView<Row>: NSViewRepresentable {
    var columns: [TableColumnSpec]
    var version: Int
    var totalCount: Int
    var accentNSColor: NSColor
    var fetchPage: (Int, Int) -> [Row]
    var rowID: (Row) -> String
    var cellValue: (Row, String) -> VirtualCellValue
    var onSelect: (Row?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder

        let table = NSTableView()
        table.style = .inset
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.intercellSpacing = NSSize(width: 8, height: 2)

        for spec in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.id))
            col.title = spec.title
            col.width = spec.width
            col.minWidth = spec.minWidth
            col.maxWidth = spec.maxWidth
            col.resizingMask = spec.resizesWithTable ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            col.headerCell.alignment = spec.alignment
            table.addTableColumn(col)
        }

        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        scrollView.documentView = table
        context.coordinator.tableView = table
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        if coord.lastVersion != version || coord.provider.totalCount != totalCount {
            coord.lastVersion = version
            coord.provider = PagedSQLiteRowProvider(totalCount: totalCount, fetchPage: fetchPage)
            coord.tableView?.reloadData()
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: VirtualTableView
        var provider: PagedSQLiteRowProvider<Row>
        var lastVersion = -1
        weak var tableView: NSTableView?

        private let regularFont = NSFont.systemFont(ofSize: 11.5)
        private let monoFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        private let boldFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        private let boldMonoFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        private lazy var columnMap: [String: TableColumnSpec] = Dictionary(uniqueKeysWithValues: parent.columns.map { ($0.id, $0) })

        init(_ parent: VirtualTableView) {
            self.parent = parent
            self.provider = PagedSQLiteRowProvider(totalCount: parent.totalCount, fetchPage: parent.fetchPage)
            self.lastVersion = parent.version
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            provider.totalCount
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let item = provider.row(at: row) else { return nil }
            let colID = tableColumn.identifier.rawValue
            let spec = columnMap[colID]
            let val = parent.cellValue(item, colID)

            let cellID = NSUserInterfaceItemIdentifier("vcell.\(colID)")
            let textField: NSTextField
            if let recycled = tableView.makeView(withIdentifier: cellID, owner: nil) as? NSTextField {
                textField = recycled
            } else {
                textField = NSTextField(labelWithString: "")
                textField.identifier = cellID
                textField.lineBreakMode = .byTruncatingTail
                textField.maximumNumberOfLines = 1
                textField.cell?.truncatesLastVisibleLine = true
                textField.alignment = spec?.alignment ?? .left
            }

            textField.stringValue = val.text
            textField.toolTip = val.tooltip
            let isMono = spec?.monospacedDigits ?? false
            textField.font = val.bold ? (isMono ? boldMonoFont : boldFont) : (isMono ? monoFont : regularFont)
            if let explicitColor = val.color {
                textField.textColor = explicitColor
            } else if spec?.isAccent == true {
                textField.textColor = parent.accentNSColor
            } else {
                textField.textColor = .labelColor
            }
            return textField
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let tableView else { return }
            let row = tableView.selectedRow
            if row >= 0, let item = provider.row(at: row) {
                parent.onSelect(item)
            } else {
                parent.onSelect(nil)
            }
        }
    }
}
