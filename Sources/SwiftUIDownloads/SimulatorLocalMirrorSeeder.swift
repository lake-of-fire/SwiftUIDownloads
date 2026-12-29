#if DEBUG
#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Fail-safe, checksum-verified local host mirror seeder for isolated UI-test
/// runs on iOS Simulator. Never compiled into Release builds, never active for
/// screenshot runs, and never weakens production checksum verification.
public enum DownloadableLocalMirrorSeeder {
    public static let disableEnvironmentKey = "MANABI_UI_TEST_DISABLE_LOCAL_DICTIONARY_MIRROR"

    public enum SeedOutcome: Equatable, Sendable {
        case seeded
        case alreadyInstalled
        case skippedIneligible
        case skippedNoExpectedChecksum
        case skippedMirrorUnavailable
        case rejectedMirror
    }

    public struct SeedResult: Equatable, Sendable {
        public let outcome: SeedOutcome
        public let verifiedSourceURL: URL?

        public init(outcome: SeedOutcome, verifiedSourceURL: URL? = nil) {
            self.outcome = outcome
            self.verifiedSourceURL = verifiedSourceURL
        }
    }

    public enum CacheOutcome: Equatable, Sendable {
        case cached
        case alreadyCached
        case skippedIneligible
        case skippedNoExpectedChecksum
        case skippedMirrorUnavailable
        case rejected
    }

    public static func isEligibleForLocalMirrorSeeding(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard arguments.contains("--ui-test-isolated-data-root") else { return false }
        guard let runID = environment["MANABI_UI_TEST_DATA_ROOT_RUN_ID"],
              let parsed = UUID(uuidString: runID),
              parsed.uuidString.lowercased() == runID else {
            return false
        }
        if arguments.contains("--screenshots")
            || arguments.contains("--screenshots-prepare-dataset") {
            return false
        }
        if let capture = environment["MANABI_SCREENSHOT_CAPTURE"], !capture.isEmpty {
            return false
        }
        if let screenshotRunID = environment["MANABI_SCREENSHOT_RUN_ID"], !screenshotRunID.isEmpty {
            return false
        }
        if environment[disableEnvironmentKey] == "1" {
            return false
        }
        return true
    }

    public static func defaultHostDictionaryMirrorDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        guard let hostHome = environment["SIMULATOR_HOST_HOME"],
              hostHome.hasPrefix("/") else {
            return []
        }
        let appSupport = URL(fileURLWithPath: hostHome, isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
        return [
            appSupport.appendingPathComponent("ManabiDictionaryTestMirrors", isDirectory: true),
        ]
    }

    public static func defaultHostMeCabMirrorDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        guard let hostHome = environment["SIMULATOR_HOST_HOME"],
              hostHome.hasPrefix("/") else {
            return []
        }
        let appSupport = URL(fileURLWithPath: hostHome, isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
        return [
            appSupport.appendingPathComponent("ManabiDictionaryTestMirrors", isDirectory: true),
            appSupport.appendingPathComponent("io.manabi.ManabiReader", isDirectory: true),
            appSupport.appendingPathComponent("ManabiMeCab", isDirectory: true),
        ]
    }

    /// Seeds checksum-pinned `Downloadable` assets from local host mirrors when
    /// running under an eligible isolated UI-test launch. Any missing mirror,
    /// symlink, or checksum mismatch silently falls back to normal network
    /// downloading without touching `localDestination`.
    @discardableResult
    public static func seedIfEligible(
        downloadables: [Downloadable],
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        mirrorDirectories: [URL]? = nil,
        fileManager: FileManager = .default
    ) -> [String: SeedOutcome] {
        seedIfEligibleWithVerifiedSources(
            downloadables: downloadables,
            arguments: arguments,
            environment: environment,
            mirrorDirectories: mirrorDirectories,
            fileManager: fileManager
        ).mapValues(\.outcome)
    }

