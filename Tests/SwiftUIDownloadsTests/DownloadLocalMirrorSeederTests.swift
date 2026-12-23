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

    func testSHA256MirrorReportsOnlyTheVerifiedSourceAndNeverAnExistingDestination() throws {
        let root = try makeTempRoot()
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        for directory in [first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let filename = "dictionary.tar"
        let payload = Data("good".utf8)
        try Data("junk".utf8).write(to: first.appendingPathComponent(filename))
        try payload.write(to: second.appendingPathComponent(filename))
        var verified: [URL] = []
        func stage() throws -> URL {
            try XCTUnwrap(DownloadableLocalMirrorSeeder.stageVerifiedSHA256MirrorFile(
                filename: filename, expectedSHA256: sha256Hex(payload), destinationDirectory: destination,
                arguments: eligibleArguments, environment: eligibleEnvironment(), mirrorDirectories: [first, second],
                onVerifiedCopy: { verified.append($0) }
            ))
        }
        let installed = try stage()
        XCTAssertEqual(try Data(contentsOf: installed), payload)
        XCTAssertEqual(verified, [second.resolvingSymlinksInPath().appendingPathComponent(filename)])
        verified.removeAll()
        XCTAssertEqual(try stage(), installed)
        XCTAssertTrue(verified.isEmpty)
    }

    func testSeedIfEligibleWithVerifiedSourcesReturnsSecondDirectoryWhenFirstHasSameSizeCorruptFile() throws {
        let root = try makeTempRoot()
        let firstDir = root.appendingPathComponent("mirror-first", isDirectory: true)
        let secondDir = root.appendingPathComponent("mirror-second", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: firstDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)

        let filename = "jmdict-v15.realm"
        let validPayload = Data("VALID-JMDICT-PAYLOAD-BYTES-0001".utf8)
        let corruptSameSizePayload = Data("CORPT-JMDICT-PAYLOAD-BYTES-9999".utf8)
        XCTAssertEqual(validPayload.count, corruptSameSizePayload.count)

        let firstFile = firstDir.appendingPathComponent(filename)
        let secondFile = secondDir.appendingPathComponent(filename)
        try corruptSameSizePayload.write(to: firstFile)
        try validPayload.write(to: secondFile)

        let destinationFile = destDir.appendingPathComponent(filename)
        let downloadable = Downloadable(
            url: URL(string: "https://example.invalid/\(filename).xz")!,
            name: "Japanese-English Dictionary (JMDict)",
            localDestination: destinationFile,
            localDestinationChecksum: sha1Hex(validPayload)
        )

        let results = DownloadableLocalMirrorSeeder.seedIfEligibleWithVerifiedSources(
            downloadables: [downloadable],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [firstDir, secondDir]
        )
        let result = try XCTUnwrap(results[filename])
        let expectedCanonicalSecond = secondDir.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(filename, isDirectory: false)
        let canonicalFirst = firstDir.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(filename, isDirectory: false)

        XCTAssertEqual(result.outcome, .seeded)
        XCTAssertEqual(result.verifiedSourceURL, expectedCanonicalSecond)
        XCTAssertNotEqual(result.verifiedSourceURL, canonicalFirst)
        XCTAssertEqual(try Data(contentsOf: destinationFile), validPayload)

        // Repeat call on an already-installed destination must never report a host source.
        let repeatResults = DownloadableLocalMirrorSeeder.seedIfEligibleWithVerifiedSources(
            downloadables: [downloadable],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [firstDir, secondDir]
        )
        let repeatResult = try XCTUnwrap(repeatResults[filename])
        XCTAssertEqual(repeatResult.outcome, .alreadyInstalled)
        XCTAssertNil(repeatResult.verifiedSourceURL)
    }

    func testVerifiedWriteThroughCachesAtomicallyAndSeedsSubsequentLaunchWithoutNetwork() async throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let firstLaunchDestDir = root.appendingPathComponent("launch1-dest", isDirectory: true)
        let secondLaunchDestDir = root.appendingPathComponent("launch2-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: firstLaunchDestDir, withIntermediateDirectories: true)

        let payload = Data("verified-search-sqlite-payload-\(UUID().uuidString)".utf8)
        let expectedSHA1 = sha1Hex(payload)
        let firstDestFile = firstLaunchDestDir.appendingPathComponent("dictionaries-search-v17.sqlite")
        try payload.write(to: firstDestFile)

        let firstDownload = Downloadable(
            url: URL(string: "https://example.invalid/dictionaries-search-v17.sqlite.xz")!,
            name: "Dictionary Search Data",
            localDestination: firstDestFile,
            localDestinationChecksum: expectedSHA1
        )

        // Launch #1 write-through populates mirrorDir atomically.
        let firstCacheOutcome = DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
            for: firstDownload,
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectory: mirrorDir
        )
        XCTAssertEqual(firstCacheOutcome, .cached)
        let cachedMirrorFile = mirrorDir.appendingPathComponent("dictionaries-search-v17.sqlite")
        XCTAssertEqual(try Data(contentsOf: cachedMirrorFile), payload)
        let mirrorEntries = try FileManager.default.contentsOfDirectory(atPath: mirrorDir.path)
        XCTAssertEqual(mirrorEntries, ["dictionaries-search-v17.sqlite"])

        // Repeat write-through detects already verified mirror file without rewriting.
        let repeatCacheOutcome = DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
            for: firstDownload,
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectory: mirrorDir
        )
        XCTAssertEqual(repeatCacheOutcome, .alreadyCached)

        // Launch #2 into a brand-new isolated destination seeds locally and skips network transfer.
        let secondDestFile = secondLaunchDestDir.appendingPathComponent("dictionaries-search-v17.sqlite")
        let secondDownload = Downloadable(
            url: URL(string: "https://example.invalid/dictionaries-search-v17.sqlite.xz")!,
            name: "Dictionary Search Data",
            localDestination: secondDestFile,
            localDestinationChecksum: expectedSHA1
        )
        let seedOutcomes = DownloadableLocalMirrorSeeder.seedIfEligible(
            downloadables: [secondDownload],
            arguments: eligibleArguments,
            environment: eligibleEnvironment(),
            mirrorDirectories: [mirrorDir]
        )
        XCTAssertEqual(seedOutcomes["dictionaries-search-v17.sqlite"], .seeded)
        XCTAssertEqual(try Data(contentsOf: secondDestFile), payload)
        XCTAssertTrue(secondDownload.hasVerifiedLocalDestinationChecksumMarker())

        let controller = DownloadController(
            session: URLSession(configuration: .ephemeral),
            attemptExecutor: { _, _ in
                XCTFail("Network transfer should not run after write-through seeding")
                throw URLError(.notConnectedToInternet)
            }
        )
        await controller.ensureDownloaded(download: secondDownload)
        let finished = await MainActor.run { secondDownload.isFinishedProcessing && !secondDownload.isFailed }
        XCTAssertTrue(finished)
    }

    func testWriteThroughRejectsChecksumMismatchSymlinksUnpinnedAndIneligibleLaunches() throws {
        let root = try makeTempRoot()
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let payload = Data("verified-prefix-tries-payload".utf8)
        let validSHA1 = sha1Hex(payload)
        let filename = "lookup-prefix-tries-v15-v3.tar"

        // 1. Mismatched checksum source is rejected without mutating mirrorDir.
        let destFile = destDir.appendingPathComponent(filename)
        try Data("corrupted-bytes".utf8).write(to: destFile)
        let checksumPinnedDownload = Downloadable(
            url: URL(string: "https://example.invalid/\(filename).br")!,
            name: "Dictionary Prefix Tries",
            localDestination: destFile,
            localDestinationChecksum: validSHA1
        )
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectory: mirrorDir
            ),
            .rejected
        )
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: mirrorDir.path).isEmpty)

        // 2. Unpinned download (no checksum) is skipped.
        try payload.write(to: destFile)
        let unpinnedDownload = Downloadable(
            url: URL(string: "https://example.invalid/\(filename).br")!,
            name: "Unpinned Asset",
            localDestination: destFile,
            localDestinationChecksum: nil
        )
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: unpinnedDownload,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectory: mirrorDir
            ),
            .skippedNoExpectedChecksum
        )

        // 3. Ineligible launches (opt-out / screenshot / non-isolated) bypass write-through.
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments,
                environment: [
                    "MANABI_UI_TEST_DATA_ROOT_RUN_ID": runID,
                    DownloadableLocalMirrorSeeder.disableEnvironmentKey: "1",
                ],
                mirrorDirectory: mirrorDir
            ),
            .skippedIneligible
        )
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments + ["--screenshots"],
                environment: eligibleEnvironment(),
                mirrorDirectory: mirrorDir
            ),
            .skippedIneligible
        )

        // 4. Symlinked source file is rejected via O_NOFOLLOW.
        let outsideSource = outsideDir.appendingPathComponent("real-\(filename)")
        try payload.write(to: outsideSource)
        try FileManager.default.removeItem(at: destFile)
        try FileManager.default.createSymbolicLink(at: destFile, withDestinationURL: outsideSource)
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectory: mirrorDir
            ),
            .rejected
        )
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: mirrorDir.path).isEmpty)

        // Restore regular verified source file for destination-symlink checks.
        try FileManager.default.removeItem(at: destFile)
        try payload.write(to: destFile)

        // 5. Symlinked destination file in mirrorDir is rejected without touching target.
        let outsideVictim = outsideDir.appendingPathComponent("victim.txt")
        let victimSentinel = Data("do-not-overwrite".utf8)
        try victimSentinel.write(to: outsideVictim)
        let mirrorSymlink = mirrorDir.appendingPathComponent(filename)
        try FileManager.default.createSymbolicLink(at: mirrorSymlink, withDestinationURL: outsideVictim)
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectory: mirrorDir
            ),
            .rejected
        )
        XCTAssertEqual(try Data(contentsOf: outsideVictim), victimSentinel)

        // 6. Symlinked mirror directory is rejected.
        let symlinkMirrorDir = root.appendingPathComponent("symlink-mirror-write", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkMirrorDir, withDestinationURL: outsideDir)
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectory: symlinkMirrorDir
            ),
            .rejected
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideDir.appendingPathComponent(filename).path))

        // 7. Stale regular file in mirrorDir is atomically replaced with fresh verified bytes.
        try FileManager.default.removeItem(at: mirrorSymlink)
        try Data("stale-old-version".utf8).write(to: mirrorSymlink)
        XCTAssertEqual(
            DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                for: checksumPinnedDownload,
                arguments: eligibleArguments,
                environment: eligibleEnvironment(),
                mirrorDirectory: mirrorDir
            ),
            .cached
        )
        XCTAssertEqual(try Data(contentsOf: mirrorSymlink), payload)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mirrorDir.path), [filename])
    }
}
#endif
