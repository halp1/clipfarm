import Foundation
import XCTest
@testable import ClipFarm

final class ClipDestinationTests: XCTestCase {
    func testSameSecondClipsWithSharedUUIDPrefixGetDistinctNames() throws {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let firstID = try XCTUnwrap(UUID(uuidString: "12340000-0000-4000-8000-000000000000"))
        let secondID = try XCTUnwrap(UUID(uuidString: "12340000-0000-4000-8000-000000000001"))
        XCTAssertNotEqual(ClipExporter.makeFilename(at: date, id: firstID),
                          ClipExporter.makeFilename(at: date, id: secondID))
    }
}
