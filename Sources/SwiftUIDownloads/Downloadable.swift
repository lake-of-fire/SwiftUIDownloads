import Foundation
import SwiftUI
import Combine
import BackgroundAssets
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif


public class Downloadable: ObservableObject, Identifiable, Hashable, @unchecked Sendable {
    public static var groupIdentifier: String? = nil
    public let objectWillChange = ObservableObjectPublisher()

    public let url: URL
    let mirrorURL: URL?
    public let name: String
    public let localDestination: URL
    let compressionFormat: DownloadCompressionFormat?
    let legacyBrotliURL: URL?
    var isCompressedDownload: Bool { compressionFormat != nil }
    /// If the file is compressed, this is the post-decompression checksum.
    public let localDestinationChecksum: String?
    /// Generated artifacts which belong to this download but are not the
    /// downloaded payload itself. Orphan cleanup preserves these directories

    /// and their descendants when they are contained by its cleanup root.
    public let preservedLocalArtifactDirectories: Set<URL>
    var isFromBackgroundAssetsDownloader: Bool? = nil
    public let metadataStore: any DownloadableMetadataStore
    private let downloadMetadataCache: DownloadMetadataCache
    private let shouldCheckForUpdatesLock = NSLock()
    private var _shouldCheckForUpdates: Bool
    @MainActor public var shouldCheckForUpdates: Bool {
        get { shouldCheckForUpdatesLock.withLock { _shouldCheckForUpdates } }
        set { shouldCheckForUpdatesLock.withLock { _shouldCheckForUpdates = newValue } }
    }
    public let updatesSilentlyWhenInstalled: Bool

    @MainActor
    @Published internal var downloadProgress: URLResourceDownloadTaskProgress = .uninitiated
    @MainActor
    @Published public var isFailed = false
    @MainActor
    @Published public var isActive = false
    @MainActor
    @Published public var isFinishedDownloading = false
    @MainActor
    @Published public var isFinishedProcessing = false
    @MainActor
    @Published public internal(set) var isUpdatingInstalledArtifact = false
    @MainActor
    @Published public var fileSize: UInt64? = nil

    // Helpers to make sure we don't double-import the same thing multiple times
    public var finishedDownloadingDuringCurrentLaunchAt: Date?
    public var finishedLoadingDuringCurrentLaunchAt: Date?

    private var cancellables = Set<AnyCancellable>()
    private let downloadObservationLock = NSLock()
    private var downloadObservationGeneration = UUID()

    // File URL standardization can consult the filesystem. A destination
    // appearing during delivery must never re-key an element already in a Set.
    public let id: DownloadOperationKey

    public var executionConfigurationSignature: DownloadExecutionConfigurationSignature {
        DownloadExecutionConfigurationSignature(
            mirrorURL: mirrorURL,
            localDestinationChecksum: localDestinationChecksum,
            preservedLocalArtifactDirectories: preservedLocalArtifactDirectories,
            metadataCacheNamespace: metadataStore.metadataCacheNamespace,
            kind: .download,
            decompressesBrotli: compressionFormat == .brotli,
            decompressesXZ: compressionFormat == .lzma,
            recoversLegacyBrotli: legacyBrotliURL != nil
        )
    }

    private var shouldLogReaderOptimizationDiagnostics: Bool {
        let loweredName = name.lowercased()
        let loweredFilename = localDestination.lastPathComponent.lowercased()
        let loweredPath = localDestination.path.lowercased()
        return loweredName.contains("dictionary_index")
            || loweredName.contains("dictionary index")
            || loweredFilename.contains("lookup-cache")
            || loweredPath.contains("lookup-cache")
    }