    /// Seeds checksum-pinned `Downloadable` assets from local host mirrors when
    /// running under an eligible isolated UI-test launch, returning both each
    /// outcome and the actual canonical mirror source `URL` that passed
    /// checksum verification (only populated when `outcome == .seeded`).
    @discardableResult
    public static func seedIfEligibleWithVerifiedSources(
        downloadables: [Downloadable],
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        mirrorDirectories: [URL]? = nil,
        fileManager: FileManager = .default
    ) -> [String: SeedResult] {
        guard isEligibleForLocalMirrorSeeding(arguments: arguments, environment: environment) else {
            return Dictionary(
                downloadables.map {
                    ($0.localDestination.lastPathComponent, SeedResult(outcome: .skippedIneligible))
                },
                uniquingKeysWith: { _, latest in latest }
            )
        }
        let resolvedMirrorDirs = mirrorDirectories
            ?? defaultHostDictionaryMirrorDirectories(environment: environment)
        guard !resolvedMirrorDirs.isEmpty else {
            return Dictionary(
                downloadables.map {
                    ($0.localDestination.lastPathComponent, SeedResult(outcome: .skippedMirrorUnavailable))
                },
                uniquingKeysWith: { _, latest in latest }
            )
        }

        let lock = NSLock()
        var results: [String: SeedResult] = [:]
        results.reserveCapacity(downloadables.count)

        if downloadables.count > 1 && fileManager === FileManager.default {
            DispatchQueue.concurrentPerform(iterations: downloadables.count) { index in
                let download = downloadables[index]
                let result = seedSingleDownloadable(
                    download,
                    mirrorDirectories: resolvedMirrorDirs,
                    fileManager: FileManager()
                )
                lock.lock()
                results[download.localDestination.lastPathComponent] = result
                lock.unlock()
            }
        } else {
            for download in downloadables {
                results[download.localDestination.lastPathComponent] = seedSingleDownloadable(
                    download,
                    mirrorDirectories: resolvedMirrorDirs,
                    fileManager: fileManager
                )
            }
        }
        return results
    }

    /// Copies a regular non-symlink host mirror file into `destinationDirectory`,
    /// verifies its exact SHA-256 digest, and atomically moves it into place.
    /// Returns the destination file URL on success, or `nil` on any rejection
    /// or mismatch (leaving destination untouched).
    /// Reports the actual source only when a verified copy is installed.
    /// Revalidating an existing destination proves nothing about host files.
    @discardableResult
    public static func stageVerifiedSHA256MirrorFile(
        filename: String,
        expectedSHA256: String,
        destinationDirectory: URL,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        mirrorDirectories: [URL]? = nil,
        fileManager: FileManager = .default,
        onVerifiedCopy: (URL) -> Void = { _ in }
    ) -> URL? {
        guard isEligibleForLocalMirrorSeeding(arguments: arguments, environment: environment) else {
            return nil
        }
        let normalizedExpected = expectedSHA256.lowercased()
        guard normalizedExpected.utf8.count == 64 else { return nil }
        guard !filename.isEmpty, !filename.contains("/"), filename != ".", filename != ".." else {
            return nil
        }

        let resolvedMirrorDirs = mirrorDirectories
            ?? defaultHostMeCabMirrorDirectories(environment: environment)
        guard !resolvedMirrorDirs.isEmpty else { return nil }

        guard let safeDestinationDir = ensureNonSymlinkDirectory(
            destinationDirectory,
            fileManager: fileManager
        ) else {
            return nil
        }
        let destinationURL = safeDestinationDir.appendingPathComponent(filename, isDirectory: false)
        if let existingAttrs = try? fileManager.attributesOfItem(atPath: destinationURL.path) {
            if existingAttrs[.type] as? FileAttributeType == .typeRegular,
               let actual = try? sha256Checksum(for: destinationURL),
               actual.lowercased() == normalizedExpected {
                return destinationURL
            }
            return nil
        }

        for mirrorDir in resolvedMirrorDirs {
            guard let candidateURL = validatedRegularMirrorCandidate(
                filename: filename,
                in: mirrorDir,
                fileManager: fileManager
            ) else {
                continue
            }
            let stagedURL = safeDestinationDir.appendingPathComponent(
                ".\(filename).mirror-stage.\(UUID().uuidString)",
                isDirectory: false
            )
            defer {
                if fileManager.fileExists(atPath: stagedURL.path) {
                    try? fileManager.removeItem(at: stagedURL)
                }
            }
            do {
                try fileManager.copyItem(at: candidateURL, to: stagedURL)
                let actual = try sha256Checksum(for: stagedURL)
                guard actual.lowercased() == normalizedExpected else {
                    continue
                }
                guard (try? fileManager.attributesOfItem(atPath: destinationURL.path)) == nil else {
                    return nil
                }
                try fileManager.moveItem(at: stagedURL, to: destinationURL)
                onVerifiedCopy(candidateURL)
                return destinationURL
            } catch {
                continue
            }
        }
        return nil
    }

