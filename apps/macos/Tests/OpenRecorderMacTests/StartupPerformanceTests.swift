import SwiftUI
import XCTest
@testable import OpenRecorderMac

final class StartupPerformanceTests: XCTestCase {
    @MainActor
    func testLibraryTabWork() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPEN_RECORDER_BENCHMARK_LIBRARY"] == "1")
        for iso in [false, true] {
            let projects = (0..<250).map { index -> ProjectSummary in
                let seconds = 1_767_225_600 + ((index * 149) % 250) * 3600
                let date = Date(timeIntervalSince1970: Double(seconds))
                let stamp = iso ? date.ISO8601Format() : String(seconds)
                return ProjectSummary(id: String(index), title: "Project \(index)", path: "/tmp/\(index).openrecorder",
                                      recordingPath: "/tmp/\(index).mp4", sourceName: "Display",
                                      createdAt: stamp, updatedAt: stamp, lastOpenedAt: stamp, missing: false)
            }
            let model = AppModel()
            model.projects = projects
            let query = medianMilliseconds {
                let rows = ProjectLibraryQuery.projects(from: projects, tab: .screenRecordings, searchText: "", sortOrder: [])
                let labels = rows.prefix(15).map { formattedProjectDate($0.lastOpenedAt) }
                XCTAssertEqual(rows.count, 250)
                XCTAssertFalse(labels.contains("Unknown"))
            }
            let layout = medianMilliseconds {
                let view = ProjectsStudioView().environmentObject(model).frame(width: 1200, height: 800)
                let host = NSHostingView(rootView: view)
                host.setFrameSize(CGSize(width: 1200, height: 800))
                host.layoutSubtreeIfNeeded()
                XCTAssertFalse(host.subviews.isEmpty)
            }
            print("Library tab work, ISO dates \(iso), median ms query \(query), offscreen layout \(layout)")
        }
    }

    @MainActor
    private func medianMilliseconds(_ work: () -> Void) -> Double {
        work() // Warm the framework and font caches.
        let runs = (0..<7).map { _ in
            autoreleasepool {
                let start = ProcessInfo.processInfo.systemUptime
                work()
                return (ProcessInfo.processInfo.systemUptime - start) * 1000
            }
        }
        return runs.sorted()[3]
    }
}
