#if DEBUG
import CryptoKit
import Foundation
import XCTest
@testable import SwiftUIDownloads

final class DownloadLocalMirrorSeederTests: XCTestCase {
    private let runID = "7d75c02a-5c11-4c2d-9f4e-98bb7fd10940"
    private let eligibleArguments = ["ManabiReader", "--ui-test-isolated-data-root"]

    private func eligibleEnvironment() -> [String: String] {
        ["MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID]
    }

    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-mirror-seeder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func sha1Hex(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testValidMirrorFileIsStagedVerifiedAndSkipsNetworkDownload() async throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)

        let payload = Data("verified-jmdict-payload-\(UUID().uuidString)".utf8)
        let expectedSHA1 = sha1Hex(payload)
        let mirrorFile = mirrorDir.appendingPathComponent("jmdict-v15.realm")
        try payload.write(to: mirrorFile)

        let destinationFile = destDir.appendingPathComponent("jmdict-v15.realm")
        let downloadable = Downloadable(
            url: URL(string: "https://example.invalid/jmdict-v15.realm.xz")!,
            name: "Japanese-English Dictionary (JMDict)",
            localDestination: destinationFile,
            localDestinationChecksum: expectedSHA1
        )

        let outcomes = DownloadableLocalMirrorSeeder.seedIfEligible(
            downloadables: [downloadable],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [mirrorDir]
        )
        XCTAssertEqual(outcomes["jmdict-v15.realm"], .seeded)
        XCTAssertEqual(try Data(contentsOf: destinationFile), payload)
        XCTAssertTrue(downloadable.hasVerifiedLocalDestinationChecksumMarker())
        XCTAssertNoThrow(try downloadable.ensureVerifiedLocalDestinationChecksum())

        // Verify DownloadController accepts the seeded file without performing any network transfer.
        let controller = DownloadController(
            session: URLSession(configuration: .ephemeral),
            attemptExecutor: { _, _ in
                XCTFail("Network transfer should not run for a verified seeded mirror file")
                throw URLError(.notConnectedToInternet)
            }
        )
        await controller.ensureDownloaded(download: downloadable)
        let finished = await MainActor.run { downloadable.isFinishedProcessing && !downloadable.isFailed }
        XCTAssertTrue(finished)
    }