    /// Atomically writes a production-verified `Downloadable` artifact into the
    /// local host mirror directory when running under an eligible isolated
    /// UI-test launch. Never weakens checksum verification, refuses symlinks at
    /// both source and mirror endpoints via `O_NOFOLLOW`, and never mutates the
    /// mirror directory unless the staged copy passes exact checksum checks.
    @discardableResult
    public static func cacheVerifiedArtifactIfEligible(
        for download: Downloadable,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        mirrorDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> CacheOutcome {
        guard isEligibleForLocalMirrorSeeding(arguments: arguments, environment: environment) else {
            return .skippedIneligible
        }
        guard let expectedChecksum = download.localDestinationChecksum,
              !expectedChecksum.isEmpty else {
            return .skippedNoExpectedChecksum
        }
        let sourceURL = download.localDestination
        let filename = sourceURL.lastPathComponent
        guard !filename.isEmpty,
              !filename.contains("/"),
              filename != ".",
              filename != ".." else {
            return .rejected
        }
        guard let targetMirrorDir = mirrorDirectory
            ?? defaultHostDictionaryMirrorDirectories(environment: environment).first else {
            return .skippedMirrorUnavailable
        }
        guard let safeMirrorDir = ensureNonSymlinkDirectory(
            targetMirrorDir,
            fileManager: fileManager
        ) else {
            return .rejected
        }
        let mirrorFileURL = safeMirrorDir.appendingPathComponent(filename, isDirectory: false)
#if canImport(Darwin)
        var existingStat = stat()
        if lstat(mirrorFileURL.path, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                return .rejected
            }
            if existingStat.st_size > 0,
               (try? download.ensureVerifiedChecksum(of: mirrorFileURL)) != nil {
                return .alreadyCached
            }
        }

        let sourceFD = open(sourceURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard sourceFD >= 0 else {
            return .rejected
        }
        defer { close(sourceFD) }

        var sourceStat = stat()
        guard fstat(sourceFD, &sourceStat) == 0,
              (sourceStat.st_mode & S_IFMT) == S_IFREG,
              sourceStat.st_size > 0 else {
            return .rejected
        }

        let stagedURL = safeMirrorDir.appendingPathComponent(
            ".\(filename).mirror-write.\(UUID().uuidString)",
            isDirectory: false
        )
        let stagedFD = open(
            stagedURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o644
        )
        guard stagedFD >= 0 else {
            return .rejected
        }
        var stagedFDOpen = true
        defer {
            if stagedFDOpen {
                close(stagedFD)
            }
            if fileManager.fileExists(atPath: stagedURL.path) {
                try? fileManager.removeItem(at: stagedURL)
            }
        }

        guard fcopyfile(sourceFD, stagedFD, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            return .rejected
        }
        guard close(stagedFD) == 0 else {
            stagedFDOpen = false
            return .rejected
        }
        stagedFDOpen = false

        do {
            _ = try download.ensureVerifiedChecksum(of: stagedURL)
        } catch {
            return .rejected
        }

        var destBeforeRename = stat()
        if lstat(mirrorFileURL.path, &destBeforeRename) == 0,
           (destBeforeRename.st_mode & S_IFMT) != S_IFREG {
            return .rejected
        }
        guard rename(stagedURL.path, mirrorFileURL.path) == 0 else {
            return .rejected
        }
        return .cached
#else
        return .skippedMirrorUnavailable
#endif
    }

    private static func seedSingleDownloadable(
        _ download: Downloadable,
        mirrorDirectories: [URL],
        fileManager: FileManager
    ) -> SeedResult {
        guard let expectedChecksum = download.localDestinationChecksum,
              !expectedChecksum.isEmpty else {
            return SeedResult(outcome: .skippedNoExpectedChecksum)
        }
        let destinationURL = download.localDestination
        if (try? fileManager.attributesOfItem(atPath: destinationURL.path)) != nil {
            return SeedResult(outcome: .alreadyInstalled)
        }
        let filename = destinationURL.lastPathComponent
        var sawAnyCandidate = false
        var sawRejection = false

        guard let safeDestinationDir = ensureNonSymlinkDirectory(
            destinationURL.deletingLastPathComponent(),
            fileManager: fileManager
        ) else {
            return SeedResult(outcome: .rejectedMirror)
        }
        let safeDestinationURL = safeDestinationDir.appendingPathComponent(filename, isDirectory: false)

        for mirrorDir in mirrorDirectories {
            let rawCandidate = mirrorDir.appendingPathComponent(filename, isDirectory: false)
            if (try? fileManager.attributesOfItem(atPath: rawCandidate.path)) != nil {
                sawAnyCandidate = true
            }
            guard let candidateURL = validatedRegularMirrorCandidate(
                filename: filename,
                in: mirrorDir,
                fileManager: fileManager
            ) else {
                if sawAnyCandidate {
                    sawRejection = true
                }
                continue
            }
            let stagedURL = safeDestinationDir.appendingPathComponent(
                ".\(filename).mirror-stage.\(UUID().uuidString)",
                isDirectory: false
            )
            defer {
                if fileManager.fileExists(atPath: stagedURL.path) {
                    try? fileManager.removeItem(at: stagedURL)
                }
            }
            do {
                try fileManager.copyItem(at: candidateURL, to: stagedURL)
                let verifiedIdentity = try download.ensureVerifiedChecksum(of: stagedURL)
                guard (try? fileManager.attributesOfItem(atPath: safeDestinationURL.path)) == nil else {
                    return SeedResult(outcome: .alreadyInstalled)
                }
                try fileManager.moveItem(at: stagedURL, to: safeDestinationURL)
                try? download.recordVerifiedLocalDestinationChecksum(
                    identity: verifiedIdentity,
                    checkingCancellation: false
                )
                return SeedResult(outcome: .seeded, verifiedSourceURL: candidateURL)
            } catch {
                sawRejection = true
                continue
            }
        }

        return SeedResult(outcome: sawRejection ? .rejectedMirror : .skippedMirrorUnavailable)
    }

    private static func ensureNonSymlinkDirectory(
        _ directoryURL: URL,
        fileManager: FileManager
    ) -> URL? {
        let normalized = directoryURL.standardizedFileURL
        if let attrs = try? fileManager.attributesOfItem(atPath: normalized.path) {
            guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                return nil
            }
            return normalized.resolvingSymlinksInPath().standardizedFileURL
        }
        do {
            try fileManager.createDirectory(at: normalized, withIntermediateDirectories: true)
            let attrs = try fileManager.attributesOfItem(atPath: normalized.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                return nil
            }
            return normalized.resolvingSymlinksInPath().standardizedFileURL
        } catch {
            return nil
        }
    }

