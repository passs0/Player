import XCTest
@testable import PlayerCore

final class ContainerFormatTests: XCTestCase {
    func testParsesCommonContainers() {
        XCTAssertEqual(ContainerFormat(rawString: "matroska,webm"), .mkv)
        XCTAssertEqual(ContainerFormat(rawString: "mov,mp4,m4a,3gp,3g2,mj2"), .mov)
        XCTAssertEqual(ContainerFormat(rawString: "mp4"), .mp4)
        XCTAssertEqual(ContainerFormat(rawString: "hls,applehttp"), .hls)
        XCTAssertEqual(ContainerFormat(rawString: "flac"), .flac)
    }

    func testUnknownContainerPreservesRawString() {
        XCTAssertEqual(ContainerFormat(rawString: "custom_fmt"), .unknown("custom_fmt"))
    }
}