    private func logReaderOptimizationDiagnostic(
        _ stage: String,
        _ details: [String: String] = [:]
    ) {
        guard shouldLogReaderOptimizationDiagnostics else { return }
        var segments: [String] = [
            "stage=\(stage)",
            "downloadName=\(name)",
            "filename=\(localDestination.lastPathComponent)"
        ]
        for key in details.keys.sorted() {
            if let value = details[key] {
                segments.append("\(key)=\(value)")
            }
        }
        debugPrint(segments.joined(separator: " "))
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    @MainActor
    public var failureMessage: String? {
        if let importable = self as? ImportableDownloadable,
           let importError = importable.lastImportError {
            return importError.localizedDescription
        }
        switch downloadProgress {
        case .completed(_, _, let error):
            if let error = error {
                return errorDescription(from: error)
            }
        default: break
        }
        return nil
    }

    @MainActor
    public var fractionCompleted: Double {
        return downloadProgress.fractionCompleted
    }

    @MainActor
    public var lastDownloadedETag: String? {
        get { downloadMetadataCache.currentMetadata().lastDownloadedETag }
        set {
            downloadMetadataCache.setLastDownloadedETag(newValue)
        }
    }

    @MainActor
    public var lastCheckedETagAt: Date? {
        get { downloadMetadataCache.currentMetadata().lastCheckedETagAt }
        set {
            downloadMetadataCache.setLastCheckedETagAt(newValue)
        }
    }

    @MainActor
    public var lastDownloaded: Date? {
        get { downloadMetadataCache.currentMetadata().lastDownloadedAt }
        set {
            downloadMetadataCache.setLastDownloadedAt(newValue)
        }
    }

    @MainActor
    public var lastModifiedAt: Date? {
        get { downloadMetadataCache.currentMetadata().lastModifiedAt }
        set {
            downloadMetadataCache.setLastModifiedAt(newValue)
        }
    }

    public func waitForDownloadMetadata() async {
        await downloadMetadataCache.waitForInitialLoad()
    }

    public var cachedDownloadMetadata: DownloadMetadata {
        downloadMetadataCache.currentMetadata()
    }

    public func waitForDownloadMetadataPersistence() async throws {
        try await downloadMetadataCache.waitForPendingSaves()
    }

    /// The checksum, when provided, describes the expanded file before import.
    /// Installed bytes are revalidated if their file identity changes.
    public init(
        url: URL,
        mirrorURL: URL? = nil,
        name: String,
        localDestination: URL,
        localDestinationChecksum: String? = nil,
        preservedLocalArtifactDirectories: Set<URL> = [],
        isFromBackgroundAssetsDownloader: Bool? = nil,
        metadataStore: (any DownloadableMetadataStore)? = nil,
        shouldCheckForUpdates: Bool = true,
        updatesSilentlyWhenInstalled: Bool = false,
        transferPolicy: DownloadTransferPolicy = .inferFromSourceURL,
        recoverLegacyBrotli: Bool = false
    ) {
        self.url = url
        self.mirrorURL = mirrorURL
        self.name = name
        self.localDestination = localDestination
        self.id = DownloadOperationKey(sourceURL: url, destinationURL: localDestination)
        self.compressionFormat = transferPolicy == .inferFromSourceURL
            ? DownloadCompressionFormat(pathExtension: url.pathExtension) : nil
        // Only explicitly migrated, checksum-pinned XZ assets own a .br sibling.
        self.legacyBrotliURL = recoverLegacyBrotli && compressionFormat == .lzma
            && localDestinationChecksum?.isEmpty == false
            ? localDestination.appendingPathExtension("br") : nil
        self.localDestinationChecksum = localDestinationChecksum
        self.preservedLocalArtifactDirectories = Set(
            preservedLocalArtifactDirectories.map(\.standardizedFileURL)
        )
        self.isFromBackgroundAssetsDownloader = isFromBackgroundAssetsDownloader
        self._shouldCheckForUpdates = shouldCheckForUpdates
        self.updatesSilentlyWhenInstalled = updatesSilentlyWhenInstalled
        let resolvedMetadataStore = metadataStore ?? UserDefaultsDownloadableMetadataStore()
        self.metadataStore = resolvedMetadataStore
        self.downloadMetadataCache = DownloadMetadataCache.shared(
            store: resolvedMetadataStore,
            sourceURL: url,
            destinationURL: localDestination
        )
        let metadataObservationRelay = DownloadMetadataObservationRelay()
        metadataObservationRelay.owner = self
        self.downloadMetadataCache.startLoading(observationRelay: metadataObservationRelay)
    }

    public static func == (lhs: Downloadable, rhs: Downloadable) -> Bool {
        lhs.id == rhs.id
    }

    public var localDestinationFilename: String {
        return localDestination.lastPathComponent
    }

    public var compressedFileURL: URL {
        return localDestination.appendingPathExtension(compressionFormat?.pathExtension ?? "br")
    }

    var localArchive: URL? {
        guard isCompressedDownload else { return nil }
        if FileManager.default.fileExists(atPath: compressedFileURL.path) { return compressedFileURL }
        guard !FileManager.default.fileExists(atPath: localDestination.path) else { return nil }
        return cachedLegacyBrotliURL
    }

    var cachedLegacyBrotliURL: URL? {
        guard let legacyBrotliURL,
              let values = try? legacyBrotliURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
        return legacyBrotliURL
    }

    public var checksumVerificationMarkerURL: URL {
        return localDestination.appendingPathExtension("sha1verified.json")
    }

    public var stringContent: String? {
        return try? String(contentsOf: localDestination)
    }

    public func hasVerifiedLocalDestinationChecksumMarker() -> Bool {
        guard let expectedChecksum = localDestinationChecksum?.lowercased() else {
            return FileManager.default.fileExists(atPath: localDestination.path)
        }
        guard let fileAttributes = try? FileManager.default.attributesOfItem(atPath: localDestination.path) else {
            return false
        }
        guard let identity = checksumVerificationFileIdentity(from: fileAttributes) else {
            return false
        }
        guard let verification = try? loadChecksumVerificationMarker() else { return false }
        return verification.expectedChecksum == expectedChecksum
            && checksumVerificationMarker(verification, matches: identity)
    }

    public func hasReadableLocalDestination() -> Bool {
        guard let fileAttributes = try? FileManager.default.attributesOfItem(atPath: localDestination.path) else {
            return false
        }
        let fileSize = (fileAttributes[.size] as? NSNumber)?.uint64Value ?? 0
        return fileSize > 0
    }

    public func isReadyForImmediateLocalRead() -> Bool {
        if localDestinationChecksum == nil {
            return validInstalledArtifactReceipt() != nil
        }
        return hasVerifiedLocalDestinationChecksumMarker()
    }

    func hasAdmissibleInstalledArtifact() -> Bool {
        if localDestinationChecksum != nil {
            return hasVerifiedLocalDestinationChecksumMarker()
        }
        return validInstalledArtifactReceipt() != nil
    }

    func hasProcessableLocalArtifact() -> Bool {
        let localDestinationExists = FileManager.default.fileExists(atPath: localDestination.path)
        let compressedArtifactExists = localArchive != nil
        if localDestinationChecksum != nil {
            return localDestinationExists || compressedArtifactExists
        }
        switch installedArtifactReceiptValidationState() {
        case .matched:
            return localDestinationExists || compressedArtifactExists
        case .transientError:
            return false
        case .missing, .mismatched:
            return compressedArtifactExists
        }
    }

    func validInstalledArtifactReceipt() -> InstalledArtifactReceipt? {
        if case .matched(let validatedReceipt) = installedArtifactReceiptValidationState() {
            return validatedReceipt
        }
        return nil
    }

    func hasTransientlyUnreadableInstalledArtifactReceipt() -> Bool {
        if case .transientError = installedArtifactReceiptValidationState() {
            return true
        }
        return false
    }

    func installedArtifactReceiptValidationState() -> InstalledArtifactReceiptValidationResult {
        let receipt: InstalledArtifactReceipt
        do {
            guard let storedReceipt = try metadataStore.installedArtifactReceipt(
                sourceURL: url,
                destinationURL: localDestination
            ) else {
                return .missing
            }
            receipt = storedReceipt
        } catch is DecodingError {
            try? removeInstalledArtifactReceipt()
            return .mismatched
        } catch {
            return isMissingFileError(error) ? .missing : .transientError(error)
        }

        switch validateInstalledArtifact(receipt) {
        case .missing:
            return .missing
        case .matched(let validatedReceipt):
            if validatedReceipt != receipt {
                try? metadataStore.saveInstalledArtifactReceipt(
                    validatedReceipt,
                    sourceURL: url,
                    destinationURL: localDestination
                )
            }
            return .matched(validatedReceipt)
        case .mismatched:
            if !Task.isCancelled {
                try? removeInstalledArtifactReceipt()
            }
            return .mismatched
        case .transientError(let error):
            // Preserve the durable receipt when the file is temporarily unreadable
            // (e.g. iOS Data Protection while locked or task cancellation).
            return .transientError(error)
        }
    }

    func validateInstalledArtifact(
        _ receipt: InstalledArtifactReceipt
    ) -> InstalledArtifactReceiptValidationResult {
        let standardizedSourceURL = standardizedArtifactSourceURL(url)
        let standardizedDestinationURL = localDestination.standardizedFileURL
        guard receipt.schemaVersion == InstalledArtifactReceipt.currentSchemaVersion,
              receipt.requestedSourceURL == standardizedSourceURL,
              receipt.destinationURL == standardizedDestinationURL else {
            return .mismatched
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(
                atPath: localDestination.path
            )
        } catch {
            return isMissingFileError(error) ? .mismatched : .transientError(error)
        }
        guard let initialIdentity = checksumVerificationFileIdentity(from: attributes),
              installedArtifactReceipt(
                receipt,
                matches: initialIdentity,
                allowingFileSystemNumberDrift: true
              ) else {
            return .mismatched
        }
        let digest: String
        do {
            digest = try sha256Checksum(for: localDestination)
        } catch let error as CancellationError {
            return .transientError(error)
        } catch {
            return isMissingFileError(error) ? .mismatched : .transientError(error)
        }
        guard digest == receipt.sha256Digest else {
            return .mismatched
        }
        let currentAttributes: [FileAttributeKey: Any]
        do {
            currentAttributes = try FileManager.default.attributesOfItem(
                atPath: localDestination.path
            )
        } catch {
            return isMissingFileError(error) ? .mismatched : .transientError(error)
        }
        guard checksumVerificationFileIdentity(from: currentAttributes) == initialIdentity else {
            return .mismatched
        }
        if receipt.fileSystemNumber != initialIdentity.fileSystemNumber {
            let refreshed = InstalledArtifactReceipt(
                schemaVersion: receipt.schemaVersion,
                requestedSourceURL: receipt.requestedSourceURL,
                finalResponseURL: receipt.finalResponseURL,
                destinationURL: receipt.destinationURL,
                sha256Digest: receipt.sha256Digest,
                byteCount: initialIdentity.fileSize,
                modificationTimeIntervalSince1970: initialIdentity.modificationTimeIntervalSince1970,
                fileSystemNumber: initialIdentity.fileSystemNumber,
                fileSystemFileNumber: initialIdentity.fileSystemFileNumber
            )
            return .matched(refreshed)
        }
        return .matched(receipt)
    }

    func installedArtifactMatches(_ receipt: InstalledArtifactReceipt) -> Bool {
        if case .matched = validateInstalledArtifact(receipt) {
            return true
        }
        return false
    }

    func storedReceiptMatchingMetadataIdentity(
        _ identity: ChecksumVerificationFileIdentity
    ) -> InstalledArtifactReceipt? {
        guard let receipt = try? metadataStore.installedArtifactReceipt(
            sourceURL: url,
            destinationURL: localDestination
        ) else {
            return nil
        }
        let standardizedSourceURL = standardizedArtifactSourceURL(url)
        let standardizedDestinationURL = localDestination.standardizedFileURL
        guard receipt.schemaVersion == InstalledArtifactReceipt.currentSchemaVersion,
              receipt.requestedSourceURL == standardizedSourceURL,
              receipt.destinationURL == standardizedDestinationURL,
              installedArtifactReceipt(receipt, matches: identity) else {
            return nil
        }
        return receipt
    }

    func makeInstalledArtifactReceipt(
        finalResponseURL: URL?
    ) throws -> InstalledArtifactReceipt {
        let attributes = try localFileAttributes(at: localDestination)
        guard let identity = checksumVerificationFileIdentity(from: attributes) else {
            throw DownloadableChecksumVerificationError.emptyFile(localDestination)
        }
        let digest = try inspectLocalFile(at: localDestination) {
            try sha256Checksum(for: localDestination)
        }
        try requireFileIdentity(identity, at: localDestination)
        return InstalledArtifactReceipt(
            requestedSourceURL: standardizedArtifactSourceURL(url),
            finalResponseURL: finalResponseURL.map { $0.isFileURL ? $0.standardizedFileURL : $0 },
            destinationURL: localDestination.standardizedFileURL,
            sha256Digest: digest,
            byteCount: identity.fileSize,
            modificationTimeIntervalSince1970: identity.modificationTimeIntervalSince1970,
            fileSystemNumber: identity.fileSystemNumber,
            fileSystemFileNumber: identity.fileSystemFileNumber
        )
    }

    func persistInstalledArtifactReceipt(
        _ receipt: InstalledArtifactReceipt
    ) throws {
        do {
            try metadataStore.saveInstalledArtifactReceipt(
                receipt,
                sourceURL: url,
                destinationURL: localDestination
            )
            guard try metadataStore.installedArtifactReceipt(
                sourceURL: url,
                destinationURL: localDestination
            ) == receipt else {
                throw InstalledArtifactReceiptPersistenceVerificationError(
                    destination: localDestination
                )
            }
        } catch {
            throw DownloadMetadataPersistenceError(error)
        }
        let attributes = try localFileAttributes(at: localDestination)
        guard let identity = checksumVerificationFileIdentity(from: attributes),
              installedArtifactReceipt(receipt, matches: identity) else {
            try? removeInstalledArtifactReceipt()
            throw DownloadableChecksumVerificationError
                .fileChangedDuringVerification(localDestination)
        }
    }

    func removeInstalledArtifactReceipt() throws {
        try metadataStore.removeInstalledArtifactReceipt(
            sourceURL: url,
            destinationURL: localDestination
        )
    }

    /// Force a full hash even when a matching verification marker exists.
    public func ensureVerifiedLocalDestinationChecksum(forceRecheck: Bool = false) throws {
        guard let expectedChecksum = localDestinationChecksum?.lowercased() else { return }
        let startedAt = Date()
        let fileAttributes = try localFileAttributes(at: localDestination)
        guard let initialIdentity = checksumVerificationFileIdentity(from: fileAttributes) else {
            throw DownloadableChecksumVerificationError.emptyFile(
                localDestination
            )
        }

        let loadedMarker: ChecksumVerificationMarker?
        do {
            loadedMarker = try loadChecksumVerificationMarker()
        } catch is DecodingError {
            try? FileManager.default.removeItemIfPresent(
                at: checksumVerificationMarkerURL
            )
            loadedMarker = nil
        } catch {
            if isMissingFileError(error) {
                loadedMarker = nil
            } else {
                throw DownloadLocalFileInspectionError(
                    url: checksumVerificationMarkerURL,
                    underlyingError: error
                )
            }
        }

        if !forceRecheck, let verification = loadedMarker,
           verification.expectedChecksum == expectedChecksum,
           checksumVerificationMarker(verification, matches: initialIdentity) {
            logReaderOptimizationDiagnostic(
                "download.checksum.markerHit",
                [
                    "elapsed": String(format: "%.3fs", Date().timeIntervalSince(startedAt)),
                    "fileSize": String(initialIdentity.fileSize)
                ]
            )
            return
        }

        logReaderOptimizationDiagnostic(
            "download.checksum.markerMiss",
            [
                "expectedChecksumPrefix": String(expectedChecksum.prefix(8)),
                "fileSize": String(initialIdentity.fileSize),
                "markerExists": String(FileManager.default.fileExists(atPath: checksumVerificationMarkerURL.path))
            ]
        )
        do {
            try verifyChecksum(
                of: localDestination,
                expectedChecksum: expectedChecksum
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let checksumError as DownloadableChecksumVerificationError {
            try? FileManager.default.removeItem(
                at: checksumVerificationMarkerURL
            )
            throw checksumError
        } catch {
            if !isMissingFileError(error) {
                throw DownloadLocalFileInspectionError(
                    url: localDestination,
                    underlyingError: error
                )
            }
            try? FileManager.default.removeItem(
                at: checksumVerificationMarkerURL
            )
            throw error
        }
        let verifiedAttributes = try localFileAttributes(at: localDestination)
        guard checksumVerificationFileIdentity(from: verifiedAttributes)
                == initialIdentity else {
            try? FileManager.default.removeItem(at: checksumVerificationMarkerURL)
            throw DownloadableChecksumVerificationError
                .fileChangedDuringVerification(localDestination)
        }
        try recordVerifiedLocalDestinationChecksum(
            expectedChecksum: expectedChecksum,
            identity: initialIdentity
        )
    }

    func ensureVerifiedChecksum(
        of candidateURL: URL
    ) throws -> ChecksumVerificationFileIdentity {
        let initialAttributes = try localFileAttributes(at: candidateURL)
        guard let initialIdentity = checksumVerificationFileIdentity(
            from: initialAttributes
        ) else {
            throw DownloadableChecksumVerificationError.emptyFile(candidateURL)
        }
        if let expectedChecksum = localDestinationChecksum?.lowercased() {
            try verifyChecksum(
                of: candidateURL,
                expectedChecksum: expectedChecksum
            )
        }
        try requireFileIdentity(
            initialIdentity,
            at: candidateURL
        )
        return initialIdentity
    }

    // The receipt was verified when local processing finished. Recheck its
    // physical file before committing work that suspended since then.
    func requireInstalledIdentity(_ receipt: InstalledArtifactReceipt) throws {
        let identity = ChecksumVerificationFileIdentity(
            fileSize: receipt.byteCount,
            modificationTimeIntervalSince1970: receipt.modificationTimeIntervalSince1970,
            fileSystemNumber: receipt.fileSystemNumber,
            fileSystemFileNumber: receipt.fileSystemFileNumber)
        guard receipt.requestedSourceURL == standardizedArtifactSourceURL(url),
              receipt.destinationURL == localDestination.standardizedFileURL else {
            throw DownloadFinalCompletionSourceChanged(url: localDestination)
        }
        do {
            try requireFileIdentity(identity, at: receipt.destinationURL)
        } catch let inspectionError as DownloadLocalFileInspectionError {
            throw inspectionError
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DownloadFinalCompletionSourceChanged(url: receipt.destinationURL)
        }
    }

    func requireFileIdentity(
        _ expectedIdentity: ChecksumVerificationFileIdentity,
        at fileURL: URL
    ) throws {
        let currentAttributes: [FileAttributeKey: Any]
        do {
            currentAttributes = try localFileAttributes(at: fileURL)
        } catch let error as DownloadLocalFileInspectionError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DownloadableChecksumVerificationError
                .fileChangedDuringVerification(fileURL)
        }
        guard checksumVerificationFileIdentity(from: currentAttributes)
                == expectedIdentity else {
            throw DownloadableChecksumVerificationError
                .fileChangedDuringVerification(fileURL)
        }
    }

    func recordVerifiedLocalDestinationChecksum(
        identity: ChecksumVerificationFileIdentity,
        checkingCancellation: Bool = true
    ) throws {
        try requireFileIdentity(identity, at: localDestination)
        guard let expectedChecksum = localDestinationChecksum?.lowercased() else {
            return
        }
        try recordVerifiedLocalDestinationChecksum(
            expectedChecksum: expectedChecksum,
            identity: identity,
            checkingCancellation: checkingCancellation
        )
    }

    func recordVerifiedLocalDestinationChecksum(
        checkingCancellation: Bool = true
    ) throws {
        guard let expectedChecksum = localDestinationChecksum?.lowercased() else {
            return
        }
        try recordVerifiedLocalDestinationChecksum(
            expectedChecksum: expectedChecksum,
            checkingCancellation: checkingCancellation
        )
    }

    private func verifyChecksum(
        of fileURL: URL,
        expectedChecksum: String
    ) throws {
        let fileAttributes = try FileManager.default.attributesOfItem(
            atPath: fileURL.path
        )
        let fileSize = (fileAttributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else {
            throw DownloadableChecksumVerificationError.emptyFile(fileURL)
        }
        let hashStartedAt = Date()
        let actualChecksum = try sha1Checksum(for: fileURL)
        logReaderOptimizationDiagnostic(
            "download.checksum.sha1Complete",
            [
                "elapsed": String(format: "%.3fs", Date().timeIntervalSince(hashStartedAt)),
                "matched": String(actualChecksum == expectedChecksum)
            ]
        )
        guard actualChecksum == expectedChecksum else {
            throw DownloadableChecksumVerificationError.mismatch(
                expected: expectedChecksum,
                actual: actualChecksum
            )
        }
    }

    private func recordVerifiedLocalDestinationChecksum(
        expectedChecksum: String,
        checkingCancellation: Bool = true
    ) throws {
        let fileAttributes = try localFileAttributes(at: localDestination)
        guard let identity = checksumVerificationFileIdentity(from: fileAttributes) else {
            throw DownloadableChecksumVerificationError.emptyFile(
                localDestination
            )
        }
        try recordVerifiedLocalDestinationChecksum(
            expectedChecksum: expectedChecksum,
            identity: identity,
            checkingCancellation: checkingCancellation
        )
    }

    private func recordVerifiedLocalDestinationChecksum(
        expectedChecksum: String,
        identity: ChecksumVerificationFileIdentity,
        checkingCancellation: Bool = true
    ) throws {
        let startedAt = Date()
        let marker = ChecksumVerificationMarker(
            schemaVersion: checksumVerificationMarkerSchemaVersion,
            expectedChecksum: expectedChecksum,
            fileSize: identity.fileSize,
            modificationTimeIntervalSince1970: identity.modificationTimeIntervalSince1970,
            fileSystemNumber: identity.fileSystemNumber,
            fileSystemFileNumber: identity.fileSystemFileNumber
        )
        if checkingCancellation {
            try Task.checkCancellation()
        }
        let data = try JSONEncoder().encode(marker)
        try inspectLocalFile(
            at: checksumVerificationMarkerURL,
            preservingMissingFileError: false
        ) {
            try data.write(to: checksumVerificationMarkerURL, options: .atomic)
        }
        do {
            try requireFileIdentity(identity, at: localDestination)
        } catch let error as DownloadableChecksumVerificationError {
            try? FileManager.default.removeItem(at: checksumVerificationMarkerURL)
            throw error
        }
        logReaderOptimizationDiagnostic(
            "download.checksum.markerWrite",
            [
                "elapsed": String(format: "%.3fs", Date().timeIntervalSince(startedAt)),
                "markerFilename": checksumVerificationMarkerURL.lastPathComponent
            ]
        )
    }

    private func loadChecksumVerificationMarker() throws -> ChecksumVerificationMarker? {
        guard FileManager.default.fileExists(atPath: checksumVerificationMarkerURL.path) else { return nil }
        let data = try Data(contentsOf: checksumVerificationMarkerURL)
        return try JSONDecoder().decode(ChecksumVerificationMarker.self, from: data)
    }

    @MainActor
    public var humanizedFileSize: String? {
        guard let fileSize else { return nil }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = Double(fileSize), unitIndex = 0
        while size > 1024 && unitIndex < units.count - 1 { size /= 1024; unitIndex += 1 }
        return unitIndex < 2 ? String(format: "%.0f \(units[unitIndex])", size) : String(format: "%.1f \(units[unitIndex])", size)
    }

    /// Returns whether it became downloaded.
    @MainActor
    public func awaitCompletionOrFailure() async throws -> Bool {
        guard !(isFinishedProcessing || isFailed) else {
            return isFinishedProcessing && !isFailed
        }

        while true {
            try Task.checkCancellation()
            if isFailed {
                return false
            }
            if isFinishedProcessing {
                return true
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @DownloadActor
    public func existsLocally() async -> Bool {
        FileManager.default.fileExists(atPath: localDestination.path)
            || localArchive != nil
    }

    /// Validates an installed artifact away from the main actor. Callers that
    /// need to open a catalog download immediately must use this instead of
    /// treating path presence as proof that the bytes belong to the download.
    @DownloadActor
    public func hasVerifiedInstalledArtifact() -> Bool {
        isReadyForImmediateLocalRead()
    }

    @DownloadActor
    public func fetchRemoteFileSize() async throws {
        try await fetchRemoteFileSize(session: .shared)
    }

    @DownloadActor
    func fetchRemoteFileSize(session: URLSession) async throws {
        guard await !existsLocally() else { return }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 6
        )
        request.httpMethod = "HEAD"
        let response = try await session.data(for: request).1
        if let admissionError = downloadResponseAdmissionError(
            response: response,
            requestedURL: url
        ) {
            throw admissionError
        }
        guard !Task.isCancelled else { return }
        guard await !existsLocally() else { return }
        let expectedContentLength = response.expectedContentLength
        await MainActor.run {
            guard !self.isActive && !self.isFinishedProcessing else { return }
            self.fileSize = expectedContentLength >= 0
                ? UInt64(expectedContentLength)
                : nil
        }
    }

    @DownloadActor
    func download(
        session: URLSession,
        destination: URL,
        isSilentUpdate: Bool = false
    ) async -> URLResourceDownloadTask {
        let observationGeneration = beginDownloadObservation()
        let task = URLResourceDownloadTask(
            session: session,
            url: url,
            destination: destination,
            operationKey: id
        )

        task.publisher.receive(on: DispatchQueue.main).sink(
            receiveCompletion: { _ in
                // DownloadController owns the attempt generation and publishes
                // terminal UI state only after its subscribe-before-resume
                // waiter has observed the unique terminal result. Publishing
                // here would let an obsolete delegate callback overwrite a
                // newer attempt or deletion.
            },
            receiveValue: { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.downloadObservationIsCurrent(
                            observationGeneration
                          ) else { return }
                    // Transfer completion identifies a staging file. Only the
                    // processing owner may expose the installed result.
                    if case .completed = progress { return }
                    downloadProgress = progress
                    switch progress {
                    case .downloading(let progress):
                        if !isSilentUpdate {
                            fileSize = DownloadProgressMetrics.knownByteCount(
                                totalUnitCount: progress.totalUnitCount,
                                completedUnitCount: progress.completedUnitCount
                            )
                        }
                        if !progress.isFinished, !progress.isCancelled {
                            if isFailed { isFailed = false }
                            if !isActive { isActive = true }
                            if !isSilentUpdate, isFinishedDownloading {
                                isFinishedDownloading = false
                            }
                        }
                    case .uninitiated:
                        if !isActive { isActive = true }
                    case .completed:
                        // Terminal state is generation-fenced by DownloadController.
                        break
                    case .waitingForResponse:
                        if !isActive { isActive = true }
                    }
                }
            }).store(in: &cancellables)

        await { @MainActor in
            if isSilentUpdate {
                if !isUpdatingInstalledArtifact { isUpdatingInstalledArtifact = true }
                if !isFinishedDownloading { isFinishedDownloading = true }
                if !isFinishedProcessing { isFinishedProcessing = true }
                if !isActive { isActive = true }
                if isFailed { isFailed = false }
                downloadProgress = .waitingForResponse
            } else {
                if isUpdatingInstalledArtifact { isUpdatingInstalledArtifact = false }
                if isFinishedDownloading { isFinishedDownloading = false }
                if !isActive { isActive = true }
                if isFailed { isFailed = false }
            }
        }()

        // The controller installs its terminal waiter before resuming this
        // task. A PassthroughSubject does not replay a fast completion.
        return task
    }

    func uncompressedTransferStagingURL(operationID: UUID) -> URL {
        stagingPaths.url(for: .transfer, operationID: operationID)
    }

    func compressedTransferStagingURL(operationID: UUID) -> URL {
        stagingPaths.url(for: .compressed, operationID: operationID)
    }

    private func beginDownloadObservation() -> UUID {
        downloadObservationLock.withLock {
            downloadObservationGeneration = UUID()
            return downloadObservationGeneration
        }
    }

    func invalidateDownloadObservation() {
        downloadObservationLock.withLock {
            downloadObservationGeneration = UUID()
        }
    }

    private func downloadObservationIsCurrent(_ generation: UUID) -> Bool {
        downloadObservationLock.withLock {
            downloadObservationGeneration == generation
        }
    }

    @DownloadActor
    func sizeForLocalFile() -> UInt64 {
        do {
            let fileAttributes = try FileManager.default.attributesOfItem(atPath: localDestination.path)
            if let fileSize = fileAttributes[FileAttributeKey.size] as? NSNumber {
                return fileSize.uint64Value
            }
        } catch { }
        return 0
    }


    func decompressCandidate(
        at compressedCandidateURL: URL,
        operationID: UUID = UUID()
    ) throws -> URL {
        try Task.checkCancellation()
        guard let format = compressedCandidateURL == legacyBrotliURL ? .brotli : compressionFormat else { throw CocoaError(.fileReadUnsupportedScheme) }
        if FileManager.default.fileExists(atPath: compressedCandidateURL.path) {
            let compressedFileSize: Int
            do {
                guard let fileSize = try compressedCandidateURL.resourceValues(
                    forKeys: [.fileSizeKey]
                ).fileSize else {
                    throw CocoaError(.fileReadUnknown)
                }
                compressedFileSize = fileSize
            } catch {
                throw DownloadLocalFileInspectionError(
                    url: compressedCandidateURL,
                    underlyingError: error
                )
            }
            if compressedFileSize == 0 {
                throw DownloadCompressedPayloadValidationError.emptyFile(
                    compressedCandidateURL
                )
            }

            // A unique output prevents a cancelled older processor from
            // deleting or replacing a newer attempt's staging file.
            let temporaryOutputURL = decompressionStagingURL(operationID: operationID)
            try? FileManager.default.removeItem(at: temporaryOutputURL)
            do {
                try DownloadFileDecompressor.decompressFile(
                    at: compressedCandidateURL,
                    to: temporaryOutputURL,
                    format: format
                )
                try Task.checkCancellation()
                return temporaryOutputURL
            } catch {
                try? FileManager.default.removeItem(at: temporaryOutputURL)
                throw error
            }
        }
        throw CocoaError(.fileNoSuchFile)
    }
}


public extension Downloadable {
    convenience init(
        name: String,
        destination: DownloadDirectory,
        filename: String? = nil,
        url: URL,
        localDestinationChecksum: String? = nil,
        preservedLocalArtifactDirectories: Set<URL> = [],
        metadataStore: (any DownloadableMetadataStore)? = nil,
        shouldCheckForUpdates: Bool = true,
        updatesSilentlyWhenInstalled: Bool = false,
        recoverLegacyBrotli: Bool = false
    ) {
//        let filename = filename ?? url.lastPathComponent.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? url.lastPathComponent
        let filename = filename ?? url.lastPathComponent
        // TODO: macos 13+:   Downloadable(url: URL(string: "https://manabi.io/static/dictionaries/furigana.realm.br")!, mirrorURL: nil, name: "Furigana Data", localDestination: folderURL.appending(component: "furigana.realm")),
        self.init(
            url: url,
            mirrorURL: url,
            name: name,
            localDestination: destination.directoryURL.appendingPathComponent(filename),
            localDestinationChecksum: localDestinationChecksum,
            preservedLocalArtifactDirectories: preservedLocalArtifactDirectories,
            metadataStore: metadataStore,
            shouldCheckForUpdates: shouldCheckForUpdates,
            updatesSilentlyWhenInstalled: updatesSilentlyWhenInstalled,
            recoverLegacyBrotli: recoverLegacyBrotli
        )
    }

    // Deprecated; remove in favor of above with DownloadDirectory.
    convenience init?(name: String, groupIdentifier: String? = nil, parentDirectoryName: String, filename: String? = nil, downloadMirrors: [URL]) {
        guard let url = downloadMirrors.first else {
            return nil
        }
//        let filename = filename ?? url.lastPathComponent.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? url.lastPathComponent
        let filename = filename ?? url.lastPathComponent
        var containerURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first

        if let groupIdentifier = groupIdentifier ?? Self.groupIdentifier, let sharedContainerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) {
            containerURL = sharedContainerURL
        }

        guard let folderURL = containerURL?
            .appendingPathComponent(parentDirectoryName, isDirectory: true) else {
            return nil
        }
        // TODO: macos 13+:   Downloadable(url: URL(string: "https://manabi.io/static/dictionaries/furigana.realm.br")!, mirrorURL: nil, name: "Furigana Data", localDestination: folderURL.appending(component: "furigana.realm")),
        self.init(url: url, mirrorURL: downloadMirrors.dropFirst().first, name: name, localDestination: folderURL.appendingPathComponent(filename))
    }
}

@available(macOS 13.0, iOS 16.1, *)
public extension Downloadable {
    func backgroundAssetDownload(applicationGroupIdentifier: String? = nil) -> BAURLDownload? {
        guard let applicationGroupIdentifier = applicationGroupIdentifier ?? Self.groupIdentifier else { return nil }
        return BAURLDownload(identifier: localDestination.absoluteString, request: URLRequest(url: url), applicationGroupIdentifier: applicationGroupIdentifier, priority: .max)
    }
}