    private static func validatedRegularMirrorCandidate(
        filename: String,
        in mirrorDirectory: URL,
        fileManager: FileManager
    ) -> URL? {
        guard !filename.isEmpty,
              !filename.contains("/"),
              filename != ".",
              filename != ".." else {
            return nil
        }
        let normalizedMirrorDir = mirrorDirectory.standardizedFileURL
        guard let dirAttrs = try? fileManager.attributesOfItem(atPath: normalizedMirrorDir.path),
              dirAttrs[.type] as? FileAttributeType == .typeDirectory else {
            return nil
        }
        let resolvedMirrorDir = normalizedMirrorDir.resolvingSymlinksInPath().standardizedFileURL
        let candidateURL = resolvedMirrorDir.appendingPathComponent(filename, isDirectory: false)
        guard let candidateAttrs = try? fileManager.attributesOfItem(atPath: candidateURL.path),
              candidateAttrs[.type] as? FileAttributeType == .typeRegular,
              let fileSize = (candidateAttrs[.size] as? NSNumber)?.uint64Value,
              fileSize > 0 else {
            return nil
        }
        let resolvedCandidate = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        let expectedResolved = resolvedMirrorDir
            .appendingPathComponent(filename, isDirectory: false)
            .standardizedFileURL
        guard resolvedCandidate == expectedResolved else {
            return nil
        }
        return resolvedCandidate
    }
}

#if targetEnvironment(simulator)
public extension DownloadableLocalMirrorSeeder {
    /// Convenience entry point invoked on iOS Simulator startup for isolated UI
    /// tests. Always a no-op outside `DEBUG && targetEnvironment(simulator)` or
    /// when eligibility checks fail.
    @discardableResult
    static func seedSimulatorIsolatedDataRootIfEligible(
        downloadables: [Downloadable],
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: SeedOutcome] {
        seedIfEligible(
            downloadables: downloadables,
            arguments: arguments,
            environment: environment
        )
    }

    /// Convenience entry point invoked on iOS Simulator startup for isolated UI
    /// tests that also reports the actual canonical mirror source `URL` that
    /// passed checksum verification for each seeded asset.
    @discardableResult
    static func seedSimulatorIsolatedDataRootIfEligibleWithVerifiedSources(
        downloadables: [Downloadable],
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: SeedResult] {
        seedIfEligibleWithVerifiedSources(
            downloadables: downloadables,
            arguments: arguments,
            environment: environment
        )
    }
}
#endif
#endif
