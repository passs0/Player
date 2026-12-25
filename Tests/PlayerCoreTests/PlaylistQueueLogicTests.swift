import XCTest
@testable import PlayerCore

final class PlaylistQueueLogicTests: XCTestCase {
    func testNextAndPreviousIndexWithoutWrapAround() {
        XCTAssertEqual(PlaylistQueueLogic.nextIndex(currentIndex: 0, count: 3, wrapAround: false), 1)
        XCTAssertNil(PlaylistQueueLogic.nextIndex(currentIndex: 2, count: 3, wrapAround: false))
        XCTAssertNil(PlaylistQueueLogic.previousIndex(currentIndex: 0, count: 3, wrapAround: false))
        XCTAssertEqual(PlaylistQueueLogic.previousIndex(currentIndex: 2, count: 3, wrapAround: false), 1)
    }

    func testNextAndPreviousIndexWithWrapAround() {
        XCTAssertEqual(PlaylistQueueLogic.nextIndex(currentIndex: 2, count: 3, wrapAround: true), 0)
        XCTAssertEqual(PlaylistQueueLogic.previousIndex(currentIndex: 0, count: 3, wrapAround: true), 2)
        XCTAssertNil(PlaylistQueueLogic.nextIndex(currentIndex: nil, count: 3, wrapAround: true))
        XCTAssertNil(PlaylistQueueLogic.nextIndex(currentIndex: 0, count: 0, wrapAround: true))
    }

    func testValidatedABLoopRange() {
        XCTAssertNil(PlaylistQueueLogic.validatedABLoopRange(a: 10.0, b: 10.1))
        XCTAssertNil(PlaylistQueueLogic.validatedABLoopRange(a: -1.0, b: 5.0))
        let valid = PlaylistQueueLogic.validatedABLoopRange(a: 12.5, b: 30.0)
        XCTAssertEqual(valid?.start, 12.5)
        XCTAssertEqual(valid?.end, 30.0)

        let swapped = PlaylistQueueLogic.validatedABLoopRange(a: 25.0, b: 10.0)
        XCTAssertEqual(swapped?.start, 10.0)
        XCTAssertEqual(swapped?.end, 25.0)
    }

    func testFolderScanningFiltersAndSortsNaturally() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlayerQueueTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let filenames = ["ep10.mkv", "ep2.mkv", "ep1.mp4", "notes.txt", ".hidden.mp4", "cover.jpg"]
        for name in filenames {
            FileManager.default.createFile(atPath: tempDir.appendingPathComponent(name).path, contents: Data())
        }

        let found = PlaylistQueueLogic.mediaURLs(inFolder: tempDir).map(\.lastPathComponent)
        XCTAssertEqual(found, ["ep1.mp4", "ep2.mkv", "ep10.mkv"])
    }
}
