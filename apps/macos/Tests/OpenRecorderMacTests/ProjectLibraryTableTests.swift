import Carbon
import SwiftUI
import XCTest
@testable import OpenRecorderMac

@MainActor
final class ProjectLibraryTableTests: XCTestCase {
    private func project(_ id: String, screenshot: Bool = false, missing: Bool = false) -> ProjectSummary {
        ProjectSummary(id: id, title: "Project \(id)", path: "/tmp/\(id).openrecorder",
                       recordingPath: screenshot ? nil : "/tmp/\(id).mp4",
                       screenshotPath: screenshot ? "/tmp/\(id).png" : nil, sourceName: "Source \(id)",
                       createdAt: "100", updatedAt: "100", lastOpenedAt: "100", missing: missing)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) throws -> T {
        return try XCTUnwrap(descendants(view).compactMap { $0 as? T }.first)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private func value(_ table: NSTableView, column: Int, row: Int) throws -> String {
        let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true))
        return try XCTUnwrap(cell.accessibilityValue() as? String)
    }

    func testCacheInvalidatesBothTabsOnSearchSortAndLibraryChanges() {
        let cache = ProjectLibraryQuery.Cache()
        var items = [project("B"), project("A"), project("C", screenshot: true)]
        var order = [ProjectLibraryComparator(field: .title)]
        func ids(_ tab: ProjectLibraryTab, searchText: String = "") -> [String] {
            cache.projects(from: items, tab: tab, searchText: searchText, sortOrder: order).map(\.id)
        }
        XCTAssertEqual(ids(.screenshots), ["C"])
        XCTAssertEqual(cache.recordingCount, 2)
        XCTAssertEqual(ids(.screenRecordings), ["A", "B"])
        XCTAssertEqual(ids(.screenshots, searchText: "not present"), [])
        XCTAssertEqual(ids(.screenRecordings, searchText: "not present"), [])
        XCTAssertEqual(ids(.screenRecordings), ["A", "B"])
        order[0].order = .reverse
        XCTAssertEqual(ids(.screenRecordings), ["B", "A"])
        items[1] = project("D", screenshot: true)
        XCTAssertEqual(ids(.screenshots), ["D", "C"])
        XCTAssertEqual(cache.recordingCount, 1)
        XCTAssertEqual(ids(.screenRecordings), ["B"])
        items.removeAll()
        XCTAssertTrue(ids(.screenshots).isEmpty)
        XCTAssertEqual(cache.recordingCount, 0)
    }

    func testEqualSizedTabsReplaceVisibleContentsAndClearSelection() async throws {
        let model = AppModel()
        model.projects = [project("movie"), project("image", screenshot: true, missing: true)]
        let view = ProjectsStudioView().environmentObject(model).frame(width: 1200, height: 800)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(CGSize(width: 1200, height: 800))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let table = try find(NSTableView.self, in: host)
        XCTAssertEqual(table.tableColumns.map(\.title), ["Project", "Source", "Last opened", "Project file"])
        XCTAssertEqual(try value(table, column: 0, row: 0), "Project movie")
        for index in [1, 0, 1, 0] {
            table.selectRowIndexes([0], byExtendingSelection: false)
            let tabs = try find(NSSegmentedControl.self, in: host)
            tabs.selectedSegment = index
            XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(try find(NSTableView.self, in: host) === table)
            XCTAssertEqual(table.numberOfRows, 1)
            XCTAssertEqual(table.selectedRow, -1)
            let id = index == 1 ? "image" : "movie"
            XCTAssertEqual(try value(table, column: 0, row: 0), index == 1 ? "Project image, Unavailable" : "Project movie")
            XCTAssertEqual(try value(table, column: 1, row: 0), "Source \(id)")
            XCTAssertEqual(try value(table, column: 2, row: 0), formattedProjectDate("100"))
            XCTAssertEqual(try value(table, column: 3, row: 0), "/tmp/\(id).openrecorder")
        }
    }

    func testSortSelectionOpenAndDeleteUseCurrentProjectIdentity() throws {
        var selection: String?
        var order = [ProjectLibraryComparator(field: .lastOpened, order: .reverse)]
        var opened: [String] = []
        var deletionRequests: [String] = []
        let available = project("A")
        let missing = project("B", missing: true)
        func library(_ rows: [ProjectSummary]) -> ProjectLibraryTable {
            ProjectLibraryTable(
                projects: rows, selection: Binding(get: { selection }, set: { selection = $0 }),
                sortOrder: Binding(get: { order }, set: { order = $0 }),
                open: { opened.append($0.id) }, requestDelete: { deletionRequests.append($0.id) }
            )
        }
        let host = NSHostingView(rootView: library([available, missing]))
        host.setFrameSize(CGSize(width: 920, height: 270))
        host.layoutSubtreeIfNeeded()
        let table = try find(NSTableView.self, in: host)
        let actions = try XCTUnwrap(table.delegate as? ProjectLibraryTable.Coordinator)
        table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(selection, available.id)
        let menu = try XCTUnwrap(actions.menu(for: 0))
        XCTAssertTrue(menu.items[0].isEnabled)
        XCTAssertFalse(try XCTUnwrap(actions.menu(for: 1)).items[0].isEnabled)
        XCTAssertNil(actions.menu(for: -1))
        table.sortDescriptors = [NSSortDescriptor(key: "title", ascending: false)]
        XCTAssertEqual(order, [ProjectLibraryComparator(field: .title, order: .reverse)])
        host.rootView = library([missing, available])
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(try value(table, column: 0, row: 0), "Project B, Unavailable")
        func press(_ key: Int, characters: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: UInt16(key)
            ))
            table.keyDown(with: event)
        }
        try press(kVK_Return, characters: "\r")
        table.selectRowIndexes([0], byExtendingSelection: false)
        try press(kVK_Return, characters: "\r")
        try press(kVK_Delete, characters: "\u{7f}")
        XCTAssertEqual(opened, [available.id])
        XCTAssertEqual(deletionRequests, [missing.id])
        menu.performActionForItem(at: 2)
        XCTAssertEqual(deletionRequests, [missing.id, available.id])
        host.rootView = library([missing])
        host.layoutSubtreeIfNeeded()
        menu.performActionForItem(at: 2)
        XCTAssertEqual(deletionRequests, [missing.id, available.id], "An old menu must not act on a different project")
    }

    /// Opt in with OPEN_RECORDER_BENCHMARK_LIBRARY=1. Run both directions
    /// through the segmented control, layout, row validation and offscreen draw.
    /// Report timings rather than making the suite depend on machine speed.
    func testLibraryTabSwitchPerformance() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPEN_RECORDER_BENCHMARK_LIBRARY"] == "1")
        let model = AppModel()
        model.projects = (0..<499).map { index in
            var item = project(String(index), screenshot: index >= 250)
            item.lastOpenedAt = String(1_767_225_600 + ((index * 149) % 499) * 3600)
            return item
        }
        let view = ProjectsStudioView().environmentObject(model).frame(width: 1200, height: 800)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(CGSize(width: 1200, height: 800))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        var layout = [[Double](), [Double]()]
        var rendered = layout
        for iteration in 0..<18 {
            let tabs = try find(NSSegmentedControl.self, in: host)
            let index = 1 - iteration % 2
            let start = ProcessInfo.processInfo.systemUptime
            tabs.selectedSegment = index
            XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
            host.layoutSubtreeIfNeeded()
            let table = try find(NSTableView.self, in: host)
            XCTAssertEqual(table.numberOfRows, 250 - index)
            let switched = ProcessInfo.processInfo.systemUptime
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let drawn = ProcessInfo.processInfo.systemUptime
            if iteration >= 4 {
                layout[index].append((switched - start) * 1000)
                rendered[index].append((drawn - start) * 1000)
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        for (index, tab) in ProjectLibraryTab.allCases.enumerated() {
            print("\(tab.title) median ms to layout \(layout[index].sorted()[3]), including full redraw \(rendered[index].sorted()[3])")
        }
    }
}
