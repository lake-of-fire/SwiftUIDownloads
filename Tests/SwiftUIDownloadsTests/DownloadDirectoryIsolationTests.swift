import Foundation
import XCTest
@testable import SwiftUIDownloads

#if DEBUG
final class DownloadDirectoryIsolationTests: XCTestCase {
    private let runID = "13f732b9-8782-4a74-9c8a-10bd5ec59e01"
    private let arguments = ["Reader", "--ui-test-isolated-data-root"]
    private let appTemp = URL(fileURLWithPath: "/fixture/app-container/tmp", isDirectory: true)

    private func resolve(_ directory: DownloadDirectory,
                         runID: String? = nil) throws -> URL? {
        try directory.isolatedUITestDirectoryURL(
            arguments: arguments,
            environment: ["MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID ?? self.runID],
            temporaryDirectory: appTemp)
    }

    func testDictionaryDocumentsUseAppProcessRootAndPreserveSubdirectory() throws {
        let directory = DownloadDirectory.documents(
            parentDirectoryName: "manabi-dictionaries", subdirectoryName: "jmdict",
            groupIdentifier: "group.io.manabi.shared")
        XCTAssertEqual(try resolve(directory)?.path,
                       "/fixture/app-container/tmp/ManabiReaderUITests/\(runID)/app-group/manabi-dictionaries/jmdict")
    }

    func testAppSupportAndDefaultDocumentsKeepExistingDestinationLayout() throws {
        let support = DownloadDirectory.appSupport(
            parentDirectoryName: nil, groupIdentifier: "group.io.manabi.shared")
        let documents = DownloadDirectory.documents(
            parentDirectoryName: nil, subdirectoryName: "archive",
            groupIdentifier: "group.io.manabi.shared")
        let base = "/fixture/app-container/tmp/ManabiReaderUITests/\(runID)/app-group"
        XCTAssertEqual(try resolve(support)?.path, base)
        XCTAssertEqual(try resolve(documents)?.path, base + "/swiftui-downloads/archive")
    }

    func testFreshRunGetsSeparateRootWithoutCreatingDirectories() throws {
        let directory = DownloadDirectory.appSupport(
            parentDirectoryName: "fonts", groupIdentifier: "group.io.manabi.shared")
        let isolated = try XCTUnwrap(resolve(directory))
        let fresh = try XCTUnwrap(resolve(directory, runID: UUID().uuidString.lowercased()))
        XCTAssertNotEqual(isolated, fresh)
        XCTAssertFalse(FileManager.default.fileExists(atPath: isolated.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testExplicitIsolationWinsOverRunnerAndSignedHarnessOverrides() throws {
        let directory = DownloadDirectory.appSupport(
            parentDirectoryName: "fonts", groupIdentifier: "group.io.manabi.shared")
        let actual = try directory.isolatedUITestDirectoryURL(
            arguments: arguments,
            environment: ["MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID,
                          "MANABI_TEST_APP_GROUP_DIR": "/fixture/runner-container/tmp",
                          "JVIDS_MANABI_DATA_ROOT": "/fixture/stale-signed-run"],
            temporaryDirectory: appTemp)
        XCTAssertEqual(actual, try resolve(directory))
    }

    func testMalformedIsolatedIdentityCannotFallThroughToSharedStorage() {
        let directory = DownloadDirectory.documents(
            parentDirectoryName: nil, groupIdentifier: "group.io.manabi.shared")
        for value in [nil, "", runID.uppercased(), "../escape", "not-a-uuid"] {
            var environment = ["MANABI_TEST_APP_GROUP_DIR": "/fixture/shared"]
            environment["MANABI_UI_TEST_DATA_ROOT_RUN_ID"] = value
            XCTAssertThrowsError(try directory.isolatedUITestDirectoryURL(
                arguments: arguments, environment: environment,
                temporaryDirectory: appTemp)) { error in
                XCTAssertTrue(error is DownloadDirectory.IsolatedUITestDirectoryError)
            }
        }
    }

    func testOrdinaryLaunchAndNongroupDestinationsRemainUnchanged() throws {
        let groupDirectory = DownloadDirectory.appSupport(
            parentDirectoryName: nil, groupIdentifier: "group.io.manabi.shared")
        XCTAssertNil(try groupDirectory.isolatedUITestDirectoryURL(
            arguments: ["Reader"], environment: ["MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID],
            temporaryDirectory: appTemp))
        let personal = DownloadDirectory.documents(parentDirectoryName: nil, groupIdentifier: nil)
        XCTAssertNil(try resolve(personal))
    }

    func testPerPIDAppGroupScopingIsolatesWritableSubdirectoryAndPreservesBase() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("per-pid-app-group-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        // When MANABI_TEST_APP_GROUP_PER_PID is unset, preserve identical single-directory behavior.
        let single = try DownloadDirectoryURLCache.resolveTestAppGroupPath(
            rawPath: base.path,
            perPIDEnabled: false,
            pid: 4242
        )
        XCTAssertEqual(single, base.path)

        // When enabled, isolate writable storage under <base>/pid-<pid>.
        let perPID = try DownloadDirectoryURLCache.resolveTestAppGroupPath(
            rawPath: base.path,
            perPIDEnabled: true,
            pid: 4242
        )
        let resolvedBase = base.resolvingSymlinksInPath().standardizedFileURL
        XCTAssertEqual(perPID, resolvedBase.appendingPathComponent("pid-4242").path)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(perPID), isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)

        // Different PIDs get distinct subdirectories under the same base.
        let otherPID = try DownloadDirectoryURLCache.resolveTestAppGroupPath(
            rawPath: base.path,
            perPIDEnabled: true,
            pid: 4243
        )
        XCTAssertNotEqual(perPID, otherPID)
        XCTAssertEqual(otherPID, resolvedBase.appendingPathComponent("pid-4243").path)
    }

    func testPerPIDAppGroupScopingRejectsSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("per-pid-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let realTarget = root.appendingPathComponent("real-target", isDirectory: true)
        let baseDir = root.appendingPathComponent("base", isDirectory: true)
        let symlinkBase = root.appendingPathComponent("symlink-base", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkBase, withDestinationURL: realTarget)

        XCTAssertThrowsError(
            try DownloadDirectoryURLCache.resolveTestAppGroupPath(
                rawPath: symlinkBase.path,
                perPIDEnabled: true,
                pid: 9001
            )
        ) { error in
            guard case DownloadDirectoryURLCache.TestAppGroupResolutionError.symlinkNotAllowed = error else {
                XCTFail("Expected symlinkNotAllowed, got \(error)")
                return
            }
        }

        let symlinkPID = baseDir.appendingPathComponent("pid-9002", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkPID, withDestinationURL: realTarget)
        XCTAssertThrowsError(
            try DownloadDirectoryURLCache.resolveTestAppGroupPath(
                rawPath: baseDir.path,
                perPIDEnabled: true,
                pid: 9002
            )
        ) { error in
            guard case DownloadDirectoryURLCache.TestAppGroupResolutionError.symlinkNotAllowed = error else {
                XCTFail("Expected symlinkNotAllowed, got \(error)")
                return
            }
        }
    }
}
#endif