    func testMismatchedChecksumIsRejectedCleanlyWithoutCorruptingDestination() throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)

        let stalePayload = Data("outdated-dictionary-bytes".utf8)
        try stalePayload.write(to: mirrorDir.appendingPathComponent("jmdict-v15.realm"))

        let destinationFile = destDir.appendingPathComponent("jmdict-v15.realm")
        let downloadable = Downloadable(
            url: URL(string: "https://example.invalid/jmdict-v15.realm.xz")!,
            name: "Japanese-English Dictionary (JMDict)",
            localDestination: destinationFile,
            localDestinationChecksum: sha1Hex(Data("expected-fresh-bytes".utf8))
        )

        let outcomes = DownloadableLocalMirrorSeeder.seedIfEligible(
            downloadables: [downloadable],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [mirrorDir]
        )
        XCTAssertEqual(outcomes["jmdict-v15.realm"], .rejectedMirror)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationFile.path))
        // No staging temp files left behind.
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: destDir.path)) ?? []
        XCTAssertTrue(leftover.isEmpty, "Unexpected leftover staging files: \(leftover)")
    }

    func testSymlinkCandidateAndSymlinkMirrorDirectoryAreRejected() throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let payload = Data("valid-bytes-behind-symlink".utf8)
        let expectedSHA1 = sha1Hex(payload)
        let outsideFile = outsideDir.appendingPathComponent("jmnedict-v15.realm")
        try payload.write(to: outsideFile)
        try FileManager.default.createSymbolicLink(
            at: mirrorDir.appendingPathComponent("jmnedict-v15.realm"),
            withDestinationURL: outsideFile
        )

        let destinationFile = destDir.appendingPathComponent("jmnedict-v15.realm")
        let downloadable = Downloadable(
            url: URL(string: "https://example.invalid/jmnedict-v15.realm.xz")!,
            name: "Japanese Names Dictionary (JMNEdict)",
            localDestination: destinationFile,
            localDestinationChecksum: expectedSHA1
        )

        let fileSymlinkOutcomes = DownloadableLocalMirrorSeeder.seedIfEligible(
            downloadables: [downloadable],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [mirrorDir]
        )
        XCTAssertEqual(fileSymlinkOutcomes["jmnedict-v15.realm"], .rejectedMirror)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationFile.path))

        // Symlinked mirror directory must also be rejected even if target contains a regular file.
        let symlinkMirrorDir = root.appendingPathComponent("symlink-mirror", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkMirrorDir, withDestinationURL: outsideDir)
        let dirSymlinkOutcomes = DownloadableLocalMirrorSeeder.seedIfEligible(
            downloadables: [downloadable],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [symlinkMirrorDir]
        )
        XCTAssertEqual(dirSymlinkOutcomes["jmnedict-v15.realm"], .rejectedMirror)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationFile.path))
    }

    func testOptOutAndScreenshotAndNonIsolatedLaunchesBypassSeeding() throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)

        let payload = Data("mirror-payload".utf8)
        let expectedSHA1 = sha1Hex(payload)
        try payload.write(to: mirrorDir.appendingPathComponent("jmdict-v15.realm"))

        let destinationFile = destDir.appendingPathComponent("jmdict-v15.realm")
        let downloadable = Downloadable(
            url: URL(string: "https://example.invalid/jmdict-v15.realm.xz")!,
            name: "Japanese-English Dictionary (JMDict)",
            localDestination: destinationFile,
            localDestinationChecksum: expectedSHA1
        )

        let ineligibleCases: [([String], [String: String])] = [
            // Explicit opt-out env
            (eligibleArguments, [
                "MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID,
                DownloadableLocalMirrorSeeder.disableEnvironmentKey: "1",
            ]),
            // Missing --ui-test-isolated-data-root
            (["ManabiReader"], eligibleEnvironment()),
            // Invalid run ID
            (eligibleArguments, ["MANABI_UI_TEST_DATA_ROOT_RUN_ID": "not-a-uuid"]),
            // Screenshot capture arg
            (eligibleArguments + ["--screenshots"], eligibleEnvironment()),
            // Screenshot dataset prep arg
            (eligibleArguments + ["--screenshots-prepare-dataset"], eligibleEnvironment()),
            // Screenshot capture env
            (eligibleArguments, [
                "MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID,
                "MANABI_SCREENSHOT_CAPTURE": "1",
            ]),
            // Screenshot run ID env
            (eligibleArguments, [
                "MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID,
                "MANABI_SCREENSHOT_RUN_ID": runID,
            ]),
        ]

        for (arguments, environment) in ineligibleCases {
            let outcomes = DownloadableLocalMirrorSeeder.seedIfEligible(
                downloadables: [downloadable],
                arguments: arguments,
                environment: environment,
                mirrorDirectories: [mirrorDir]
            )
            XCTAssertEqual(outcomes["jmdict-v15.realm"], .skippedIneligible)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destinationFile.path))
        }
    }

    func testSHA256MirrorStagingValidatesHashAndRejectsMismatchAndSymlink() throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        let destDir = root.appendingPathComponent("mecab-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let payload = Data("mecab-tar-archive-bytes".utf8)
        let validSHA256 = sha256Hex(payload)

        // Symlink must be rejected.
        let outsideFile = outsideDir.appendingPathComponent("ipadic-utf8-dartsclone.tar")
        try payload.write(to: outsideFile)
        let mirrorLink = mirrorDir.appendingPathComponent("ipadic-utf8-dartsclone.tar")
        try FileManager.default.createSymbolicLink(at: mirrorLink, withDestinationURL: outsideFile)
        XCTAssertNil(
            DownloadableLocalMirrorSeeder.stageVerifiedSHA256MirrorFile(
                filename: "ipadic-utf8-dartsclone.tar",
                expectedSHA256: validSHA256,
                destinationDirectory: destDir,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectories: [mirrorDir]
            )
        )

        // Replace with regular file: mismatch must be rejected.
        try FileManager.default.removeItem(at: mirrorLink)
        try payload.write(to: mirrorLink)
        XCTAssertNil(
            DownloadableLocalMirrorSeeder.stageVerifiedSHA256MirrorFile(
                filename: "ipadic-utf8-dartsclone.tar",
                expectedSHA256: String(repeating: "a", count: 64),
                destinationDirectory: destDir,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectories: [mirrorDir]
            )
        )

        // Matching SHA-256 succeeds and moves atomically into destination.
        let staged = DownloadableLocalMirrorSeeder.stageVerifiedSHA256MirrorFile(
            filename: "ipadic-utf8-dartsclone.tar",
            expectedSHA256: validSHA256,
            destinationDirectory: destDir,
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [mirrorDir]
        )
        let stagedURL = try XCTUnwrap(staged)
        XCTAssertEqual(try Data(contentsOf: stagedURL), payload)
    }
}
#endif
