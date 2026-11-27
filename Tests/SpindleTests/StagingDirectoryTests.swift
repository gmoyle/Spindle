import XCTest
@testable import Spindle

/// The Staging Folder setting: where discs are read and encoded before moving into place.
final class StagingDirectoryTests: XCTestCase {

    func testNoCustomFolderUsesDefault() {
        XCTAssertEqual(AppIdentity.stagingDirectory(custom: nil), AppIdentity.defaultStagingDirectory)
        XCTAssertEqual(AppIdentity.stagingDirectory(custom: ""), AppIdentity.defaultStagingDirectory)
        XCTAssertTrue(AppIdentity.defaultStagingDirectory.path.hasSuffix("Caches/Spindle/encoding"))
    }

    func testCustomFolderIsCreatedAndUsed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("spindle-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let custom = root.appendingPathComponent("Staging").path

        let result = AppIdentity.stagingDirectory(custom: custom)

        XCTAssertEqual(result.standardizedFileURL.path, URL(fileURLWithPath: custom).standardizedFileURL.path)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: custom, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testUnavailableFolderFallsBackToDefault() {
        // /Volumes is root-owned: a folder on a drive that isn't connected can't be made.
        let missing = "/Volumes/SpindleNoSuchDrive-\(UUID().uuidString)/Staging"
        XCTAssertEqual(AppIdentity.stagingDirectory(custom: missing), AppIdentity.defaultStagingDirectory)
    }

    func testSettingTrimsAndClearsEmptyValues() {
        let settings = SettingsManager.shared
        let saved = settings.stagingFolder
        defer { settings.stagingFolder = saved }

        settings.stagingFolder = "  "
        XCTAssertNil(settings.stagingFolder)
        settings.stagingFolder = "~/RipTemp"
        XCTAssertEqual(settings.stagingFolder, NSString(string: "~/RipTemp").expandingTildeInPath)
        settings.stagingFolder = nil
        XCTAssertNil(settings.stagingFolder)
    }
}
