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

    func testPruningOnlyRemovesExpiredRegularFilesWithGeneratedNames() {
        let cutoff = Date(timeIntervalSince1970: 1_750_000_000)
        let old = cutoff.addingTimeInterval(-1)
        let legacy = "clipfarm-2025-06-15-100640-1234.mp4"
        let current = "clipfarm-2025-06-15-100640-12340000000040008000000000000000.mp4"
        let cases: [(String, Bool, Date, Bool)] = [
            (legacy, true, old, true),
            (current, true, old, true),
            (current, true, cutoff, false),
            (current, false, old, false),
            ("clipfarm-edited.mp4", true, old, false),
            ("exports", false, old, false),
            ("project.txt", true, old, false)
        ]
        for (name, isRegularFile, modified, shouldPrune) in cases {
            XCTAssertEqual(ClipCoordinator.shouldPruneStagedFile(
                named: name, isRegularFile: isRegularFile, modified: modified, cutoff: cutoff
            ), shouldPrune, name)
        }
    }

    func testFolderCopyRetriesWhenDestinationIsAlreadyOccupied() throws {
        let folder = URL(fileURLWithPath: "/virtual-clips", isDirectory: true)
        var attempts: [String] = []
        let destination = try ClipCoordinator.copyToAvailableFilename("clip.mp4", in: folder) {
            attempts.append($0.lastPathComponent)
            if $0.lastPathComponent == "clip.mp4" { throw CocoaError(.fileWriteFileExists) }
        }

        XCTAssertEqual(attempts, ["clip.mp4", "clip-1.mp4"])
        XCTAssertEqual(destination.lastPathComponent, "clip-1.mp4")
    }
}
