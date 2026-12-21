import AppKit
import Carbon
import SwiftUI

/// Keep one native table across library tabs. Reusing its visible cells avoids
/// diffing every project and rebuilding four SwiftUI hosts for each visible row.
struct ProjectLibraryTable: NSViewRepresentable {
    let projects: [ProjectSummary]
    @Binding var selection: ProjectSummary.ID?
    @Binding var sortOrder: [ProjectLibraryComparator]
    let open: (ProjectSummary) -> Void
    let requestDelete: (ProjectSummary) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = LibraryTableView()
        table.style = .inset
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityLabel("Projects")
        func column(_ field: ProjectLibrarySortField, _ title: String, min: CGFloat, width: CGFloat) {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(field.rawValue))
            column.title = title
            column.minWidth = min
            column.width = width
            column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: true)
            table.addTableColumn(column)
        }
        column(.title, "Project", min: 180, width: 260)
        column(.source, "Source", min: 140, width: 220)
        column(.lastOpened, "Last opened", min: 130, width: 160)
        column(.path, "Project file", min: 170, width: 260)
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClick(_:))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(self, in: table)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var parent: ProjectLibraryTable
        private var updating = false

        init(_ parent: ProjectLibraryTable) { self.parent = parent }

        func update(_ newValue: ProjectLibraryTable, in table: NSTableView) {
            updating = true
            defer { updating = false }
            let changed = parent.projects != newValue.projects
            parent = newValue
            let descriptors = parent.sortOrder.map {
                NSSortDescriptor(key: $0.field.rawValue, ascending: $0.order == .forward)
            }
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
            if changed {
                // reloadData discards the row views on each switch. Resize the
                // scrollable area and update only the cells AppKit already has.
                if table.numberOfRows != parent.projects.count { table.noteNumberOfRowsChanged() }
                table.enumerateAvailableRowViews { rowView, index in
                    guard let project = self.project(at: index) else { return }
                    for column in 0..<rowView.numberOfColumns {
                        (rowView.view(atColumn: column) as? LibraryCell)?.configure(project)
                    }
                }
            }
            let row = parent.selection.flatMap { id in parent.projects.firstIndex { $0.id == id } }
            if table.selectedRow != (row ?? -1) {
                table.selectRowIndexes(row.map { IndexSet(integer: $0) } ?? [], byExtendingSelection: false)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.projects.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let project = project(at: row), let id = tableColumn?.identifier,
                  let field = ProjectLibrarySortField(rawValue: id.rawValue) else { return nil }
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? LibraryCell ?? LibraryCell(field: field)
            cell.configure(project)
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            project(at: row)?.title
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            parent.selection = project(at: table.selectedRow)?.id
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating else { return }
            parent.sortOrder = tableView.sortDescriptors.compactMap { descriptor in
                guard let key = descriptor.key, let field = ProjectLibrarySortField(rawValue: key) else { return nil }
                return ProjectLibraryComparator(field: field, order: descriptor.ascending ? .forward : .reverse)
            }
        }

        private func project(at row: Int) -> ProjectSummary? {
            parent.projects.indices.contains(row) ? parent.projects[row] : nil
        }

        @objc func doubleClick(_ table: NSTableView) { activate(row: table.clickedRow) }

        func activate(row: Int, deleting: Bool = false) {
            guard let project = project(at: row) else { return }
            if deleting { parent.requestDelete(project) }
            else if project.isOpenableFromLibrary { parent.open(project) }
        }

        func menu(for row: Int) -> NSMenu? {
            guard let project = project(at: row) else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            let open = menu.addItem(withTitle: "Open", action: #selector(openItem), keyEquivalent: "")
            open.isEnabled = project.isOpenableFromLibrary
            open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            menu.addItem(.separator())
            let delete = menu.addItem(withTitle: "Delete", action: #selector(deleteItem), keyEquivalent: "")
            delete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            for item in [open, delete] {
                item.target = self
                item.representedObject = project.id
            }
            return menu
        }

        // Re-resolve by ID in case the library changed while the menu was open.
        private func row(for item: NSMenuItem) -> Int {
            guard let id = item.representedObject as? ProjectSummary.ID else { return -1 }
            return parent.projects.firstIndex { $0.id == id } ?? -1
        }

        @objc private func openItem(_ item: NSMenuItem) { activate(row: row(for: item)) }
        @objc private func deleteItem(_ item: NSMenuItem) { activate(row: row(for: item), deleting: true) }
    }
}

private final class LibraryTableView: NSTableView {
    private var actions: ProjectLibraryTable.Coordinator? { delegate as? ProjectLibraryTable.Coordinator }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        return actions?.menu(for: index)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = Int(event.keyCode)
        if modifiers.isEmpty && (key == kVK_Return || key == kVK_ANSI_KeypadEnter) {
            actions?.activate(row: selectedRow)
        } else if (modifiers.isEmpty || modifiers == .command) && (key == kVK_Delete || key == kVK_ForwardDelete) {
            actions?.activate(row: selectedRow, deleting: true)
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class LibraryCell: NSTableCellView {
    private let field: ProjectLibrarySortField
    private var text = ""
    private var availability: String?
    private var kind: EditorMediaKind?
    private static let icons = [EditorMediaKind.video, .screenshot].reduce(into: [EditorMediaKind: NSImage]()) { map, kind in
        let symbol = NSImage(systemSymbolName: kind.titleIconSystemName, accessibilityDescription: nil)
        if let image = symbol?.withSymbolConfiguration(.init(paletteColors: [NSColor(Theme.accent)])) {
            let size = NSSize(width: 16, height: min(18, 16 * image.size.height / image.size.width))
            map[kind] = NSImage(size: size, flipped: false) { rect in
                image.draw(in: rect)
                return true
            }
        }
    }

    init(field: ProjectLibrarySortField) {
        self.field = field
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier(field.rawValue)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ project: ProjectSummary) {
        let value: String
        switch field {
        case .title:
            value = project.title
            guard value != text || kind != project.mediaKind || availability != project.libraryAvailabilityLabel else { return }
            kind = project.mediaKind
            availability = project.libraryAvailabilityLabel
        case .source: value = projectSourceDisplayName(project)
        case .lastOpened: value = formattedProjectDate(project.lastOpenedAt)
        case .path: value = project.path
        }
        guard field == .title || value != text else { return }
        text = value
        let description = availability.map { text + ", " + $0 } ?? text
        setAccessibilityValue(description)
        toolTip = description
        needsDisplay = true
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if oldValue != backgroundStyle { needsDisplay = true } }
    }

    private static let titleFont = NSFont.systemFont(ofSize: 13)
    private static let statusFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let ellipsis = line("…", font: titleFont)

    private static func line(_ text: String, font: NSFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let selected = backgroundStyle == .emphasized
        let ink: NSColor = selected ? .alternateSelectedControlTextColor : (field == .path ? .secondaryLabelColor : .labelColor)
        var area = bounds
        if let kind, let icon = Self.icons[kind] {
            let image = selected ? icon.withSymbolConfiguration(.init(paletteColors: [ink])) ?? icon : icon
            let height = min(18, 16 * image.size.height / image.size.width)
            image.draw(in: NSRect(x: 0, y: (bounds.height - height) / 2, width: 16, height: height))
            area = area.divided(atDistance: 24, from: .minXEdge).remainder
        }
        context.saveGState()
        defer { context.restoreGState() }
        if isFlipped {
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.textMatrix = .identity
        let title = Self.line(text, font: Self.titleFont)
        let width = CTLineGetTypographicBounds(title, nil, nil, nil)
        if let availability {
            let status = Self.line(availability, font: Self.statusFont)
            let statusWidth = CTLineGetTypographicBounds(status, nil, nil, nil)
            area.size.width = max(0, min(ceil(width), area.width - ceil(statusWidth) - 8))
            (selected ? ink : NSColor.systemRed).setFill()
            context.textPosition = CGPoint(x: area.maxX + 8, y: floor(bounds.midY) - 4)
            CTLineDraw(status, context)
        }
        guard area.width > 0 else { return }
        ink.setFill()
        context.textPosition = CGPoint(x: area.minX, y: floor(bounds.midY) - 5)
        let line = width <= area.width ? title :
            CTLineCreateTruncatedLine(title, area.width, field == .path ? .middle : .end, Self.ellipsis)
        if let line { CTLineDraw(line, context) }
    }
}
