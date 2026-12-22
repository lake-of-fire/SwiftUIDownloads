import Foundation
import SwiftUI
import Combine
import BackgroundAssets
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

private struct ChecksumVerificationMarker: Codable {
    let schemaVersion: Int?
    let expectedChecksum: String
    let fileSize: UInt64
    let modificationTimeIntervalSince1970: TimeInterval
    let fileSystemNumber: UInt64?
    let fileSystemFileNumber: UInt64?
}

/// Final UI admission lost the artifact already validated by this processor.
/// This must preserve the replacement instead of entering checksum recovery.
private struct DownloadFinalCompletionSourceChanged: LocalizedError {
    let url: URL
    var errorDescription: String? { "The installed download changed before completion: \(url.lastPathComponent)" }
}

struct ChecksumVerificationFileIdentity: Equatable, Sendable {
    let fileSize: UInt64
    let modificationTimeIntervalSince1970: TimeInterval
    let fileSystemNumber: UInt64?
    let fileSystemFileNumber: UInt64?
}

private let checksumVerificationMarkerSchemaVersion = 2

fileprivate func checksumVerificationFileIdentity(
    from fileAttributes: [FileAttributeKey: Any],
    allowingEmptyFile: Bool = false
) -> ChecksumVerificationFileIdentity? {
    let fileSize = (fileAttributes[.size] as? NSNumber)?.uint64Value ?? 0
    guard (allowingEmptyFile || fileSize > 0),
          let modificationDate = fileAttributes[.modificationDate] as? Date else {
        return nil
    }
    let rawFileSystemNumber = (fileAttributes[.systemNumber] as? NSNumber)?.uint64Value
#if DEBUG
    let fileSystemNumber = DownloadController.fileSystemNumberTransform?(rawFileSystemNumber)
        ?? rawFileSystemNumber
#else
    let fileSystemNumber = rawFileSystemNumber
#endif
    return ChecksumVerificationFileIdentity(
        fileSize: fileSize,
        modificationTimeIntervalSince1970: modificationDate.timeIntervalSince1970,
        fileSystemNumber: fileSystemNumber,
        fileSystemFileNumber: (fileAttributes[.systemFileNumber] as? NSNumber)?.uint64Value
    )
}

private func checksumVerificationMarker(
    _ marker: ChecksumVerificationMarker,
    matches identity: ChecksumVerificationFileIdentity
) -> Bool {
    // Version-one markers used a one-second modification-time tolerance. They
    // cannot distinguish rapid same-size replacements, so conservatively
    // rehash once and replace them with a version-two marker.
    guard marker.schemaVersion == checksumVerificationMarkerSchemaVersion,
          let markerSystemNumber = marker.fileSystemNumber,
          let markerSystemFileNumber = marker.fileSystemFileNumber,
          let identitySystemNumber = identity.fileSystemNumber,
          let identitySystemFileNumber = identity.fileSystemFileNumber else {
        return false
    }
    return marker.fileSize == identity.fileSize
        && marker.modificationTimeIntervalSince1970
            == identity.modificationTimeIntervalSince1970
        && markerSystemNumber == identitySystemNumber
        && markerSystemFileNumber == identitySystemFileNumber
}

private func sha1Checksum(for fileURL: URL) throws -> String {
    let fileHandle = try FileHandle(forReadingFrom: fileURL)
    defer { try? fileHandle.close() }

    let readObserver = DownloadController.checksumReadObserver
    var isFirstRead = true
    var hasher = Insecure.SHA1()
    while try autoreleasepool(invoking: {
        guard !Task.isCancelled else { return false }
        guard let data = try fileHandle.read(upToCount: 64 * 1024),
              !data.isEmpty else {
            return false
        }
        hasher.update(data: data)
        if isFirstRead {
            isFirstRead = false
            readObserver?()
        }
        return true
    }) {}

    try Task.checkCancellation()
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func sha256Checksum(for fileURL: URL) throws -> String {
    let fileHandle = try FileHandle(forReadingFrom: fileURL)
    defer { try? fileHandle.close() }

    var hasher = SHA256()
    while try autoreleasepool(invoking: {
        guard !Task.isCancelled else { return false }
        guard let data = try fileHandle.read(upToCount: 64 * 1024),
              !data.isEmpty else {
            return false
        }
        hasher.update(data: data)
        return true
    }) {}

    try Task.checkCancellation()
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func standardizedArtifactSourceURL(_ url: URL) -> URL {
    url.isFileURL ? url.standardizedFileURL : url.standardized
}

private func installedArtifactReceipt(
    _ receipt: InstalledArtifactReceipt,
    matches identity: ChecksumVerificationFileIdentity,
    allowingFileSystemNumberDrift: Bool = false
) -> Bool {
    receipt.byteCount == identity.fileSize
        && receipt.modificationTimeIntervalSince1970
            == identity.modificationTimeIntervalSince1970
        && (allowingFileSystemNumberDrift
            || receipt.fileSystemNumber == identity.fileSystemNumber)
        && receipt.fileSystemFileNumber == identity.fileSystemFileNumber
}

fileprivate enum InstalledArtifactReceiptValidationResult: Sendable {
    case missing
    case matched(InstalledArtifactReceipt)
    case mismatched
    case transientError(Error)

    var matchedReceipt: InstalledArtifactReceipt? {
        if case .matched(let receipt) = self {
            return receipt
        }
        return nil
    }

    var isMatched: Bool {
        matchedReceipt != nil
    }

    var isTransientError: Bool {
        if case .transientError = self {
            return true
        }
        return false
    }
}

private func isMissingFileError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain,
       nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
        return true
    }
    if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
        return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
       underlying.domain == NSPOSIXErrorDomain,
       underlying.code == Int(ENOENT) {
        return true
    }
    return false
}

private enum InstalledArtifactReceiptValidationError: LocalizedError {
    case missingOrInvalid(URL)

    var errorDescription: String? {
        switch self {
        case .missingOrInvalid(let url):
            return "The installed download at \(url.path) has no valid acquisition receipt."
        }
    }
}

private struct InstalledArtifactReceiptPersistenceVerificationError: LocalizedError {
    let destination: URL

    var errorDescription: String? {
        "The installed-artifact receipt was not retained for \(destination.path)."
    }
}

public enum DownloadableChecksumVerificationError: LocalizedError, Equatable {
    case emptyFile(URL)
    case fileChangedDuringVerification(URL)
    case mismatch(expected: String, actual: String)

    public var requiresCleanRedownload: Bool {
        true
    }

    public var errorDescription: String? {
        switch self {
        case let .emptyFile(url):
            return "Cannot verify empty file at \(url.path)"
        case let .fileChangedDuringVerification(url):
            return "File changed while its checksum was being verified at \(url.path)"
        case let .mismatch(expected, actual):
            return "SHA-1 mismatch. Expected \(expected), got \(actual)"
        }
    }
}

private struct DownloadLocalFileInspectionError: LocalizedError {
    let url: URL
    let underlyingError: Error

    var errorDescription: String? {
        "Unable to inspect local file at \(url.path): \(underlyingError.localizedDescription)"
    }
}

private func inspectLocalFile<T>(
    at url: URL,
    preservingMissingFileError: Bool = true,
    _ operation: () throws -> T
) throws -> T {
    do {
        return try operation()
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        if preservingMissingFileError && isMissingFileError(error) {
            throw error
        }
        throw DownloadLocalFileInspectionError(url: url, underlyingError: error)
    }
}

private func localFileAttributes(
    at url: URL,
    preservingMissingFileError: Bool = true
) throws -> [FileAttributeKey: Any] {
    try inspectLocalFile(
        at: url,
        preservingMissingFileError: preservingMissingFileError
    ) {
        try FileManager.default.attributesOfItem(atPath: url.path)
    }
}

private enum ChecksumRecoveryFileOwnership: Equatable {
    case absent
    case existing(ChecksumVerificationFileIdentity)
}

private func checksumRecoveryFileOwnership(at url: URL) throws -> ChecksumRecoveryFileOwnership {
    let attributes: [FileAttributeKey: Any]
    do {
        attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    } catch {
        if isMissingFileError(error) {
            return .absent
        }
        throw DownloadLocalFileInspectionError(url: url, underlyingError: error)
    }
    // Recovery may legitimately discard an empty corrupt file. Its physical
    // identity still has to survive the status-publication suspension.
    guard let identity = checksumVerificationFileIdentity(from: attributes, allowingEmptyFile: true) else {
        throw DownloadLocalFileInspectionError(url: url, underlyingError: CocoaError(.fileReadCorruptFile))
    }
    return .existing(identity)
}

private enum DownloadCompressedPayloadValidationError: LocalizedError {
    case emptyFile(URL)

    var errorDescription: String? {
        switch self {
        case let .emptyFile(url):
            return "The compressed download at \(url.path) is empty."
        }
    }
}

// TODO: Extract download state transitions + import handling into a small processor/state machine once behavior stabilizes.

@globalActor
public actor DownloadActor {
    public static let shared = DownloadActor()
}

fileprivate func errorDescription(from error: Error) -> String {
    let nsError = error as NSError
    if let checksumError = error as? DownloadableChecksumVerificationError {
        return checksumError.localizedDescription
    } else if let installError = error as? URLResourceDownloadInstallError {
        return installError.localizedDescription
    } else if let httpError = error as? URLResourceDownloadHTTPError {
        return httpError.localizedDescription
    }
    if let urlError = error as? URLError {
        switch urlError.code {
        case .unknown:
            return "Unknown Error"
        case .cancelled:
            return "Request Cancelled"
        case .badURL:
            return "Bad URL"
        case .timedOut:
            return "Request Timed Out"
        case .unsupportedURL:
            return "Unsupported URL"
        case .cannotFindHost:
            return "Cannot Find Host"
        case .cannotConnectToHost:
            return "Cannot Connect To Host"
        case .networkConnectionLost:
            return "Network Connection Lost"
        case .dnsLookupFailed:
            return "DNS Lookup Failed"
        case .httpTooManyRedirects:
            return "Too Many Redirects"
        case .resourceUnavailable:
            return "Resource Unavailable"
        case .notConnectedToInternet:
            return "Not Connected To Internet"
        case .redirectToNonExistentLocation:
            return "Redirect To Non-Existent Location"
        case .badServerResponse:
            return "Bad Server Response"
        case .userCancelledAuthentication:
            return "User Cancelled Authentication"
        case .userAuthenticationRequired:
            return "User Authentication Required"
        case .zeroByteResource:
            return "Zero Byte Resource"
        case .cannotDecodeRawData:
            return "Cannot Decode Raw Data"
        case .cannotDecodeContentData:
            return "Cannot Decode Content Data"
        case .cannotParseResponse:
            return "Cannot Parse Response"
        case .appTransportSecurityRequiresSecureConnection:
            return "App Transport Security Requires Secure Connection"
        case .fileDoesNotExist:
            return "File Does Not Exist"
        case .fileIsDirectory:
            return "File Is Directory"
        case .noPermissionsToReadFile:
            return "No Permissions To Read File"
        case .dataLengthExceedsMaximum:
            return "Data Length Exceeds Maximum"
        default:
            return urlError.localizedDescription
        }
    } else if let posixError = error as? POSIXError {
        switch posixError.code {
        case .ENOSPC: // No space on device
            return "No space left on device."
        default:
            return posixError.localizedDescription
        }
    } else if let httpResponse = nsError.userInfo[NSUnderlyingErrorKey] as? HTTPURLResponse {
        let statusCode = httpResponse.statusCode
        let statusCodeString = HTTPURLResponse.localizedString(forStatusCode: statusCode)
        let responseBody = nsError.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
        return "HTTP Status Code: \(statusCode) - \(statusCodeString)\nResponse Body: \(responseBody)"
    } else {
        return nsError.localizedDescription
    }
}

fileprivate func requiresCleanChecksumRedownload(_ error: Error) -> Bool {
    (error as? DownloadableChecksumVerificationError)?
        .requiresCleanRedownload == true
}

fileprivate extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var addedDict = [Element: Bool]()

        return filter {
            addedDict.updateValue(true, forKey: $0) == nil
        }
    }

    mutating func removeDuplicates() {
        self = self.removingDuplicates()
    }
}

/// The canonical identity of one download operation.
///
/// Remote validators may be shared by source URL, but transfer ownership is
/// scoped to both the standardized source and installed destination.
public struct DownloadOperationKey: Hashable, Sendable {
    private static let taskDescriptionPrefix = "SwiftUIDownloads.DownloadOperationKey.v1."

    public let sourceURL: URL
    public let destinationURL: URL

    public init(sourceURL: URL, destinationURL: URL) {
        self.sourceURL = Self.standardizedSourceURL(sourceURL)
        self.destinationURL = destinationURL.absoluteURL.standardizedFileURL
    }

    static func standardizedSourceURL(_ sourceURL: URL) -> URL {
        sourceURL.isFileURL
            ? sourceURL.absoluteURL.standardizedFileURL
            : sourceURL.absoluteURL.standardized
    }

    /// A reversible representation used to associate URLSession tasks with
    /// their exact logical operation.
    public var taskDescription: String {
        let encodedSource = Data(sourceURL.absoluteString.utf8).base64EncodedString()
        let encodedDestination = Data(destinationURL.absoluteString.utf8).base64EncodedString()
        return Self.taskDescriptionPrefix + encodedSource + "." + encodedDestination
    }

    public init?(taskDescription: String) {
        guard taskDescription.hasPrefix(Self.taskDescriptionPrefix) else { return nil }
        let payload = taskDescription.dropFirst(Self.taskDescriptionPrefix.count)
        let components = payload.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard components.count == 2,
              let sourceData = Data(base64Encoded: String(components[0])),
              let destinationData = Data(base64Encoded: String(components[1])),
              let sourceString = String(data: sourceData, encoding: .utf8),
              let destinationString = String(data: destinationData, encoding: .utf8),
              let sourceURL = URL(string: sourceString),
              let destinationURL = URL(string: destinationString)
        else {
            return nil
        }
        self.init(sourceURL: sourceURL, destinationURL: destinationURL)
    }
}

public enum DownloadExecutionKind: Hashable, Sendable {
    case download
    case importable(
        deleteAfterImport: Bool,
        glossaryFTSEnabled: Bool,
        importOperationIdentifier: String?
    )
}

/// Immutable behavior that every descriptor sharing an operation key must
/// agree on. Display names are intentionally excluded so callers may rename a
/// download without creating a second operation.
public struct DownloadExecutionConfigurationSignature: Hashable, Sendable {
    public let mirrorURL: URL?
    public let localDestinationChecksum: String?
    public let preservedLocalArtifactDirectories: [URL]
    public let metadataCacheNamespace: String
    public let kind: DownloadExecutionKind

    public init(
        mirrorURL: URL?,
        localDestinationChecksum: String?,
        preservedLocalArtifactDirectories: Set<URL>,
        metadataCacheNamespace: String,
        kind: DownloadExecutionKind
    ) {
        self.mirrorURL = mirrorURL.map(DownloadOperationKey.standardizedSourceURL)
        self.localDestinationChecksum = Self.normalizedOptionalString(
            localDestinationChecksum,
            lowercased: true
        )
        self.preservedLocalArtifactDirectories = Array(Set(
            preservedLocalArtifactDirectories.map {
                $0.absoluteURL.standardizedFileURL
            }
        )).sorted { $0.absoluteString < $1.absoluteString }
        self.metadataCacheNamespace = metadataCacheNamespace
        self.kind = kind
    }

    static func normalizedOptionalString(
        _ value: String?,
        lowercased: Bool = false
    ) -> String? {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return nil
        }
        return lowercased ? normalized.lowercased() : normalized
    }
}

public struct DownloadOperationConfigurationConflictError: LocalizedError, Sendable {
    public let operationKey: DownloadOperationKey
    public let admittedConfiguration: DownloadExecutionConfigurationSignature
    public let proposedConfiguration: DownloadExecutionConfigurationSignature

    public init(
        operationKey: DownloadOperationKey,
        admittedConfiguration: DownloadExecutionConfigurationSignature,
        proposedConfiguration: DownloadExecutionConfigurationSignature
    ) {
        self.operationKey = operationKey
        self.admittedConfiguration = admittedConfiguration
        self.proposedConfiguration = proposedConfiguration
    }

    public var errorDescription: String? {
        "A download is already registered for this source and destination with incompatible settings."
    }
}

public class Downloadable: ObservableObject, Identifiable, Hashable, @unchecked Sendable {
    public static var groupIdentifier: String? = nil
    public let objectWillChange = ObservableObjectPublisher()
    
    public let url: URL
    let mirrorURL: URL?
    public let name: String
    public let localDestination: URL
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
            kind: .download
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
        updatesSilentlyWhenInstalled: Bool = false
    ) {
        self.url = url
        self.mirrorURL = mirrorURL
        self.name = name
        self.localDestination = localDestination
        self.id = DownloadOperationKey(sourceURL: url, destinationURL: localDestination)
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
    
    var compressionFormat: DownloadCompressionFormat? {
        DownloadCompressionFormat(pathExtension: url.pathExtension)
    }

    var isCompressedDownload: Bool {
        compressionFormat != nil
    }

    public var compressedFileURL: URL {
        return localDestination.appendingPathExtension(compressionFormat?.pathExtension ?? "br")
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
        let compressedArtifactExists = isCompressedDownload
            && FileManager.default.fileExists(atPath: compressedFileURL.path)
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

    fileprivate func installedArtifactReceiptValidationState() -> InstalledArtifactReceiptValidationResult {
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

    fileprivate func validateInstalledArtifact(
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

    fileprivate func storedReceiptMatchingMetadataIdentity(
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
            finalResponseURL: finalResponseURL.map(standardizedArtifactSourceURL),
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

    public func ensureVerifiedLocalDestinationChecksum() throws {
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

        if let verification = loadedMarker,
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

    fileprivate func requireFileIdentity(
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
            || (isCompressedDownload && FileManager.default.fileExists(atPath: compressedFileURL.path))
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
        let expectedContentLength = response.expectedContentLength
        await MainActor.run {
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
                    if isSilentUpdate,
                       case .completed(_, _, let error) = progress,
                       error != nil {
                        return
                    }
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
        guard let format = compressionFormat else { throw CocoaError(.fileReadUnsupportedScheme) }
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

final class DownloadDirectoryURLCache: @unchecked Sendable {
    static let shared = DownloadDirectoryURLCache()

    struct Key: Hashable {
        let directory: DownloadDirectory
        let configuredRoot: String?
        let testAppGroupPath: String?
    }

    private let lock = NSLock()
    private let appGroupContainerURLProvider: @Sendable (String) -> URL?
#if DEBUG
    private let usesXCTestAppGroupOverride: Bool
#endif
    private var resolvedURLs = [Key: URL]()
    private var appGroupContainerURLs = [String: URL]()
    private var documentsBaseURL: URL?
    private var appSupportBaseURL: URL?

    init(
        appGroupContainerURLProvider: @escaping @Sendable (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        usesXCTestAppGroupOverride: Bool = true
    ) {
        self.appGroupContainerURLProvider = appGroupContainerURLProvider
#if DEBUG
        self.usesXCTestAppGroupOverride = usesXCTestAppGroupOverride
#endif
    }

#if DEBUG
    static let hasIsolatedUITestLaunchArg: Bool = ProcessInfo.processInfo.arguments.contains("--ui-test-isolated-data-root")
    static let isRunningXCTest: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
        || NSClassFromString("XCTest.XCTestCase") != nil

    @inline(__always)
    static func envValue(_ name: UnsafePointer<CChar>) -> String? {
        guard let raw = getenv(name), raw[0] != 0 else { return nil }
        return String(cString: raw)
    }

    enum TestAppGroupResolutionError: Error, Equatable {
        case symlinkNotAllowed(String)
        case notADirectory(String)
        case invalidPID
    }

    static func resolveTestAppGroupPath(
        rawPath: String?,
        perPIDEnabled: Bool,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        fileManager: FileManager = .default
    ) throws -> String? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        guard perPIDEnabled else { return rawPath }
        guard pid > 0 else { throw TestAppGroupResolutionError.invalidPID }

        let baseURL = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
        if let attributes = try? fileManager.attributesOfItem(atPath: baseURL.path) {
            let type = attributes[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                throw TestAppGroupResolutionError.symlinkNotAllowed(baseURL.path)
            }
            guard type == .typeDirectory else {
                throw TestAppGroupResolutionError.notADirectory(baseURL.path)
            }
        } else {
            try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
            let attributes = try fileManager.attributesOfItem(atPath: baseURL.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw TestAppGroupResolutionError.notADirectory(baseURL.path)
            }
        }

        let resolvedBase = baseURL.resolvingSymlinksInPath().standardizedFileURL
        let pidComponent = "pid-\(pid)"
        let pidURL = resolvedBase.appendingPathComponent(pidComponent, isDirectory: true)

        if let attributes = try? fileManager.attributesOfItem(atPath: pidURL.path) {
            let type = attributes[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                throw TestAppGroupResolutionError.symlinkNotAllowed(pidURL.path)
            }
            guard type == .typeDirectory else {
                throw TestAppGroupResolutionError.notADirectory(pidURL.path)
            }
        } else {
            do {
                try fileManager.createDirectory(at: pidURL, withIntermediateDirectories: false)
            } catch {
                guard let attributes = try? fileManager.attributesOfItem(atPath: pidURL.path),
                      attributes[.type] as? FileAttributeType == .typeDirectory else {
                    throw error
                }
            }
        }

        let resolvedPID = pidURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedPID == resolvedBase.appendingPathComponent(pidComponent).standardizedFileURL else {
            throw TestAppGroupResolutionError.symlinkNotAllowed(pidURL.path)
        }
        return resolvedPID.path
    }
#endif

    func resolvedURL(for directory: DownloadDirectory) -> URL {
#if DEBUG
        if Self.hasIsolatedUITestLaunchArg {
            do {
                if let isolatedURL = try directory.isolatedUITestDirectoryURL(
                    arguments: ProcessInfo.processInfo.arguments,
                    environment: ProcessInfo.processInfo.environment,
                    temporaryDirectory: FileManager.default.temporaryDirectory
                ) {
                    return isolatedURL
                }
            } catch {
                // A malformed isolated launch must never fall through to the
                // developer's shared download data or a stale test override.
                preconditionFailure("Invalid isolated UI-test download identity: \(error)")
            }
        }
        let configuredRoot = Self.envValue("JVIDS_MANABI_DATA_ROOT")
        // Opting out of XCTest's container must also bypass the test plan's
        // explicit app-group path so the injected provider owns resolution.
        let testAppGroupPath: String?
        if usesXCTestAppGroupOverride {
            do {
                testAppGroupPath = try Self.resolveTestAppGroupPath(
                    rawPath: Self.envValue("MANABI_TEST_APP_GROUP_DIR"),
                    perPIDEnabled: Self.envValue("MANABI_TEST_APP_GROUP_PER_PID") == "1"
                )
            } catch {
                preconditionFailure("Invalid MANABI_TEST_APP_GROUP_DIR per-PID directory: \(error)")
            }
        } else {
            testAppGroupPath = nil
        }
        let key = Key(
            directory: directory,
            configuredRoot: configuredRoot,
            testAppGroupPath: testAppGroupPath
        )
#else
        let key = Key(
            directory: directory,
            configuredRoot: nil,
            testAppGroupPath: nil
        )
#endif
        lock.lock()
        if let cached = resolvedURLs[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let (url, shouldCache) = computeURL(
            for: directory,
            configuredRoot: key.configuredRoot,
            testAppGroupPath: key.testAppGroupPath
        )
        if shouldCache {
            lock.lock()
            if resolvedURLs.count >= 128 {
                resolvedURLs.removeAll(keepingCapacity: true)
            }
            resolvedURLs[key] = url
            lock.unlock()
        }
        return url
    }

    private func fallbackUserDomainContainerURL(
        for searchPath: FileManager.SearchPathDirectory
    ) -> URL {
        lock.lock()
        if searchPath == .documentDirectory, let cached = documentsBaseURL {
            lock.unlock()
            return cached
        }
        if searchPath == .applicationSupportDirectory, let cached = appSupportBaseURL {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = FileManager.default.urls(for: searchPath, in: .userDomainMask).first!
        lock.lock()
        if searchPath == .documentDirectory {
            documentsBaseURL = resolved
        } else if searchPath == .applicationSupportDirectory {
            appSupportBaseURL = resolved
        }
        lock.unlock()
        return resolved
    }

    private func baseContainerURL(
        searchPath: FileManager.SearchPathDirectory,
        groupIdentifier: String?,
        testAppGroupPath: String?
    ) -> (url: URL, cacheable: Bool) {
#if DEBUG
        if groupIdentifier != nil {
            if let testAppGroupPath, !testAppGroupPath.isEmpty {
                return (URL(fileURLWithPath: testAppGroupPath, isDirectory: true), true)
            }
            if Self.isRunningXCTest && usesXCTestAppGroupOverride {
                return (DownloadDirectory.defaultProcessScopedTestAppGroupURL, true)
            }
        }
#endif
        if let groupIdentifier {
            lock.lock()
            let cachedContainer = appGroupContainerURLs[groupIdentifier]
            lock.unlock()
            if let cachedContainer {
                return (cachedContainer, true)
            }
            if let resolved = appGroupContainerURLProvider(groupIdentifier) {
                lock.lock()
                appGroupContainerURLs[groupIdentifier] = resolved
                lock.unlock()
                return (resolved, true)
            }
            return (fallbackUserDomainContainerURL(for: searchPath), false)
        }
        return (fallbackUserDomainContainerURL(for: searchPath), true)
    }

    private func computeURL(
        for directory: DownloadDirectory,
        configuredRoot: String?,
        testAppGroupPath: String?
    ) -> (url: URL, cacheable: Bool) {
#if DEBUG
        if let configuredRoot, !configuredRoot.isEmpty {
            var url = URL(fileURLWithPath: configuredRoot, isDirectory: true)
            switch directory {
            case .documents(let parentDirectoryName, let subdirectoryName, _),
                 .appSupport(let parentDirectoryName, let subdirectoryName, _):
                if let parentDirectoryName {
                    url.appendPathComponent(parentDirectoryName, isDirectory: true)
                }
                if let subdirectoryName {
                    url.appendPathComponent(subdirectoryName, isDirectory: true)
                }
            }
            return (url, true)
        }
#endif
        switch directory {
        case .documents(
            let parentDirectoryName,
            let subdirectoryName,
            let groupIdentifier
        ):
            let (containerURL, cacheable) = baseContainerURL(
                searchPath: .documentDirectory,
                groupIdentifier: groupIdentifier,
                testAppGroupPath: testAppGroupPath
            )
            var url = containerURL.appendingPathComponent("swiftui-downloads", isDirectory: true)
            if let parentDirectoryName {
                url = containerURL.appendingPathComponent(parentDirectoryName, isDirectory: true)
            }
            if let subdirectoryName {
                url = url.appendingPathComponent(subdirectoryName, isDirectory: true)
            }
            return (url, cacheable)

        case .appSupport(let parentDirectoryName, let subdirectoryName, let groupIdentifier):
            let (containerURL, cacheable) = baseContainerURL(
                searchPath: .applicationSupportDirectory,
                groupIdentifier: groupIdentifier,
                testAppGroupPath: testAppGroupPath
            )
            var url = containerURL
            if let parentDirectoryName {
                url = url.appendingPathComponent(parentDirectoryName, isDirectory: true)
            }
            if let subdirectoryName {
                url = url.appendingPathComponent(subdirectoryName, isDirectory: true)
            }
            return (url, cacheable)
        }
    }
}

public enum DownloadDirectory: Hashable, Sendable {
    case documents(
        parentDirectoryName: String?,
        subdirectoryName: String? = nil,
        groupIdentifier: String?
    )
    
    case appSupport(
        parentDirectoryName: String?,
        subdirectoryName: String? = nil,
        groupIdentifier: String?
    )
    
    public var directoryURL: URL {
        DownloadDirectoryURLCache.shared.resolvedURL(for: self)
    }

#if DEBUG
    enum IsolatedUITestDirectoryError: Error {
        case invalidRunID
    }

    /// Resolve inside the launched app, whose sandbox temp directory differs
    /// from the XCTest runner's. Keep the existing Manabi isolated app-group
    /// layout without importing the application or creating any files here.
    func isolatedUITestDirectoryURL(
        arguments: [String],
        environment: [String: String],
        temporaryDirectory: URL
    ) throws -> URL? {
        guard arguments.contains("--ui-test-isolated-data-root") else { return nil }
        let parent: String?
        let child: String?
        let group: String?
        let defaultDirectory: String?
        switch self {
        case .documents(let parentDirectoryName, let subdirectoryName, let groupIdentifier):
            (parent, child, group) = (parentDirectoryName, subdirectoryName, groupIdentifier)
            defaultDirectory = "swiftui-downloads"
        case .appSupport(let parentDirectoryName, let subdirectoryName, let groupIdentifier):
            (parent, child, group) = (parentDirectoryName, subdirectoryName, groupIdentifier)
            defaultDirectory = nil
        }
        guard group != nil else { return nil }
        guard let runID = environment["MANABI_UI_TEST_DATA_ROOT_RUN_ID"],
              let parsed = UUID(uuidString: runID),
              parsed.uuidString.lowercased() == runID else {
            throw IsolatedUITestDirectoryError.invalidRunID
        }
        var url = temporaryDirectory
            .appendingPathComponent("ManabiReaderUITests", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent("app-group", isDirectory: true)
        if let directory = parent ?? defaultDirectory {
            url.appendPathComponent(directory, isDirectory: true)
        }
        if let child {
            url.appendPathComponent(child, isDirectory: true)
        }
        return url
    }

    fileprivate static var defaultProcessScopedTestAppGroupURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "manabi-reader-test-app-group-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true
        )
    }
#endif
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
        updatesSilentlyWhenInstalled: Bool = false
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
            updatesSilentlyWhenInstalled: updatesSilentlyWhenInstalled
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

private enum DownloadAttemptExecutionError: LocalizedError {
    case completedStateMissing(url: URL)

    var errorDescription: String? {
        switch self {
        case .completedStateMissing(let url):
            return "Download finished without a terminal state for \(url.absoluteString)"
        }
    }
}

/// Internal handoff from the completed GET to its owning processing attempt.
/// Keeping this separate preserves the public progress enum's source shape.
struct DownloadTransferResult: Sendable {
    let destinationLocation: URL
    let etag: String?
    let lastModified: Date?
    let finalResponseURL: URL?

    init(
        destinationLocation: URL,
        etag: String?,
        lastModified: Date?,
        finalResponseURL: URL? = nil
    ) {
        self.destinationLocation = destinationLocation
        self.etag = etag
        self.lastModified = lastModified
        self.finalResponseURL = finalResponseURL
    }
}

private final class DownloadAttemptTerminalWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let lastModified: @Sendable () -> Date?
    private let finalResponseURL: @Sendable () -> URL?
    private var continuation: CheckedContinuation<DownloadTransferResult, Error>?
    private var cancellable: AnyCancellable?

    init(
        url: URL,
        lastModified: @escaping @Sendable () -> Date?,
        finalResponseURL: @escaping @Sendable () -> URL?,
        continuation: CheckedContinuation<DownloadTransferResult, Error>
    ) {
        self.url = url
        self.lastModified = lastModified
        self.finalResponseURL = finalResponseURL
        self.continuation = continuation
    }

    func subscribe(to publisher: AnyPublisher<URLResourceDownloadTaskProgress, Error>) {
        let cancellable = publisher.sink(
            receiveCompletion: { [self] completion in
                switch completion {
                case .failure(let error):
                    finish(.failure(error))
                case .finished:
                    finish(.failure(
                        DownloadAttemptExecutionError
                            .completedStateMissing(url: url)
                    ))
                }
            },
            receiveValue: { [self] progress in
                guard case let .completed(
                    destinationLocation,
                    etag,
                    error
                ) = progress else { return }
                if let error {
                    finish(.failure(error))
                } else if let destinationLocation {
                    finish(.success(DownloadTransferResult(
                        destinationLocation: destinationLocation,
                        etag: etag,
                        lastModified: lastModified(),
                        finalResponseURL: finalResponseURL()
                    )))
                } else {
                    finish(.failure(
                        DownloadAttemptExecutionError
                            .completedStateMissing(url: url)
                    ))
                }
            }
        )
        lock.lock()
        if continuation == nil {
            lock.unlock()
            cancellable.cancel()
            return
        }
        self.cancellable = cancellable
        lock.unlock()
    }

    private func finish(_ result: Result<DownloadTransferResult, Error>) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        let cancellable = self.cancellable
        self.cancellable = nil
        lock.unlock()

        cancellable?.cancel()
        continuation.resume(with: result)
    }
}

public class DownloadController: NSObject, ObservableObject, @unchecked Sendable {
    // Scoped checksum-worker interception for cancellation behavior tests.
    // Called once per SHA-1 hash; never a process-global replacement.
    @TaskLocal static var checksumReadObserver: (@Sendable () -> Void)?
#if DEBUG
    @TaskLocal static var fileSystemNumberTransform: (@Sendable (UInt64?) -> UInt64?)?
#endif

    public let objectWillChange = ObservableObjectPublisher()
    
    typealias DownloadAttemptExecutor = @Sendable (
        _ download: Downloadable,
        _ session: URLSession
    ) async throws -> DownloadTransferResult
    private struct ProcessingTaskRecord {
        let id: UUID
        let task: Task<Void, Never>
        let completion: DownloadWorkCompletion
        var isSilentUpdate = false
    }
    private struct SuccessfulDownloadMetadata: Sendable {
        let downloadedAt: Date
        let etag: String?
        let remoteModifiedAt: Date?
        let checkedAt: Date?
    }
    private struct PendingInstalledArtifactReceipt: Sendable {
        let receipt: InstalledArtifactReceipt
        let successfulDownloadMetadata: SuccessfulDownloadMetadata?
    }
    private enum DownloadAdmission {
        case owner(Downloadable)
        case compatibleReplay(owner: Downloadable)
        case rejected
    }

    nonisolated(unsafe) public static var shared: DownloadController = {
        return DownloadController()
    }()
    
    @MainActor
    @Published public var isPending = false
    @MainActor
    @Published public var assuredDownloads = Set<Downloadable>()
    @MainActor
    @Published public var activeDownloads = Set<Downloadable>()
    @MainActor
    @Published public var finishedDownloads = Set<Downloadable>()
    @MainActor
    @Published public var failedDownloads = Set<Downloadable>()

    @MainActor
    public var unfinishedDownloads: [Downloadable] {
        let active = activeDownloads.filter {
            $0.isActive
                && !$0.isFailed
                && !$0.isFinishedDownloading
                && !$0.isFinishedProcessing
                && !$0.isUpdatingInstalledArtifact
        }
        let failed = failedDownloads.filter(\.isFailed)
        let downloads: [Downloadable] = Array(Set(active).union(Set(failed)))
        return downloads.sorted(by: { $0.name > $1.name })
    }

    @MainActor
    public var unfinishedDownloadsIncludingImports: [Downloadable] {
        let importing = finishedDownloads.filter {
            !$0.isFinishedProcessing && !$0.isUpdatingInstalledArtifact
        }
        let active = activeDownloads.filter {
            $0.isActive
                && !$0.isFailed
                && !$0.isFinishedDownloading
                && !$0.isFinishedProcessing
                && !$0.isUpdatingInstalledArtifact
        }
        let failed = failedDownloads.filter(\.isFailed)
        let downloads = Set(active)
            .union(Set(failed))
            .union(Set(importing))
        return Array(downloads).sorted(by: { $0.name > $1.name })
    }
    
    private var observation: NSKeyValueObservation?
    private var cancellables = Set<AnyCancellable>()
    private var downloadStatusCancellables = [DownloadOperationKey: Set<AnyCancellable>]()
    private var processingTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    private var checksumRecoveryTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    private var downloadTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    private var deferredSilentUpdateTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    private var interruptedSilentUpdates = Set<DownloadOperationKey>()
    private var remoteModificationTasks = [UUID: (
        key: DownloadOperationKey, task: Task<RemoteModificationCheckResult, Never>
    )]()
    enum AppLifecycleIntent: Equatable, Sendable {
        case foreground
        case background
    }

    private struct LifecycleTransitionState {
        var latestGeneration: UInt64 = 0
        var latestIntent: AppLifecycleIntent = .foreground
        var latestBackgroundGeneration: UInt64 = 0
        var lastExecutedGeneration: UInt64 = 0
        var lastExecutedIntent: AppLifecycleIntent?
        var drainTask: Task<Void, Never>?
        var activeForegroundResumeTask: Task<Void, Never>?
    }

    private(set) var remoteModificationChecksPaused = false
    private var remoteModificationGeneration: UInt64 = 0
    private let lifecycleTransitionLock = NSLock()
    private var lifecycleTransitionState = LifecycleTransitionState()

    @DownloadActor
    public var isPausedForBackgrounding: Bool {
        remoteModificationChecksPaused || currentLifecycleIntent() == .background
    }
#if DEBUG
    /// Lets lifecycle tests hold a real drain after its owner snapshot.
    @DownloadActor var backgroundDrainDidCaptureWork: (@Sendable () async -> Void)?
    @DownloadActor var deferredCheckWillStart: (@DownloadActor @Sendable () -> Void)?

    @DownloadActor
    func simulatePendingInstalledArtifactReceiptFileSystemNumberDrift(
        for download: Downloadable,
        delta: UInt64 = 7
    ) -> Bool {
        guard let pending = pendingInstalledArtifactReceipts[download.id] else {
            return false
        }
        let receipt = pending.receipt
        let drifted = InstalledArtifactReceipt(
            schemaVersion: receipt.schemaVersion,
            requestedSourceURL: receipt.requestedSourceURL,
            finalResponseURL: receipt.finalResponseURL,
            destinationURL: receipt.destinationURL,
            sha256Digest: receipt.sha256Digest,
            byteCount: receipt.byteCount,
            modificationTimeIntervalSince1970: receipt.modificationTimeIntervalSince1970,
            fileSystemNumber: (receipt.fileSystemNumber ?? 0) &+ delta,
            fileSystemFileNumber: receipt.fileSystemFileNumber
        )
        pendingInstalledArtifactReceipts[download.id] = PendingInstalledArtifactReceipt(
            receipt: drifted,
            successfulDownloadMetadata: pending.successfulDownloadMetadata
        )
        return true
    }
#endif
    private var downloadAttemptIDs = [DownloadOperationKey: UUID]()
    private var activeTransferStagingURLs = Set<URL>()
    private var checksumRecoveriesReadyForProcessing = Set<DownloadOperationKey>()
    private var checksumRedownloadAttempted = Set<DownloadOperationKey>()
    private var completionMetadataRetryDownloadIDs = Set<DownloadOperationKey>()
    private var pendingInstalledArtifactReceipts = [
        DownloadOperationKey: PendingInstalledArtifactReceipt
    ]()
    private var admittedDownloads = [DownloadOperationKey: Downloadable]()
    private let session: URLSession
    private let attemptExecutor: DownloadAttemptExecutor?
    private let retryPolicyProvider: @Sendable () -> DownloadRetryPolicy
    private let retrySleeper: @Sendable (UInt64) async throws -> Void
    
    public override init() {
        self.session = .shared
        self.attemptExecutor = nil
        self.retryPolicyProvider = { .default }
        self.retrySleeper = { try await Task.sleep(nanoseconds: $0) }
        super.init()
        configureStateObservers()
        configureAppLifecycleObservers()
    }

    public init(session: URLSession) {
        self.session = session
        self.attemptExecutor = nil
        self.retryPolicyProvider = { .default }
        self.retrySleeper = { try await Task.sleep(nanoseconds: $0) }
        super.init()
        configureStateObservers()
        configureAppLifecycleObservers()
    }

    init(
        session: URLSession,
        attemptExecutor: DownloadAttemptExecutor?,
        retryPolicyProvider: @escaping @Sendable () -> DownloadRetryPolicy = { .default },
        retrySleeper: @escaping @Sendable (UInt64) async throws -> Void = {
            try await Task.sleep(nanoseconds: $0)
        }
    ) {
        self.session = session
        self.attemptExecutor = attemptExecutor
        self.retryPolicyProvider = retryPolicyProvider
        self.retrySleeper = retrySleeper
        super.init()
        configureStateObservers()
        configureAppLifecycleObservers()
    }

    private func configureStateObservers() {
        $activeDownloads
            .removeDuplicates()
//            .print("#")
            .combineLatest($failedDownloads.removeDuplicates())
            .sink { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refreshPublishedDownloadState()
                }
            }
            .store(in: &cancellables)
    }


    /// Re-derive aggregate publication from each child's current lifecycle
    /// state after publisher scheduling. Captured set values can be stale by
    /// the time this work reaches the main actor.
    @MainActor
    private func refreshPublishedDownloadState() {
        let currentActiveDownloads = Set(activeDownloads.filter {
            $0.isActive
                && !$0.isFailed
                && !$0.isFinishedDownloading
                && !$0.isFinishedProcessing
                && !$0.isUpdatingInstalledArtifact

        })
        let currentFailedDownloads = Set(failedDownloads.filter(\.isFailed))
        let currentFinishedDownloads = Set(finishedDownloads.filter {
            $0.isFinishedDownloading && !$0.isFailed
        })
        if activeDownloads != currentActiveDownloads {
            activeDownloads = currentActiveDownloads
        }
        if failedDownloads != currentFailedDownloads {
            failedDownloads = currentFailedDownloads
        }
        if finishedDownloads != currentFinishedDownloads {
            finishedDownloads = currentFinishedDownloads
        }
        let pending = !currentActiveDownloads.isEmpty || !currentFailedDownloads.isEmpty
        if isPending != pending {
            isPending = pending
        } else {
            objectWillChange.send()
        }
    }

    private func configureAppLifecycleObservers() {
#if canImport(UIKit)
        NotificationCenter.default
            .publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.enqueueAppLifecycleTransition(.background)
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification))
            .sink { [weak self] _ in
                self?.enqueueAppLifecycleTransition(.foreground)
            }
            .store(in: &cancellables)
#endif
    }

    @discardableResult
    func enqueueAppLifecycleTransition(
        _ intent: AppLifecycleIntent
    ) -> Task<Void, Never> {
        lifecycleTransitionLock.lock()
        lifecycleTransitionState.latestGeneration &+= 1
        let enqueuedGeneration = lifecycleTransitionState.latestGeneration
        lifecycleTransitionState.latestIntent = intent
        if intent == .background {
            lifecycleTransitionState.latestBackgroundGeneration = enqueuedGeneration
        }
        let foregroundTaskToCancel = intent == .background
            ? lifecycleTransitionState.activeForegroundResumeTask
            : nil
        let drainTask: Task<Void, Never>
        if let existingDrainTask = lifecycleTransitionState.drainTask {
            drainTask = existingDrainTask
        } else {
            let newDrainTask = Task<Void, Never> { @DownloadActor [weak self] in
                guard let self else { return }
                await self.drainAppLifecycleTransitions()
            }
            lifecycleTransitionState.drainTask = newDrainTask
            drainTask = newDrainTask
        }
        lifecycleTransitionLock.unlock()

        if let foregroundTaskToCancel {
            foregroundTaskToCancel.cancel()
            // Cancel other in-flight downloads, processors, and HEAD checks immediately
            // on @DownloadActor rather than head-of-line blocking behind foreground recovery.
            Task<Void, Never> { @DownloadActor [weak self] in
                self?.cancelInFlightWorkImmediatelyForBackgroundIntent()
            }
        }
        return drainTask
    }

    private func currentLifecycleIntent() -> AppLifecycleIntent {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        return lifecycleTransitionState.latestIntent
    }

    private func currentLifecycleState() -> (generation: UInt64, intent: AppLifecycleIntent) {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        return (lifecycleTransitionState.latestGeneration, lifecycleTransitionState.latestIntent)
    }

    @DownloadActor
    private func takeNextLifecycleTransition() -> (generation: UInt64, intent: AppLifecycleIntent)? {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        let state = lifecycleTransitionState
        if state.lastExecutedGeneration == state.latestGeneration {
            lifecycleTransitionState.drainTask = nil
            return nil
        }
        let generation = state.latestGeneration
        let intent = state.latestIntent
        if intent == .foreground,
           state.lastExecutedIntent == .foreground,
           !remoteModificationChecksPaused,
           state.latestBackgroundGeneration <= state.lastExecutedGeneration {
            lifecycleTransitionState.lastExecutedGeneration = generation
            lifecycleTransitionState.drainTask = nil
            return nil
        }
        lifecycleTransitionState.lastExecutedGeneration = generation
        lifecycleTransitionState.lastExecutedIntent = nil
        return (generation, intent)
    }

    private func registerActiveForegroundResumeTask(
        _ task: Task<Void, Never>
    ) -> Bool {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        lifecycleTransitionState.activeForegroundResumeTask = task
        return lifecycleTransitionState.latestIntent == .background
    }

    private func clearActiveForegroundResumeTask() {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        lifecycleTransitionState.activeForegroundResumeTask = nil
    }

    private func beginDirectLifecycleIntent(
        _ intent: AppLifecycleIntent
    ) -> (generation: UInt64, foregroundTaskToCancel: Task<Void, Never>?) {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        lifecycleTransitionState.latestGeneration &+= 1
        let generation = lifecycleTransitionState.latestGeneration
        lifecycleTransitionState.latestIntent = intent
        if intent == .background {
            lifecycleTransitionState.latestBackgroundGeneration = generation
        }
        lifecycleTransitionState.lastExecutedGeneration = generation
        lifecycleTransitionState.lastExecutedIntent = nil
        let foregroundTaskToCancel = intent == .background
            ? lifecycleTransitionState.activeForegroundResumeTask
            : nil
        return (generation, foregroundTaskToCancel)
    }

    private func recordCompletedLifecycleIntent(
        _ intent: AppLifecycleIntent?,
        forGeneration generation: UInt64
    ) {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        guard lifecycleTransitionState.latestGeneration == generation else {
            return
        }
        lifecycleTransitionState.lastExecutedIntent = intent
    }

    private func recordCompletedForegroundLifecycleIntent(
        completedNormally: Bool,
        forGeneration generation: UInt64
    ) {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        if completedNormally,
           lifecycleTransitionState.latestIntent == .foreground,
           lifecycleTransitionState.latestBackgroundGeneration < generation {
            // Coalesce follow-up foreground notifications (e.g. willEnterForeground followed
            // immediately by didBecomeActive) that arrived while this recovery was running
            // without any intervening background transition.
            lifecycleTransitionState.lastExecutedIntent = .foreground
            lifecycleTransitionState.lastExecutedGeneration = lifecycleTransitionState.latestGeneration
        } else if !completedNormally
                    || lifecycleTransitionState.latestBackgroundGeneration >= generation
                    || lifecycleTransitionState.latestGeneration == generation {
            lifecycleTransitionState.lastExecutedIntent = nil
        }
    }

    @DownloadActor
    private func cancelInFlightWorkImmediatelyForBackgroundIntent() {
        guard currentLifecycleIntent() == .background else { return }
        _ = captureAndCancelBackgroundWork()
    }

    @DownloadActor
    private func captureAndCancelBackgroundWork() -> (
        work: [ProcessingTaskRecord], remoteChecks: [Task<RemoteModificationCheckResult, Never>]
    ) {
        remoteModificationChecksPaused = true
        remoteModificationGeneration &+= 1
        // Only lifecycle cancellation grants a retry. A user-cancelled check
        // may still be draining when the app enters the background.
        for (key, record) in deferredSilentUpdateTasks where !record.task.isCancelled {
            interruptedSilentUpdates.insert(key)
        }
        let work = Array(downloadTasks.values) + Array(processingTasks.values)
            + Array(checksumRecoveryTasks.values) + Array(deferredSilentUpdateTasks.values)
        let remoteChecks = remoteModificationTasks.values.map(\.task)
        work.forEach { $0.task.cancel() }
        remoteChecks.forEach { $0.cancel() }
        return (work, remoteChecks)
    }

    @DownloadActor
    private func drainAppLifecycleTransitions() async {
        while let next = takeNextLifecycleTransition() {
            switch next.intent {
            case .background:
                let completedNormally = await performBackgroundCancellation(
                    lifecycleGeneration: next.generation
                ) && currentLifecycleState() == (next.generation, .background)
                recordCompletedLifecycleIntent(
                    completedNormally ? .background : nil,
                    forGeneration: next.generation
                )
            case .foreground:
                let resumeTask = Task<Void, Never> { @DownloadActor [weak self] in
                    guard let self else { return }
                    await self.performForegroundRecovery(
                        lifecycleGeneration: next.generation
                    )
                }
                if registerActiveForegroundResumeTask(resumeTask) {
                    resumeTask.cancel()
                }
                await resumeTask.value
                clearActiveForegroundResumeTask()
                recordCompletedForegroundLifecycleIntent(
                    completedNormally: !resumeTask.isCancelled,
                    forGeneration: next.generation
                )
            }
        }
    }
}

struct DownloadRetryPolicy: Sendable {
    let maxAttempts: Int
    let initialDelaySeconds: Double
    let maxDelaySeconds: Double
    let jitterFraction: Double
    let maxServerRetryAfterSeconds: Double

    static var `default`: DownloadRetryPolicy {
        let env = ProcessInfo.processInfo.environment
        let attempts = max(1, Int(env["MANABI_DOWNLOAD_MAX_ATTEMPTS"] ?? "") ?? 3)
        let initialDelay = max(0.05, Double(env["MANABI_DOWNLOAD_INITIAL_RETRY_DELAY_SECONDS"] ?? "") ?? 0.7)
        let maxDelay = max(initialDelay, Double(env["MANABI_DOWNLOAD_MAX_RETRY_DELAY_SECONDS"] ?? "") ?? 6.0)
        let jitter = min(max(Double(env["MANABI_DOWNLOAD_RETRY_JITTER_FRACTION"] ?? "") ?? 0.35, 0), 1)
        let maxRetryAfter = max(
            maxDelay,
            Double(env["MANABI_DOWNLOAD_MAX_SERVER_RETRY_AFTER_SECONDS"] ?? "") ?? 120.0
        )
        return DownloadRetryPolicy(
            maxAttempts: attempts,
            initialDelaySeconds: initialDelay,
            maxDelaySeconds: maxDelay,
            jitterFraction: jitter,
            maxServerRetryAfterSeconds: maxRetryAfter
        )
    }
    func delayBeforeRetrySeconds(forAttempt attempt: Int) -> Double {
        guard attempt > 1 else { return 0 }
        let exponent = Double(max(0, attempt - 2))
        let baseDelay = min(maxDelaySeconds, initialDelaySeconds * pow(2.0, exponent))
        let jitterMagnitude = baseDelay * jitterFraction
        let lower = max(0, baseDelay - jitterMagnitude)
        let upper = baseDelay + jitterMagnitude
        return Double.random(in: lower...upper)
    }

    func retryDelaySeconds(forAttempt attempt: Int, error: Error) -> Double {
        let localDelay = delayBeforeRetrySeconds(forAttempt: attempt)
        let serverDelay = serverSuggestedRetryDelaySeconds(from: error)
            .map { min($0, maxServerRetryAfterSeconds) }
        return max(localDelay, serverDelay ?? 0)
    }
}

func serverSuggestedRetryDelaySeconds(from error: Error) -> Double? {
    guard let httpError = error as? URLResourceDownloadHTTPError,
          httpError.statusCode == 429 || httpError.statusCode == 503 else {
        return nil
    }
    guard let retryAfterSeconds = httpError.retryAfterSeconds, retryAfterSeconds > 0 else {
        return nil
    }
    return retryAfterSeconds
}

func isRetryableDownloadError(_ error: Error) -> Bool {
    if let urlError = error as? URLError {
        switch urlError.code {
        case .timedOut,
             .cannotParseResponse,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .resourceUnavailable,
             .notConnectedToInternet,
             .dataNotAllowed,
             .internationalRoamingOff,
             .callIsActive:
            return true
        default:
            return false
        }
    }

    if let posixError = error as? POSIXError {
        switch posixError.code {
        case .ENETDOWN,
             .ENETUNREACH,
             .ENETRESET,
             .ECONNABORTED,
             .ECONNRESET,
             .ECONNREFUSED,
             .ETIMEDOUT,
             .EHOSTUNREACH:
            return true
        default:
            return false
        }
    }

    if let httpError = error as? URLResourceDownloadHTTPError {
        return httpError.statusCode == 429 || (500...599).contains(httpError.statusCode)
    }

    return false
}

private extension FileManager {
    func removeItemIfPresent(at url: URL) throws {
        do {
            try removeItem(at: url)
        } catch {
            if isMissingFileError(error) {
                return
            }
            throw error
        }
    }
}

public extension DownloadController {
    @MainActor
    var failureMessages: [String]? {
        return failedDownloads.isEmpty ? nil : Array(failedDownloads).sorted(using: [KeyPathComparator(\.url.absoluteString)]).compactMap { $0.failureMessage }.removingDuplicates()
    }
    
    @DownloadActor
    func ensureDownloaded(
        _ downloads: Set<Downloadable>,
        deletingOrphansIn: [DownloadDirectory] = [],
        excludingFromDeletion: Set<Downloadable>? = nil,
        deferringSilentUpdateChecks: Bool = false
    ) async {
        let excluded = excludingFromDeletion ?? downloads
        for download in downloads {
            guard !Task.isCancelled, !isPausedForBackgrounding else { break }
            await ensureDownloaded(
                download: download,
                deletingOrphansIn: deletingOrphansIn,
                excludingFromDeletion: excluded,
                deferringSilentUpdateChecks: deferringSilentUpdateChecks
            )
        }
    }

    @DownloadActor
    func ensureDownloaded(
        _ downloads: [Downloadable],
        deletingOrphansIn: [DownloadDirectory] = [],
        excludingFromDeletion: Set<Downloadable>? = nil,
        deferringSilentUpdateChecks: Bool = false
    ) async {
        let excluded = excludingFromDeletion ?? Set(downloads)
        for download in downloads {
            guard !Task.isCancelled, !isPausedForBackgrounding else { break }
            let initiatedOrCompleted = await ensureDownloaded(
                download: download,
                deletingOrphansIn: deletingOrphansIn,
                excludingFromDeletion: excluded,
                shouldCheckForUpdates: download.shouldCheckForUpdates,
                deferringSilentUpdateChecks: deferringSilentUpdateChecks
            )
            guard !Task.isCancelled, !isPausedForBackgrounding else { break }
            if initiatedOrCompleted, download is ImportableDownloadable {
                _ = await joinCurrentWorkIfNeeded(
                    for: download.id, deferringSilentUpdateChecks: deferringSilentUpdateChecks
                )
            }
        }
    }
    
    @DownloadActor
    func deleteOrphanFiles(in locations: [DownloadDirectory], excluding: Set<Downloadable> = Set()) async throws {
        guard !locations.isEmpty else { return }
        try Task.checkCancellation()
        var retainedDownloads = await assuredDownloads.union(excluding)
        try Task.checkCancellation()

        // Direct downloads and standalone processors need not be in the
        // assurance list. Capture actual owners after the last actor hop and
        // keep this snapshot through the synchronous sweep, including owners
        // which have been cancelled but have not finished unwinding.
        let liveKeys = Set(downloadTasks.keys)
            .union(processingTasks.keys)
            .union(checksumRecoveryTasks.keys)
        let liveDownloads = liveKeys.compactMap { admittedDownloads[$0] }
        retainedDownloads.formUnion(liveDownloads)
        var saveFiles = Set(retainedDownloads.map(\.localDestination))
            .union(retainedDownloads.map(\.compressedFileURL))
            .union(retainedDownloads.map(\.checksumVerificationMarkerURL))
            .union(activeTransferStagingURLs)
            .union(liveDownloads.map(\.url).filter(\.isFileURL))
        for download in retainedDownloads {
            if let processingTaskID = processingTasks[download.id]?.id {
                saveFiles.insert(download.decompressionStagingURL(operationID: processingTaskID))
            }
        }
        try DownloadOrphanCleanup.removeOrphans(
            in: locations.map(\.directoryURL),
            preservingFiles: saveFiles,
            preservingDirectories: Set(retainedDownloads.flatMap(\.preservedLocalArtifactDirectories))
        )

        for download in retainedDownloads
            where download.localDestinationChecksum == nil
                && !FileManager.default.fileExists(atPath: download.localDestination.path) {
            try Task.checkCancellation()
            try? download.removeInstalledArtifactReceipt()
        }
    }

    @DownloadActor
    func delete(download: Downloadable) async throws -> Downloadable {
        switch await admit(download) {
        case .owner:
            break
        case .compatibleReplay(let owner):
            _ = try await delete(download: owner)
            await mirrorTerminalState(from: owner, to: download)
            return download
        case .rejected:
            return download
        }
        // Fence any delegate/retry completion that arrives after deletion.
        downloadAttemptIDs[download.id] = nil
        completionMetadataRetryDownloadIDs.remove(download.id)
        pendingInstalledArtifactReceipts[
            download.id
        ] = nil
        download.invalidateDownloadObservation()
        let downloadRecord = downloadTasks[download.id]
        let processingRecord = processingTasks[download.id]
        let recoveryRecord = checksumRecoveryTasks[download.id]
        let deferredRecord = deferredSilentUpdateTasks[download.id]
        let remoteChecks = remoteModificationTasks.values
            .filter { $0.key == download.id }.map(\.task)
        deferredRecord?.task.cancel()
        processingRecord?.task.cancel()
        recoveryRecord?.task.cancel()
        await cancelInProgressDownload(download)
        await deferredRecord?.task.value
        await downloadRecord?.task.value
        await processingRecord?.task.value
        await recoveryRecord?.task.value
        for check in remoteChecks { _ = await check.value }

        // Do not let cleanup from this deletion race a newer processor that
        // has taken ownership of the same logical download.
        let hasNewerDownloadTask = downloadTasks[download.id].map {
            $0.id != downloadRecord?.id
        } ?? false
        let hasNewerProcessingTask = processingTasks[download.id].map {
            $0.id != processingRecord?.id
        } ?? false
        let hasNewerRecoveryTask = checksumRecoveryTasks[download.id].map {
            $0.id != recoveryRecord?.id
        } ?? false
        let hasNewerDeferredTask = deferredSilentUpdateTasks[download.id].map {
            $0.id != deferredRecord?.id
        } ?? false
        if hasNewerDownloadTask || hasNewerProcessingTask || hasNewerRecoveryTask || hasNewerDeferredTask {
            return try await delete(download: download)
        }

        completionMetadataRetryDownloadIDs.remove(download.id)
        clearDownloadStatusObservers(forDownloadID: download.id)
        try removeAllLocalArtifacts(
            for: download,
            includingDestination: true,
            preservingActiveTransfers: false
        )
        await MainActor.run {
            assuredDownloads = assuredDownloads.filter { $0.id != download.id }
            finishedDownloads = finishedDownloads.filter { $0.id != download.id }
            failedDownloads = failedDownloads.filter { $0.id != download.id }
            activeDownloads = activeDownloads.filter { $0.id != download.id }
            download.isActive = false
            download.isFinishedProcessing = false
            download.isFinishedDownloading = false
            download.isUpdatingInstalledArtifact = false
            download.isFailed = false
            download.downloadProgress = .uninitiated
        }
        if admittedDownloads[download.id] === download {
            admittedDownloads[download.id] = nil
        }
        return download
    }

    /// Invalidates every local artifact and lifecycle flag for a download so
    /// a caller that rejected the installed bytes can request one clean,
    /// independently transferred replacement.
    @DownloadActor
    func invalidateLocalArtifacts(
        for download: Downloadable
    ) async throws {
        _ = try await delete(download: download)
    }
    
    @MainActor
    func isDownloaded(_ download: Downloadable) -> Bool {
        finishedDownloads.contains(download)
    }

    @MainActor
    func isDownloading(_ download: Downloadable) -> Bool {
        activeDownloads.contains(download)
    }

    @MainActor
    func isFailed(_ download: Downloadable) -> Bool {
        failedDownloads.contains(download)
    }

    @MainActor
    func downloadable(for operationKey: DownloadOperationKey) -> Downloadable? {
        finishedDownloads.first(where: { $0.id == operationKey })
            ?? activeDownloads.first(where: { $0.id == operationKey })
            ?? failedDownloads.first(where: { $0.id == operationKey })
            ?? assuredDownloads.first(where: { $0.id == operationKey })
    }

    /// Source-wide compatibility query. Prefer the descriptor/key overload
    /// when more than one destination may use the same source URL.
    @MainActor
    func isDownloaded(url: URL) -> Bool {
        return finishedDownloads.map { $0.url }.contains(url)
    }
    
    @MainActor
    func isDownloading(url: URL) -> Bool {
        return activeDownloads.map { $0.url }.contains(url)
    }
    
    @MainActor
    func isFailed(url: URL) -> Bool {
        return failedDownloads.map { $0.url }.contains(url)
    }
    
    @MainActor
    func downloadable(forURL url: URL) -> Downloadable? {
        return finishedDownloads.first(where: { $0.url == url }) ?? activeDownloads.first(where: { $0.url == url }) ?? failedDownloads.first(where: { $0.url == url }) ?? assuredDownloads.first(where: { $0.url == url })
    }
}

extension DownloadController {
    @DownloadActor
    private func admit(
        _ proposedDownload: Downloadable,
        registeringIfNeeded: Bool = true
    ) async -> DownloadAdmission {
        guard let admittedDownload = admittedDownloads[proposedDownload.id] else {
            if registeringIfNeeded {
                admittedDownloads[proposedDownload.id] = proposedDownload
            }
            return .owner(proposedDownload)
        }
        guard admittedDownload !== proposedDownload else {
            return .owner(admittedDownload)
        }
        guard admittedDownload.executionConfigurationSignature
                == proposedDownload.executionConfigurationSignature else {
            let error = DownloadOperationConfigurationConflictError(
                operationKey: proposedDownload.id,
                admittedConfiguration: admittedDownload.executionConfigurationSignature,
                proposedConfiguration: proposedDownload.executionConfigurationSignature
            )
            await markRejectedDownload(proposedDownload, error: error)
            return .rejected
        }
        return .compatibleReplay(owner: admittedDownload)
    }

    @DownloadActor
    private func markRejectedDownload(
        _ download: Downloadable,
        error: DownloadOperationConfigurationConflictError
    ) async {
        await MainActor.run {
            if let importable = download as? ImportableDownloadable {
                importable.lastImportError = error
                importable.importProgress = nil
                importable.importStatusText = "Download configuration conflict"
            }
            download.isFailed = true
            download.isActive = false
            download.isFinishedDownloading = false
            download.isFinishedProcessing = false
            download.isUpdatingInstalledArtifact = false
            download.downloadProgress = .completed(
                destinationLocation: nil,
                etag: nil,
                error: error
            )
        }
    }

    @DownloadActor
    private func currentWork(for key: DownloadOperationKey) -> ProcessingTaskRecord? {
        // A transfer owns its finish phase; recovery likewise owns its processor.
        // Prefer the enclosing producer so a join includes its entire lifetime.
        downloadTasks[key] ?? checksumRecoveryTasks[key] ?? processingTasks[key]
    }

    @DownloadActor
    private func joinCurrentWorkIfNeeded(
        for key: DownloadOperationKey,
        deferringSilentUpdateChecks: Bool = false
    ) async -> Bool {
        guard let work = currentWork(for: key) else { return false }
        if deferringSilentUpdateChecks && work.isSilentUpdate { return true }
        _ = await work.completion.wait()
        return true
    }

    @DownloadActor
    private func performCompatibleReplay(
        _ replay: Downloadable,
        owner: Downloadable,
        deferringSilentUpdateChecks: Bool = false,
        whenIdle: @escaping @DownloadActor @Sendable () async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        let work = currentWork(for: owner.id)
        let observation = await DownloadReplayObservation(owner: owner, replay: replay)
        if let work, !(deferringSilentUpdateChecks && work.isSilentUpdate) {
            _ = await work.completion.wait()
        } else if work == nil, !Task.isCancelled, admittedDownloads[owner.id] === owner {
            // Registration is not readiness. Dispatch the requested action with
            // its original options, and let its normal admission recheck work
            // which may have arrived during the main-actor observation hop.
            await whenIdle()
        }
        // A deferred check may be waiting for HEAD or already transferring.
        // Retain observation through that producer's terminal publication
        // without holding up startup or joining a subsequent transfer.
        if !Task.isCancelled,
           deferringSilentUpdateChecks,
           let silentWork = work ?? deferredSilentUpdateTasks[owner.id] ?? downloadTasks[owner.id],
           silentWork.isSilentUpdate {
            Task { @MainActor in
                _ = await silentWork.completion.wait()
                observation.stop(copyFinalState: true)
            }
            return
        }
        await observation.stop(copyFinalState: !Task.isCancelled)
    }

    @DownloadActor
    private func mirrorTerminalState(
        from owner: Downloadable,
        to replay: Downloadable
    ) async {
        await DownloadReplayObservation.copyState(from: owner, to: replay)
    }

    fileprivate struct LocalArtifactValidationSnapshot: Sendable {
        let receiptValidation: InstalledArtifactReceiptValidationResult?
        let isAdmissible: Bool
        let hasProcessableLocalArtifact: Bool
        let hasTransientReceiptError: Bool
    }

    @DownloadActor
    private func validatePendingReceipt(
        for download: Downloadable
    ) -> InstalledArtifactReceiptValidationResult? {
        guard let pendingReceipt = pendingInstalledArtifactReceipts[download.id] else {
            return nil
        }
        return download.validateInstalledArtifact(pendingReceipt.receipt)
    }

    @DownloadActor
    private func inspectLocalArtifact(
        for download: Downloadable
    ) -> LocalArtifactValidationSnapshot {
        let localDestinationExists = FileManager.default.fileExists(
            atPath: download.localDestination.path
        )
        let compressedArtifactExists = download.isCompressedDownload
            && FileManager.default.fileExists(atPath: download.compressedFileURL.path)

        if download.localDestinationChecksum != nil {
            let isAdmissible = localDestinationExists
                && download.hasVerifiedLocalDestinationChecksumMarker()
            var hasProcessable = localDestinationExists || compressedArtifactExists
            var hasTransientReceiptError = false
            if !hasProcessable, let pendingResult = validatePendingReceipt(for: download) {
                hasProcessable = pendingResult.isMatched
                hasTransientReceiptError = pendingResult.isTransientError
            }
            return LocalArtifactValidationSnapshot(
                receiptValidation: nil,
                isAdmissible: isAdmissible,
                hasProcessableLocalArtifact: hasProcessable,
                hasTransientReceiptError: hasTransientReceiptError
            )
        }

        let receiptValidation = download.installedArtifactReceiptValidationState()
        let isAdmissible = receiptValidation.isMatched
        var hasTransientReceiptError = receiptValidation.isTransientError
        var hasProcessable = localDestinationExists && receiptValidation.isMatched
        if !hasProcessable, let pendingResult = validatePendingReceipt(for: download) {
            if pendingResult.isMatched {
                hasProcessable = true
            } else if pendingResult.isTransientError {
                hasTransientReceiptError = true
            }
        }
        if !hasProcessable && !hasTransientReceiptError && compressedArtifactExists {
            hasProcessable = true
        }
        return LocalArtifactValidationSnapshot(
            receiptValidation: receiptValidation,
            isAdmissible: isAdmissible,
            hasProcessableLocalArtifact: hasProcessable,
            hasTransientReceiptError: hasTransientReceiptError
        )
    }

    @DownloadActor
    private func clearDownloadStatusObservers(forDownloadID downloadID: DownloadOperationKey) {
        guard let cancellables = downloadStatusCancellables.removeValue(forKey: downloadID) else {
            return
        }
        cancellables.forEach { $0.cancel() }
    }

    @DownloadActor
    private func resetDownloadStatusObservers(for download: Downloadable) {
        clearDownloadStatusObservers(forDownloadID: download.id)

        var perDownloadCancellables = Set<AnyCancellable>()
        download.$isActive.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if download.isActive
                    && !download.isFailed
                    && !download.isFinishedDownloading
                    && !download.isFinishedProcessing
                    && !download.isUpdatingInstalledArtifact {
                    if !self.activeDownloads.contains(download) {
                        self.activeDownloads.insert(download)
                    }
                } else if self.activeDownloads.contains(download) {
                    self.activeDownloads.remove(download)
                }
            }
        }.store(in: &perDownloadCancellables)
        download.$isFailed.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if download.isFailed {
                    if self.finishedDownloads.contains(download) {
                        self.finishedDownloads.remove(download)
                    }
                    if !self.failedDownloads.contains(download) {
                        self.failedDownloads.insert(download)
                    }
                    if self.activeDownloads.contains(download) {
                        self.activeDownloads.remove(download)
                    }
                } else if self.failedDownloads.contains(download) {
                    self.failedDownloads.remove(download)
                }
            }
        }.store(in: &perDownloadCancellables)
        download.$isFinishedDownloading.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self, weak download] _ in
            Task { @MainActor [weak self, weak download] in
                guard let self, let download else { return }

                if download.isFinishedDownloading && !download.isFailed {
                    if self.failedDownloads.contains(download) {
                        self.failedDownloads.remove(download)
                    }
                    if !self.finishedDownloads.contains(download) {
                        self.finishedDownloads.insert(download)
                    }
                    if self.activeDownloads.contains(download) {
                        self.activeDownloads.remove(download)
                    }
                    if !(download.isFromBackgroundAssetsDownloader ?? true) {
                        try? await self.cancelInProgressDownloads(
                            inDownloadExtension: true
                        )
                    }
                } else if !download.isUpdatingInstalledArtifact,
                          self.finishedDownloads.contains(download) {
                    self.finishedDownloads.remove(download)
                }
            }
        }.store(in: &perDownloadCancellables)
        download.$isFinishedProcessing.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPublishedDownloadState()
            }
        }.store(in: &perDownloadCancellables)
        download.$isUpdatingInstalledArtifact.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeDownloads.contains(download) {
                    self.refreshPublishedDownloadState()
                }
            }
        }.store(in: &perDownloadCancellables)

        downloadStatusCancellables[download.id] = perDownloadCancellables
    }

    @DownloadActor
    private func runSingleDownloadAttempt(
        _ download: Downloadable,
        isSilentUpdate: Bool = false
    ) async throws -> DownloadTransferResult {
        if let attemptExecutor {
            return try await attemptExecutor(download, session)
        }


        // Keep transferred bytes out of the installed location until the
        // processing owner has checked size/checksum and completed import.
        let transferDestination = download.isCompressedDownload
            ? download.compressedTransferStagingURL(operationID: UUID())
            : download.uncompressedTransferStagingURL(operationID: UUID())
        activeTransferStagingURLs.insert(transferDestination)
        try? FileManager.default.removeItemIfPresent(at: transferDestination)
        let task = await download.download(
            session: session,
            destination: transferDestination,
            isSilentUpdate: isSilentUpdate
        )
        do {
            return try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    let waiter = DownloadAttemptTerminalWaiter(
                        url: download.url,
                        lastModified: { task.responseLastModified },
                        finalResponseURL: { task.finalResponseURL },
                        continuation: continuation
                    )
                    waiter.subscribe(to: task.publisher)
                    task.resume()
                    if Task.isCancelled {
                        task.cancel()
                    }
                }
            }, onCancel: {
                task.cancel()
            })
        } catch {
            activeTransferStagingURLs.remove(transferDestination)
            try? FileManager.default.removeItemIfPresent(at: transferDestination)
            throw error
        }
    }

    @MainActor
    public func ensureDownloaded(
        download: Downloadable,
        deletingOrphansIn: [DownloadDirectory] = [],
        excludingFromDeletion: Set<Downloadable> = Set(),
        deferringSilentUpdateChecks: Bool = false
    ) async {
        _ = await ensureDownloaded(
            download: download,
            deletingOrphansIn: deletingOrphansIn,
            excludingFromDeletion: excludingFromDeletion,
            shouldCheckForUpdates: download.shouldCheckForUpdates,
            deferringSilentUpdateChecks: deferringSilentUpdateChecks
        )
    }

    @MainActor
    @discardableResult
    private func ensureDownloaded(
        download: Downloadable,
        deletingOrphansIn: [DownloadDirectory],
        excludingFromDeletion: Set<Downloadable>,
        shouldCheckForUpdates: Bool,
        deferringSilentUpdateChecks: Bool = false
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if await isPausedForBackgrounding { return false }
        await download.waitForDownloadMetadata()
        guard !Task.isCancelled else { return false }
        if await isPausedForBackgrounding { return false }
        switch await admit(download) {
        case .owner:
            break
        case .compatibleReplay(let owner):
            await performCompatibleReplay(
                download, owner: owner, deferringSilentUpdateChecks: deferringSilentUpdateChecks
            ) {
                _ = await self.ensureDownloaded(
                    download: owner,
                    deletingOrphansIn: deletingOrphansIn,
                    excludingFromDeletion: excludingFromDeletion,
                    shouldCheckForUpdates: shouldCheckForUpdates,
                    deferringSilentUpdateChecks: deferringSilentUpdateChecks
                )
            }
            return download.isActive
                || download.isFinishedDownloading
                || download.isFinishedProcessing
                || download.isFailed
        case .rejected:
            return false
        }
        if await joinCurrentWorkIfNeeded(
            for: download.id, deferringSilentUpdateChecks: deferringSilentUpdateChecks
        ) { return true }
        guard !Task.isCancelled else { return false }
        var cachedArtifactSnapshot: LocalArtifactValidationSnapshot?
        if assuredDownloads.contains(download) && !failedDownloads.contains(download) {
            let importable = download as? ImportableDownloadable
            let importIsComplete = await importable?.isImported() ?? true
            let importedWithoutRetainedSource = importIsComplete
                && importable?.deleteAfterImport == true
            // A prior assurance is not proof that installed bytes or derived
            // import state survived. Both must be ready for this fast path.
            if download.isFinishedProcessing && importedWithoutRetainedSource {
                return true
            }
            if download.isFinishedProcessing && importIsComplete {
                let snapshot = await inspectLocalArtifact(for: download)
                guard !Task.isCancelled else { return false }
                if snapshot.isAdmissible {
                    return true
                }
                if deletingOrphansIn.isEmpty {
                    cachedArtifactSnapshot = snapshot
                }
            }
        }
        assuredDownloads.insert(download)
        do {
            try await deleteOrphanFiles(in: deletingOrphansIn, excluding: excludingFromDeletion)
        } catch { }
        guard !Task.isCancelled else { return false }
        if await isPausedForBackgrounding { return false }

        let isImported = await (download as? ImportableDownloadable)?.isImported() ?? false
        let importedWithoutRetainedSource = isImported
            && (download as? ImportableDownloadable)?.deleteAfterImport == true
        let artifactSnapshot: LocalArtifactValidationSnapshot?
        if importedWithoutRetainedSource {
            artifactSnapshot = nil
        } else if let cachedArtifactSnapshot {
            artifactSnapshot = cachedArtifactSnapshot
        } else {
            artifactSnapshot = await inspectLocalArtifact(for: download)
        }
        let hasProcessableLocalArtifact = artifactSnapshot?.hasProcessableLocalArtifact ?? false
        if hasProcessableLocalArtifact || importedWithoutRetainedSource {
            if importedWithoutRetainedSource {
                do {
                    try await markDownloadAsProcessed(download)
                } catch {
                    await markDownloadCancelled(download, error: error)
                    return true
                }
            } else {
                // Validate/process an already-installed artifact before
                // checking the remote version, but keep its validators
                // anchored to the version that is actually installed.
                await finishDownload(
                    download,
                    recordSuccessfulDownload: false
                )
            }
            guard !Task.isCancelled else { return false }
            if await isPausedForBackgrounding { return false }
            guard !download.isFailed, download.isFinishedProcessing else {
                return download.isFailed || download.isFinishedProcessing
            }
            // A checksum-pinned artifact whose local SHA-1 is already verified is
            // immutable for this descriptor; remote ETag/Last-Modified HEAD checks
            // cannot legally install different bytes and would only trigger spurious
            // redownloads when metadata is missing or server mtimes shift.
            let isPinnedAndVerified = download.localDestinationChecksum != nil
                && (importedWithoutRetainedSource || download.hasVerifiedLocalDestinationChecksumMarker())
            if shouldCheckForUpdates, !isPinnedAndVerified, updateCheckIsDue(for: download) {
                let runSilently = download.updatesSilentlyWhenInstalled
                    && hasProcessableLocalArtifact
                    && !importedWithoutRetainedSource
                    && download.isFinishedProcessing
                if deferringSilentUpdateChecks && runSilently {
                    await scheduleDeferredSilentUpdateCheck(for: download)
                    return true
                }
                await performRemoteUpdateCheckAndUpdate(
                    for: download,
                    runSilently: runSilently
                )
            }
            return true
        } else if artifactSnapshot?.hasTransientReceiptError == true {
            // The artifact has a durable receipt but could not be read transiently
            // (e.g. iOS Data Protection while locked or task cancellation). Keep it
            // assured and defer recovery until the file is readable again instead of
            // forcing a spurious redownload.
            return false
        } else {
            guard !Task.isCancelled else { return false }
            if await isPausedForBackgrounding { return false }
            await self.download(download, updatesRemoteModifiedAt: true)
            return true
        }
    }
    
    @DownloadActor
    public func download(
        _ download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        updatesRemoteModifiedAt: Bool = false
    ) async {
        await performManagedDownload(
            download,
            etag: etag,
            remoteModifiedAt: remoteModifiedAt,
            updatesRemoteModifiedAt: updatesRemoteModifiedAt,
            isSilentUpdate: false
        )
    }

    @DownloadActor
    private func performManagedDownload(
        _ download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        updatesRemoteModifiedAt: Bool = false,
        isSilentUpdate: Bool
    ) async {
        guard !Task.isCancelled, !isPausedForBackgrounding else { return }
        switch await admit(download) {
        case .owner:
            break
        case .compatibleReplay(let owner):
            await performCompatibleReplay(download, owner: owner) {
                await self.performManagedDownload(
                    owner,
                    etag: etag,
                    remoteModifiedAt: remoteModifiedAt,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                    isSilentUpdate: isSilentUpdate
                )
            }
            return
        case .rejected:
            return
        }
        if let existing = downloadTasks[download.id] {
            _ = await existing.completion.wait()
            return
        }
        if !isSilentUpdate {
            interruptedSilentUpdates.remove(download.id)
            deferredSilentUpdateTasks.removeValue(forKey: download.id)?.task.cancel()
        }
        guard !Task.isCancelled,
              !isPausedForBackgrounding,
              downloadAttemptIDs[download.id] == nil else { return }
        let previousProcessingTask = processingTasks[download.id]?.task
        let previousRecoveryTask = checksumRecoveryTasks[download.id]?.task
        let downloadAttemptID = UUID()
        let completion = DownloadWorkCompletion()
        downloadAttemptIDs[download.id] = downloadAttemptID
        // URLSession has no task during retry backoff. Retain the logical
        // operation so scoped cancellation owns transfer, backoff and import.
        let task = Task { @DownloadActor [self] in
            defer {
                if downloadAttemptIDs[download.id] == downloadAttemptID {
                    downloadAttemptIDs[download.id] = nil
                }
                if downloadTasks[download.id]?.id == downloadAttemptID {
                    downloadTasks[download.id] = nil
                }
                completion.finish()
            }
            // Reserve this operation before waiting so standalone finish cannot
            // start processing the old destination during the replacement GET.
            await previousRecoveryTask?.value
            await previousProcessingTask?.value
            guard !Task.isCancelled,
                  !isPausedForBackgrounding,
                  downloadAttemptIDs[download.id] == downloadAttemptID else { return }
            if let transferResult = await performDownload(
                download,
                etag: etag,
                remoteModifiedAt: remoteModifiedAt,
                downloadAttemptID: downloadAttemptID,
                isSilentUpdate: isSilentUpdate
            ) {
                if Task.isCancelled
                    || isPausedForBackgrounding
                    || downloadAttemptIDs[download.id] != downloadAttemptID {
                    discardTransferredCandidate(transferResult, for: download)
                    if downloadAttemptIDs[download.id] == downloadAttemptID {
                        if isSilentUpdate {
                            await restoreInstalledStateAfterSilentUpdateFailure(download)
                        } else {
                            await markDownloadCancelled(download)
                        }
                    }
                    return
                }
                await finishDownloadedFile(
                    download,
                    etag: transferResult.etag,
                    remoteModifiedAt: transferResult.lastModified,
                    finalResponseURL: transferResult.finalResponseURL,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                    transferredFileURL: transferResult.destinationLocation,
                    expectedDownloadAttemptID: downloadAttemptID,
                    isSilentUpdate: isSilentUpdate
                )
            }
        }
        downloadTasks[download.id] = ProcessingTaskRecord(
            id: downloadAttemptID, task: task, completion: completion, isSilentUpdate: isSilentUpdate
        )

        await withTaskCancellationHandler(operation: {
            await task.value
        }, onCancel: {
            task.cancel()
        })    }

    @DownloadActor
    private func performDownload(
        _ download: Downloadable,
        etag: String?,
        remoteModifiedAt: Date?,
        downloadAttemptID: UUID,
        isSilentUpdate: Bool = false
    ) async -> DownloadTransferResult? {
        await MainActor.run { [weak self] in
            if isSilentUpdate {
                var setsChanged = false
                if let self {
                    if self.failedDownloads.contains(download) {
                        self.failedDownloads.remove(download)
                        setsChanged = true
                    }
                    if self.activeDownloads.contains(download) {
                        self.activeDownloads.remove(download)
                        setsChanged = true
                    }
                    if !self.finishedDownloads.contains(download) {
                        self.finishedDownloads.insert(download)
                        setsChanged = true
                    }
                }
                if !download.isUpdatingInstalledArtifact { download.isUpdatingInstalledArtifact = true }
                if !download.isFinishedProcessing { download.isFinishedProcessing = true }
                if !download.isFinishedDownloading { download.isFinishedDownloading = true }
                if download.isFailed { download.isFailed = false }
                if !download.isActive { download.isActive = true }
                download.downloadProgress = .waitingForResponse
                if setsChanged {
                    self?.refreshPublishedDownloadState()
                }
            } else {
                // Allow a fresh import attempt after a previous failure.
                if download.isUpdatingInstalledArtifact { download.isUpdatingInstalledArtifact = false }
                download.isFinishedProcessing = false
                download.isFinishedDownloading = false
                download.isFailed = false
            }
        }
        if let importable = download as? ImportableDownloadable {
            await { @MainActor in
                importable.lastImportError = nil
                importable.importStatusText = nil
            }()
        }
        resetDownloadStatusObservers(for: download)
        
        if download.url.isFileURL {
            await { @MainActor in
                if !download.isActive { download.isActive = true }
                if download.isFailed { download.isFailed = false }
            }()
            do {
                try Task.checkCancellation()
                guard downloadAttemptIDs[download.id] == downloadAttemptID else {
                    throw CancellationError()
                }
                if download.url == download.localDestination {
                    guard FileManager.default.fileExists(atPath: download.localDestination.path) else {
                        throw NSError(domain: "DownloadController", code: 404, userInfo: [
                            NSLocalizedDescriptionKey: "Local file missing for import at \(download.localDestination.path)"
                        ])
                    }
                    return DownloadTransferResult(
                        destinationLocation: download.localDestination,
                        etag: etag,
                        lastModified: remoteModifiedAt,
                        finalResponseURL: download.url
                    )
                }
                try FileManager.default.createDirectory(
                    at: download.localDestination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let transferDestination = download.isCompressedDownload
                    ? download.compressedTransferStagingURL(operationID: UUID())
                    : download.uncompressedTransferStagingURL(operationID: UUID())
                activeTransferStagingURLs.insert(transferDestination)
                try FileManager.default.removeItemIfPresent(at: transferDestination)
                do {
                    try FileManager.default.copyItem(
                        at: download.url,
                        to: transferDestination
                    )
                } catch {
                    activeTransferStagingURLs.remove(transferDestination)
                    try? FileManager.default.removeItemIfPresent(
                        at: transferDestination
                    )
                    throw error
                }
                return DownloadTransferResult(
                    destinationLocation: transferDestination,
                    etag: etag,
                    lastModified: remoteModifiedAt,
                    finalResponseURL: download.url
                )
            } catch {
                if isSilentUpdate {
                    await restoreInstalledStateAfterSilentUpdateFailure(download)
                } else {
                    await MainActor.run { [weak self] in
                        self?.finishedDownloads.remove(download)
                        self?.failedDownloads.insert(download)
                        self?.activeDownloads.remove(download)
                        download.isFailed = true
                        download.isActive = false
                        download.isFinishedDownloading = false
                        download.isFinishedProcessing = false
                        download.isUpdatingInstalledArtifact = false
                        download.downloadProgress = .completed(
                            destinationLocation: nil,
                            etag: nil,
                            error: error
                        )
                    }
                    clearDownloadStatusObservers(forDownloadID: download.id)
                }
                return nil
            }
        }

        let allTasks = await session.allTasks
        if allTasks.first(where: {
            $0.taskDescription == download.id.taskDescription
                && ($0.state == .running || $0.state == .suspended)
        }) != nil {
            // Active task exists.
            if isSilentUpdate {
                await restoreInstalledStateAfterSilentUpdateFailure(download)
            }
            return nil
        }

        download.isFromBackgroundAssetsDownloader = false
        let retryPolicy = retryPolicyProvider()
        var attempt = 1
        var terminalAttemptError: Error?
        var transferResult: DownloadTransferResult?
        while true {
            if Task.isCancelled || downloadAttemptIDs[download.id] != downloadAttemptID {
                terminalAttemptError = CancellationError()
                break
            }

            do {
                transferResult = try await runSingleDownloadAttempt(
                    download,
                    isSilentUpdate: isSilentUpdate
                )
                break
            } catch {
                let shouldRetry = !Task.isCancelled
                    && downloadAttemptIDs[download.id] == downloadAttemptID
                    && attempt < retryPolicy.maxAttempts
                    && isRetryableDownloadError(error)
                guard shouldRetry else {
                    terminalAttemptError = error
                    break
                }

                download.invalidateDownloadObservation()

                let delaySeconds = retryPolicy.retryDelaySeconds(
                    forAttempt: attempt + 1,
                    error: error
                )
                let nanoseconds = UInt64(delaySeconds * 1_000_000_000)
                do {
                    try await retrySleeper(nanoseconds)
                    try Task.checkCancellation()
                } catch {
                    terminalAttemptError = CancellationError()
                    break
                }
                guard downloadAttemptIDs[download.id] == downloadAttemptID else {
                    terminalAttemptError = CancellationError()
                    break
                }

                await { @MainActor in
                    if isSilentUpdate {
                        if download.isFailed { download.isFailed = false }
                        if !download.isActive { download.isActive = true }
                        if !download.isFinishedDownloading { download.isFinishedDownloading = true }
                        if !download.isFinishedProcessing { download.isFinishedProcessing = true }
                        if !download.isUpdatingInstalledArtifact { download.isUpdatingInstalledArtifact = true }
                        download.downloadProgress = .waitingForResponse
                    } else {
                        download.isFailed = false
                        download.isActive = false
                        download.isFinishedDownloading = false
                        download.downloadProgress = .uninitiated
                    }
                }()
                attempt += 1
            }
        }

        guard downloadAttemptIDs[download.id] == downloadAttemptID else {
            if let transferResult,
               transferResult.destinationLocation != download.localDestination {
                activeTransferStagingURLs.remove(
                    transferResult.destinationLocation
                )
                try? FileManager.default.removeItemIfPresent(
                    at: transferResult.destinationLocation
                )
            }
            return nil
        }
        download.invalidateDownloadObservation()

        if let terminalAttemptError {
            if isSilentUpdate {
                try? removeAllLocalArtifacts(
                    for: download,
                    includingDestination: false
                )
                await restoreInstalledStateAfterSilentUpdateFailure(download)
                return nil
            }
            if terminalAttemptError is CancellationError
                || (terminalAttemptError as? URLError)?.code == .cancelled {
                try? removeAllLocalArtifacts(
                    for: download,
                    includingDestination: false
                )
            }
            await MainActor.run { [weak self] in
                self?.finishedDownloads.remove(download)
                self?.failedDownloads.insert(download)
                self?.activeDownloads.remove(download)
                download.isFailed = true
                download.isActive = false
                download.isFinishedDownloading = false
                download.isFinishedProcessing = false
                download.isUpdatingInstalledArtifact = false
                download.downloadProgress = .completed(
                    destinationLocation: nil,
                    etag: nil,
                    error: terminalAttemptError
                )
            }
            clearDownloadStatusObservers(forDownloadID: download.id)
            return nil
        } else {
            // Keep transfer completion internal until validation/import and
            // installation finish. Publishing an intermediate success would
            // require an actor hop after the ownership check, allowing delete
            // to invalidate the attempt before stale UI state is written.
            return transferResult
        }
    }
    
    @MainActor
    public func cancelInProgressDownload(_ download: Downloadable) async {
        await cancelExactDownload(download) { [session] in await session.allTasks }
    }

    @DownloadActor
    func cancelExactDownload(
        _ download: Downloadable,
        sessionTasks: @Sendable () async -> [URLSessionTask]
    ) async {
        let key = download.id
        let owner = admittedDownloads[key]
        switch await admit(download, registeringIfNeeded: false) {
        case .owner, .compatibleReplay:
            break
        case .rejected:
            return
        }
        guard admittedDownloads[key] === owner else { return }

        // An owned producer cancels its native transfer through its existing
        // cancellation handler. Retire it before any session enumeration can
        // suspend and let another producer take the same operation key.
        let hasOwnedWork = currentWork(for: key) != nil
        cancelOwnedDownloadWork(matching: key)
        if hasOwnedWork { return }

        // Retain cancellation of matching session tasks with no logical owner.
        // A successor established during enumeration owns its own transport.
        let tasks = await sessionTasks()
        guard admittedDownloads[key] === owner, currentWork(for: key) == nil else { return }
        for task in tasks where task.taskDescription == key.taskDescription {
            task.cancel()
        }
    }

    /// Cancels every operation whose canonical source URL matches `sourceURL`,
    /// regardless of destination. Prefer exact descriptor cancellation.
    @MainActor
    public func cancelInProgressDownloads(matchingSourceURL sourceURL: URL) async {
        let standardizedSourceURL = DownloadOperationKey.standardizedSourceURL(sourceURL)
        await cancelOwnedDownloadWork(matchingSourceURL: standardizedSourceURL)
        await cancelUnownedSessionTasks { task in
            task.taskDescription == standardizedSourceURL.absoluteString
                || DownloadOperationKey(
                    taskDescription: task.taskDescription ?? ""
                )?.sourceURL == standardizedSourceURL
        }
    }

    @MainActor
    public func cancelAllInProgressDownloads() async {
        await cancelOwnedDownloadWork()
        await cancelUnownedSessionTasks { _ in true }
    }

    @DownloadActor
    private func cancelUnownedSessionTasks(
        matching predicate: @Sendable (URLSessionTask) -> Bool
    ) async {
        let tasks = await session.allTasks
        for task in tasks where predicate(task) {
            if let taskDescription = task.taskDescription,
               let key = DownloadOperationKey(taskDescription: taskDescription),
               currentWork(for: key) != nil {
                continue
            }
            task.cancel()
        }
    }

    @DownloadActor
    private func cancelOwnedDownloadWork(
        matching operationKey: DownloadOperationKey? = nil,
        matchingKeys operationKeys: Set<DownloadOperationKey>? = nil,
        matchingSourceURL sourceURL: URL? = nil
    ) {
        let matches: (DownloadOperationKey) -> Bool = { key in
            (operationKey == nil || key == operationKey)
                && (operationKeys == nil || operationKeys?.contains(key) == true)
                && (sourceURL == nil || key.sourceURL == sourceURL)
        }
        interruptedSilentUpdates = interruptedSilentUpdates.filter { !matches($0) }
        let records = downloadTasks.filter { matches($0.key) }
            .map(\.value)
            + processingTasks.filter { matches($0.key) }.map(\.value)
            + checksumRecoveryTasks.filter { matches($0.key) }.map(\.value)
            + deferredSilentUpdateTasks.filter { matches($0.key) }.map(\.value)
        records.forEach { $0.task.cancel() }
        remoteModificationTasks.values.filter { matches($0.key) }
            .forEach { $0.task.cancel() }
        // Each owner removes only its candidates and publishes its terminal
        // cancellation. Ownership remains until it drains. Cancellation itself
        // must not await an importer that may have requested this cancellation.
        // Deletion separately awaits the owners before removing artifacts.
    }
    
    @MainActor
    func cancelInProgressDownloads(inApp: Bool = false, inDownloadExtension: Bool = false) async throws {
        if inApp {
            let assuredDownloadIDs = Set(assuredDownloads.map(\.id))
            await cancelOwnedDownloadWork(matchingKeys: assuredDownloadIDs)
            await cancelUnownedSessionTasks { task in
                guard let taskDescription = task.taskDescription,
                      let key = DownloadOperationKey(taskDescription: taskDescription)
                else { return false }
                return assuredDownloadIDs.contains(key)
            }
        }
        if inDownloadExtension {
            if Bundle.main.object(forInfoDictionaryKey: "BAInitialDownloadRestrictions") != nil {
                if #available(iOS 16.1, macOS 13, *) {
                    for download in try await BADownloadManager.shared.currentDownloads {
                        try BADownloadManager.shared.cancel(download)
                    }
                }
            }
        }
    }

    @DownloadActor
    func cancelLongRunningWorkForBackgrounding() async {
        let direct = beginDirectLifecycleIntent(.background)
        direct.foregroundTaskToCancel?.cancel()
        _ = await performBackgroundCancellation(lifecycleGeneration: nil)
        let completedNormally = currentLifecycleState() == (direct.generation, .background)
        recordCompletedLifecycleIntent(
            completedNormally ? .background : nil,
            forGeneration: direct.generation
        )
    }

    @DownloadActor
    private func performBackgroundCancellation(
        lifecycleGeneration: UInt64?
    ) async -> Bool {
        if lifecycleGeneration != nil, currentLifecycleIntent() != .background {
            return false
        }
        // Capture before the first actor hop: registry cleanup or foreground
        // replacement must not change which producers this drain joins.
        let (work, remoteChecks) = captureAndCancelBackgroundWork()
#if DEBUG
        await backgroundDrainDidCaptureWork?()
#endif
        // These owners propagate cancellation to their own HEAD/native transfer
        // tasks. A later session or registry sweep could cancel work admitted by
        // foregrounding while this drain is suspended. Join only captured owners.
        for record in work { await record.task.value }
        for check in remoteChecks { _ = await check.value }
        return true
    }

    @DownloadActor
    func resumeRecoverableDownloadsAfterForegrounding() async {
        let direct = beginDirectLifecycleIntent(.foreground)
        await performForegroundRecovery(lifecycleGeneration: direct.generation)
        recordCompletedForegroundLifecycleIntent(
            completedNormally: !Task.isCancelled,
            forGeneration: direct.generation
        )
    }

    @DownloadActor
    private func performForegroundRecovery(
        lifecycleGeneration: UInt64?
    ) async {
        guard !Task.isCancelled else { return }
        if lifecycleGeneration != nil, currentLifecycleIntent() == .background {
            return
        }
        remoteModificationChecksPaused = false
        let downloads = await MainActor.run { Array(assuredDownloads) }
        for download in downloads {
            guard !Task.isCancelled, !isPausedForBackgrounding else { return }
            let state = await MainActor.run {
                (
                    isFailed: download.isFailed,
                    isActive: download.isActive,
                    isFinishedDownloading: download.isFinishedDownloading,
                    isFinishedProcessing: download.isFinishedProcessing
                )
            }
            guard !Task.isCancelled, !isPausedForBackgrounding else { return }
            let hasRecoverableFile = await download.existsLocally()
            let artifactSnapshot = inspectLocalArtifact(for: download)
            let hasProcessableLocalArtifact = artifactSnapshot.hasProcessableLocalArtifact
            let isImported = await (download as? ImportableDownloadable)?.isImported() ?? false
            guard !Task.isCancelled, !isPausedForBackgrounding else { return }
            let importedWithoutRetainedSource = isImported
                && (download as? ImportableDownloadable)?.deleteAfterImport == true

            if state.isFinishedProcessing {
                if completionMetadataRetryDownloadIDs.contains(download.id),
                   hasProcessableLocalArtifact || importedWithoutRetainedSource {
                    await finishDownload(
                        download,
                        recordSuccessfulDownload: false
                    )
                    continue
                }
                if !state.isFailed,
                   ((hasRecoverableFile && artifactSnapshot.isAdmissible)
                    || importedWithoutRetainedSource) {
                    if interruptedSilentUpdates.contains(download.id), !importedWithoutRetainedSource {
                        await resumeInterruptedSilentUpdate(for: download)
                    }
                    continue
                }
                if importedWithoutRetainedSource {
                    do {
                        try await markDownloadAsProcessed(download)
                    } catch {
                        if !Task.isCancelled && !isPausedForBackgrounding {
                            await markDownloadCancelled(download, error: error)
                        }
                    }
                } else if hasProcessableLocalArtifact {
                    await finishDownload(
                        download,
                        recordSuccessfulDownload: false
                    )
                } else if artifactSnapshot.hasTransientReceiptError {
                    continue
                } else {
                    await self.download(download, updatesRemoteModifiedAt: true)
                }
                continue
            }

            guard hasRecoverableFile || importedWithoutRetainedSource || state.isFailed || state.isActive || state.isFinishedDownloading else {
                continue
            }

            if importedWithoutRetainedSource {
                do {
                    try await markDownloadAsProcessed(download)
                } catch {
                    if !Task.isCancelled && !isPausedForBackgrounding {
                        await markDownloadCancelled(download, error: error)
                    }
                }
            } else if hasProcessableLocalArtifact {
                await finishDownload(
                    download,
                    recordSuccessfulDownload: false
                )
            } else if artifactSnapshot.hasTransientReceiptError {
                continue
            } else {
                await self.download(download, updatesRemoteModifiedAt: true)
            }
        }
    }

    @DownloadActor
    private func clearProcessingTask(
        forDownloadID downloadID: DownloadOperationKey,
        processingTaskID: UUID
    ) {
        guard processingTasks[downloadID]?.id == processingTaskID else { return }
        processingTasks[downloadID] = nil
    }

    @DownloadActor
    private func clearChecksumRecoveryTask(
        forDownloadID downloadID: DownloadOperationKey,
        taskID: UUID
    ) {
        guard checksumRecoveryTasks[downloadID]?.id == taskID else { return }
        checksumRecoveryTasks[downloadID] = nil
        checksumRecoveriesReadyForProcessing.remove(downloadID)
        checksumRedownloadAttempted.remove(downloadID)
    }

    @MainActor
    private func updateCheckIsDue(for download: Downloadable) -> Bool {
        guard let lastCheck = download.lastCheckedETagAt else { return true }
        return lastCheck.distance(to: Date()) > 2 * 60 * 60
    }

    @DownloadActor
    private func resumeInterruptedSilentUpdate(for download: Downloadable) async {
        // A direct foreground transition can overlap the previous drain.
        if let previous = deferredSilentUpdateTasks[download.id], previous.task.isCancelled {
            await previous.task.value
        }
        let due = await MainActor.run {
            download.shouldCheckForUpdates && download.isFinishedProcessing
                && !download.isFailed && updateCheckIsDue(for: download)
        }
        guard !Task.isCancelled, !isPausedForBackgrounding,
              admittedDownloads[download.id] === download,
              interruptedSilentUpdates.contains(download.id) else { return }
        guard due else {
            interruptedSilentUpdates.remove(download.id)
            return
        }
        scheduleDeferredSilentUpdateCheck(for: download)
    }

    @DownloadActor
    private func clearDeferredSilentUpdateTask(
        forDownloadID downloadID: DownloadOperationKey,
        taskID: UUID
    ) {
        guard deferredSilentUpdateTasks[downloadID]?.id == taskID else { return }
        // A producer can observe background intent and retire before the
        // cancellation drain gets its turn on DownloadActor.
        if !Task.isCancelled && isPausedForBackgrounding {
            interruptedSilentUpdates.insert(downloadID)
        }
        deferredSilentUpdateTasks[downloadID] = nil
    }

    @DownloadActor
    private func scheduleDeferredSilentUpdateCheck(for download: Downloadable) {
        guard !Task.isCancelled else { return }
        guard !isPausedForBackgrounding else {
            interruptedSilentUpdates.insert(download.id)
            return
        }
        if deferredSilentUpdateTasks[download.id] != nil
            || downloadTasks[download.id] != nil
            || processingTasks[download.id] != nil
            || checksumRecoveryTasks[download.id] != nil {
            return
        }
        interruptedSilentUpdates.remove(download.id)
        let taskID = UUID()
        let completion = DownloadWorkCompletion()
        let task = Task(priority: .utility) { @DownloadActor [weak self] in
            defer {
                self?.clearDeferredSilentUpdateTask(
                    forDownloadID: download.id,
                    taskID: taskID
                )
                completion.finish()
            }
            guard let self else { return }
#if DEBUG
            self.deferredCheckWillStart?()
#endif
            guard !Task.isCancelled, !self.isPausedForBackgrounding else { return }
            await self.performRemoteUpdateCheckAndUpdate(
                for: download,
                runSilently: true,
                expectedDeferredTaskID: taskID
            )
        }
        deferredSilentUpdateTasks[download.id] = ProcessingTaskRecord(
            id: taskID,
            task: task,
            completion: completion,
            isSilentUpdate: true
        )
    }

    @DownloadActor
    private func performRemoteUpdateCheckAndUpdate(
        for download: Downloadable,
        runSilently: Bool,
        expectedDeferredTaskID: UUID? = nil
    ) async {
        guard !Task.isCancelled, !isPausedForBackgrounding else { return }
        if let expectedDeferredTaskID,
           deferredSilentUpdateTasks[download.id]?.id != expectedDeferredTaskID {
            return
        }
        switch await checkRemoteModification(for: download) {
        case let .available(modified, modifiedAt, etag):
            guard !Task.isCancelled, !isPausedForBackgrounding else { return }
            if let expectedDeferredTaskID {
                guard deferredSilentUpdateTasks[download.id]?.id == expectedDeferredTaskID,
                      downloadTasks[download.id] == nil,
                      processingTasks[download.id] == nil,
                      checksumRecoveryTasks[download.id] == nil else {
                    return
                }
            }
            if !modified {
                await MainActor.run {
                    download.lastCheckedETagAt = Date()
                    // These values describe the installed artifact only
                    // when the server says that artifact is still current.
                    // For an update, finishDownloadBody records success;
                    // persisting the remote validators before replacement
                    // succeeds would suppress retry after a failed update.
                    if let modifiedAt {
                        download.lastModifiedAt = modifiedAt
                    }
                    if let etag {
                        download.lastDownloadedETag = etag
                    }
                }
            }
            if modified {
                guard !Task.isCancelled, !isPausedForBackgrounding else { return }
                let canRunSilently: Bool
                if runSilently {
                    canRunSilently = await MainActor.run {
                        download.isFinishedProcessing && !download.isFailed
                    }
                } else {
                    canRunSilently = false
                }
                if expectedDeferredTaskID != nil, !canRunSilently {
                    return
                }
                await self.performManagedDownload(
                    download,
                    updatesRemoteModifiedAt: true,
                    isSilentUpdate: canRunSilently
                )
            }
        case .unavailable:
            break
        }
    }

    @DownloadActor
    private func markDownloadCancelled(_ download: Downloadable, error: Error = CancellationError()) async {
        await MainActor.run { [weak self] in
            if let importable = download as? ImportableDownloadable {
                importable.lastImportError = nil
                importable.importProgress = nil
                importable.importStatusText = nil
            }
            self?.failedDownloads.insert(download)
            self?.activeDownloads.remove(download)
            self?.finishedDownloads.remove(download)
            download.isFailed = true
            download.isActive = false
            download.isFinishedDownloading = false
            download.isFinishedProcessing = false
            download.isUpdatingInstalledArtifact = false
            download.downloadProgress = .completed(destinationLocation: nil, etag: nil, error: error)
        }
        clearDownloadStatusObservers(forDownloadID: download.id)
    }

    @DownloadActor
    private func restoreInstalledStateAfterSilentUpdateFailure(_ download: Downloadable) async {
        await MainActor.run { [weak self] in
            if let importable = download as? ImportableDownloadable {
                importable.lastImportError = nil
                importable.importProgress = nil
                importable.importStatusText = nil
            }
            var setsChanged = false
            if let self {
                if self.failedDownloads.contains(download) {
                    self.failedDownloads.remove(download)
                    setsChanged = true
                }
                if self.activeDownloads.contains(download) {
                    self.activeDownloads.remove(download)
                    setsChanged = true
                }
                if !self.finishedDownloads.contains(download) {
                    self.finishedDownloads.insert(download)
                    setsChanged = true
                }
            }
            if download.isUpdatingInstalledArtifact { download.isUpdatingInstalledArtifact = false }
            if download.isActive { download.isActive = false }
            if download.isFailed { download.isFailed = false }
            if !download.isFinishedDownloading { download.isFinishedDownloading = true }
            if !download.isFinishedProcessing { download.isFinishedProcessing = true }
            download.downloadProgress = .completed(
                destinationLocation: download.localDestination,
                etag: download.lastDownloadedETag,
                error: nil
            )
            if setsChanged {
                self?.refreshPublishedDownloadState()
            }
        }
        clearDownloadStatusObservers(forDownloadID: download.id)
    }

    @DownloadActor
    private func discardTransferredCandidate(_ transferResult: DownloadTransferResult?, for download: Downloadable) {
        guard let candidateURL = transferResult?.destinationLocation,
              candidateURL != download.localDestination else { return }
        activeTransferStagingURLs.remove(candidateURL)
        try? FileManager.default.removeItemIfPresent(at: candidateURL)
    }

    @DownloadActor
    private func removeAllLocalArtifacts(
        for download: Downloadable,
        includingDestination: Bool,
        preservingActiveTransfers: Bool = true
    ) throws {
        if includingDestination {
            try FileManager.default.removeItemIfPresent(
                at: download.localDestination
            )
            try FileManager.default.removeItemIfPresent(
                at: download.checksumVerificationMarkerURL
            )
            pendingInstalledArtifactReceipts[
                download.id
            ] = nil
            try download.removeInstalledArtifactReceipt()
        }
        try FileManager.default.removeItemIfPresent(
            at: download.compressedFileURL
        )

        let removed = try download.stagingPaths.removeTemporaryArtifacts(
            preserving: preservingActiveTransfers ? activeTransferStagingURLs : []
        )
        activeTransferStagingURLs.subtract(removed)
    }
    
    @DownloadActor
    public func finishDownload(
        _ download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        finalResponseURL: URL? = nil,
        updatesRemoteModifiedAt: Bool = false,
        recordSuccessfulDownload: Bool = true
    ) async {
        guard !Task.isCancelled else { return }
        switch await admit(download) {
        case .owner:
            break
        case .compatibleReplay(let owner):
            await performCompatibleReplay(download, owner: owner) {
                await self.finishDownload(
                    owner,
                    etag: etag,
                    remoteModifiedAt: remoteModifiedAt,
                    finalResponseURL: finalResponseURL,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                    recordSuccessfulDownload: recordSuccessfulDownload
                )
            }
            return
        case .rejected:
            return
        }

        if await joinCurrentWorkIfNeeded(for: download.id) { return }
        guard !Task.isCancelled else { return }
        await finishDownloadedFile(
            download,
            etag: etag,
            remoteModifiedAt: remoteModifiedAt,
            finalResponseURL: finalResponseURL,
            updatesRemoteModifiedAt: updatesRemoteModifiedAt,
            recordSuccessfulDownload: recordSuccessfulDownload,
            transferredFileURL: nil
        )
    }

    @DownloadActor
    private func discardTransferredFileURL(_ transferredFileURL: URL?, for download: Downloadable) {
        guard let transferredFileURL,
              transferredFileURL != download.localDestination else { return }
        activeTransferStagingURLs.remove(transferredFileURL)
        try? FileManager.default.removeItemIfPresent(at: transferredFileURL)
    }

    @DownloadActor
    private func clearSilentUpdateFlagIfNeeded(_ download: Downloadable) async {
        await MainActor.run { [weak self] in
            guard download.isUpdatingInstalledArtifact else { return }
            download.isUpdatingInstalledArtifact = false
            self?.refreshPublishedDownloadState()
        }
    }

    @DownloadActor
    private func finishDownloadedFile(
        _ download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        finalResponseURL: URL? = nil,
        updatesRemoteModifiedAt: Bool = false,
        recordSuccessfulDownload: Bool = true,
        transferredFileURL: URL?,
        expectedDownloadAttemptID: UUID? = nil,
        isSilentUpdate: Bool = false
    ) async {
        if let expectedDownloadAttemptID,
           downloadAttemptIDs[download.id] != expectedDownloadAttemptID {
            discardTransferredFileURL(transferredFileURL, for: download)
            return
        }
        if checksumRecoveryTasks[download.id] != nil,
           !checksumRecoveriesReadyForProcessing.contains(download.id) {
            discardTransferredFileURL(transferredFileURL, for: download)
            if isSilentUpdate {
                await clearSilentUpdateFlagIfNeeded(download)
            }
            return
        }
        if let existingTask = processingTasks[download.id]?.task {
            await existingTask.value
            discardTransferredFileURL(transferredFileURL, for: download)
            if let expectedDownloadAttemptID,
               downloadAttemptIDs[download.id] != expectedDownloadAttemptID {
                return
            }
            if isSilentUpdate {
                let installedStillValid = await MainActor.run {
                    download.isFinishedProcessing && !download.isFailed
                }
                if installedStillValid {
                    await restoreInstalledStateAfterSilentUpdateFailure(download)
                } else {
                    await clearSilentUpdateFlagIfNeeded(download)
                }
            }
            return
        }

        let processingTaskID = UUID()
        let completion = DownloadWorkCompletion()
        let task = Task { @DownloadActor [weak self] in
            defer { completion.finish() }
            guard let self else { return }
            defer {
                self.clearProcessingTask(
                    forDownloadID: download.id, processingTaskID: processingTaskID
                )
            }
            await self.finishDownloadBody(
                download,
                etag: etag,
                remoteModifiedAt: remoteModifiedAt,
                finalResponseURL: finalResponseURL,
                updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                recordSuccessfulDownload: recordSuccessfulDownload,
                transferredFileURL: transferredFileURL,
                processingTaskID: processingTaskID,
                isSilentUpdate: isSilentUpdate
            )
        }
        processingTasks[download.id] = ProcessingTaskRecord(
            id: processingTaskID, task: task, completion: completion
        )
        await withTaskCancellationHandler(operation: {
            await task.value
        }, onCancel: {
            task.cancel()
        })
    }

    /// Discards a locally corrupt uncompressed payload and enters the normal
    /// download/retry pipeline. If normal finish processing is already active,
    /// that task owns the same recovery transition.
    @DownloadActor
    public func recoverLocalChecksumFailure(
        for download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        updatesRemoteModifiedAt: Bool = false
    ) async {
        guard !Task.isCancelled, !isPausedForBackgrounding else { return }
        switch await admit(download) {
        case .owner:
            break
        case .compatibleReplay(let owner):
            await performCompatibleReplay(download, owner: owner) {
                await self.recoverLocalChecksumFailure(
                    for: owner,
                    etag: etag,
                    remoteModifiedAt: remoteModifiedAt,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt
                )
            }
            return
        case .rejected:
            return
        }
        if let currentDownload = downloadTasks[download.id]?.task {
            // The in-flight replacement owns checksum validation and recovery.
            await currentDownload.value
            return
        }
        if let existingRecovery = checksumRecoveryTasks[download.id]?.task {
            await existingRecovery.value
            return
        }
        if let existingTask = processingTasks[download.id]?.task {
            await existingTask.value
            if download.hasVerifiedLocalDestinationChecksumMarker() {
                return
            }
            let replacementState = await MainActor.run {
                (
                    isActive: download.isActive,
                    isFinishedDownloading: download.isFinishedDownloading
                )
            }
            if replacementState.isActive {
                return
            }
            if replacementState.isFinishedDownloading {
                await finishDownload(
                    download,
                    etag: etag,
                    remoteModifiedAt: remoteModifiedAt,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                    recordSuccessfulDownload: etag != nil || remoteModifiedAt != nil
                )
                if download.hasVerifiedLocalDestinationChecksumMarker() {
                    return
                }
            }
        }
        if let currentDownload = downloadTasks[download.id]?.task {
            await currentDownload.value
            return
        }
        if let existingRecovery = checksumRecoveryTasks[download.id]?.task {
            await existingRecovery.value
            return
        }
        guard !Task.isCancelled, !isPausedForBackgrounding else { return }

        let taskID = UUID()
        let completion = DownloadWorkCompletion()
        let task = Task { @DownloadActor [weak self] in
            defer { completion.finish() }
            guard let self else { return }
            defer {
                clearChecksumRecoveryTask(forDownloadID: download.id, taskID: taskID)
            }
            guard !Task.isCancelled else {
                await markDownloadCancelled(download)
                return
            }
            let transferResult = await retryDownloadAfterChecksumFailure(
                download,
                etag: etag,
                remoteModifiedAt: remoteModifiedAt,
                updatesRemoteModifiedAt: updatesRemoteModifiedAt
            )
            guard !Task.isCancelled else {
                discardTransferredCandidate(transferResult, for: download)
                await markDownloadCancelled(download)
                return
            }
            if let transferResult {
                checksumRecoveriesReadyForProcessing.insert(download.id)
                await finishDownloadedFile(
                    download,
                    etag: transferResult.etag,
                    remoteModifiedAt: transferResult.lastModified,
                    finalResponseURL: transferResult.finalResponseURL,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                    transferredFileURL: transferResult.destinationLocation
                )
            }
            _ = try? await download.awaitCompletionOrFailure()
        }
        checksumRecoveryTasks[download.id] = ProcessingTaskRecord(
            id: taskID,
            task: task,
            completion: completion
        )
        await withTaskCancellationHandler(operation: {
            await task.value
        }, onCancel: {
            task.cancel()
        })
    }

    @DownloadActor
    private func retryDownloadAfterChecksumFailure(
        _ download: Downloadable,
        etag: String?,
        remoteModifiedAt: Date? = nil,
        updatesRemoteModifiedAt: Bool = false,
        preserveInstalledDestination: Bool = false,
        originalInstalledFileIdentity: ChecksumVerificationFileIdentity? = nil
    ) async -> DownloadTransferResult? {
        checksumRedownloadAttempted.insert(download.id)
        do {
            let originalOwnership: ChecksumRecoveryFileOwnership?
            if preserveInstalledDestination {
                originalOwnership = nil
            } else if let originalInstalledFileIdentity {
                originalOwnership = .existing(originalInstalledFileIdentity)
            } else {
                originalOwnership = try checksumRecoveryFileOwnership(at: download.localDestination)
            }
            await MainActor.run { [weak self] in
                if let importable = download as? ImportableDownloadable {
                    importable.lastImportError = nil
                    importable.importStatusText = "Retrying download…"
                }
                self?.failedDownloads.remove(download)
                self?.activeDownloads.remove(download)
                self?.finishedDownloads.remove(download)
                download.isFailed = false
                download.isActive = false
                download.isFinishedDownloading = false
                download.isFinishedProcessing = false
                download.isUpdatingInstalledArtifact = false
            }
            guard !Task.isCancelled else { return nil }
            if let originalOwnership,
               try checksumRecoveryFileOwnership(at: download.localDestination) != originalOwnership {
                throw DownloadableChecksumVerificationError.fileChangedDuringVerification(download.localDestination)
            }
        } catch {
            checksumRedownloadAttempted.remove(download.id)
            await publishProcessingFailure(error, for: download, statusText: "Import failed")
            return nil
        }
        if !preserveInstalledDestination {
            try? FileManager.default.removeItemIfPresent(
                at: download.localDestination
            )
            pendingInstalledArtifactReceipts[
                download.id
            ] = nil
            try? download.removeInstalledArtifactReceipt()
        }
        try? FileManager.default.removeItemIfPresent(
            at: download.compressedFileURL
        )
        if !preserveInstalledDestination {
            try? FileManager.default.removeItemIfPresent(
                at: download.checksumVerificationMarkerURL
            )
        }
        clearDownloadStatusObservers(forDownloadID: download.id)
        guard !Task.isCancelled else { return nil }
        if let owningAttemptID = downloadAttemptIDs[download.id] {
            return await performDownload(
                download,
                etag: etag,
                remoteModifiedAt: remoteModifiedAt,
                downloadAttemptID: owningAttemptID
            )
        }

        let recoveryAttemptID = UUID()
        downloadAttemptIDs[download.id] = recoveryAttemptID
        defer {
            if downloadAttemptIDs[download.id] == recoveryAttemptID {
                downloadAttemptIDs[download.id] = nil
            }
        }
        return await performDownload(
            download,
            etag: etag,
            remoteModifiedAt: remoteModifiedAt,
            downloadAttemptID: recoveryAttemptID
        )
    }

    @DownloadActor
    private func finishDownloadBody(
        _ download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        finalResponseURL: URL? = nil,
        updatesRemoteModifiedAt: Bool = false,
        recordSuccessfulDownload: Bool,
        transferredFileURL: URL? = nil,
        processingTaskID: UUID,
        isSilentUpdate: Bool = false
    ) async {
        await download.waitForDownloadMetadata()
        if transferredFileURL != nil {
            // A transferred replacement owns a new completion result. Its
            // metadata supersedes any dirty completion values retained from
            // processing the previously installed artifact.
            completionMetadataRetryDownloadIDs.remove(download.id)
        } else if completionMetadataRetryDownloadIDs.contains(download.id) {
            do {
                try Task.checkCancellation()
                let receiptKey = download.id
                let importDeletedSource = if let importable = download as? ImportableDownloadable,
                                             importable.deleteAfterImport {
                    await importable.isImported()
                } else {
                    false
                }
                var completionReceipt: InstalledArtifactReceipt?
                if !importDeletedSource {
                    if let pendingReceipt = pendingInstalledArtifactReceipts[receiptKey] {
                        switch download.validateInstalledArtifact(pendingReceipt.receipt) {
                        case .matched(let validatedReceipt):
                            if validatedReceipt != pendingReceipt.receipt {
                                pendingInstalledArtifactReceipts[receiptKey] =
                                    PendingInstalledArtifactReceipt(
                                        receipt: validatedReceipt,
                                        successfulDownloadMetadata: pendingReceipt.successfulDownloadMetadata
                                    )
                            }
                            try download.persistInstalledArtifactReceipt(
                                validatedReceipt
                            )
                            completionReceipt = validatedReceipt
                        case .transientError(let underlyingError):
                            if underlyingError is CancellationError {
                                throw underlyingError
                            }
                            throw DownloadLocalFileInspectionError(
                                url: download.localDestination,
                                underlyingError: underlyingError
                            )
                        case .missing, .mismatched:
                            throw InstalledArtifactReceiptValidationError
                                .missingOrInvalid(download.localDestination)
                        }
                    } else {
                        switch download.installedArtifactReceiptValidationState() {
                        case .matched(let receipt):
                            completionReceipt = receipt
                        case .transientError(let underlyingError):
                            if underlyingError is CancellationError {
                                throw underlyingError
                            }
                            throw DownloadLocalFileInspectionError(
                                url: download.localDestination,
                                underlyingError: underlyingError
                            )
                        case .missing, .mismatched:
                            throw InstalledArtifactReceiptValidationError
                                .missingOrInvalid(download.localDestination)
                        }
                    }
                }
                let metadata = download.cachedDownloadMetadata
                let successfulMetadata = pendingInstalledArtifactReceipts[
                    receiptKey
                ]?.successfulDownloadMetadata
                await MainActor.run {
                    if let successfulMetadata {
                        download.lastDownloadedETag = successfulMetadata.etag
                        download.lastDownloaded = successfulMetadata.downloadedAt
                        download.lastModifiedAt = successfulMetadata.remoteModifiedAt
                        if let checkedAt = successfulMetadata.checkedAt {
                            download.lastCheckedETagAt = checkedAt
                        }
                    } else {
                        // Identical assignments deliberately ask the cache to
                        // retry all dirty fields after its prior save failure.
                        download.lastDownloadedETag = metadata.lastDownloadedETag
                        download.lastCheckedETagAt = metadata.lastCheckedETagAt
                        download.lastDownloaded = metadata.lastDownloadedAt
                        download.lastModifiedAt = metadata.lastModifiedAt
                    }
                }
                try await download.waitForDownloadMetadataPersistence()
                try Task.checkCancellation()
                guard processingTasks[download.id]?.id == processingTaskID else {
                    throw CancellationError()
                }
                try await publishSuccessfulCompletion(download, requiringInstalledArtifact: completionReceipt)
                completionMetadataRetryDownloadIDs.remove(download.id)
                pendingInstalledArtifactReceipts[receiptKey] = nil
                checksumRedownloadAttempted.remove(download.id)
                clearDownloadStatusObservers(forDownloadID: download.id)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    await markDownloadCancelled(download, error: error)
                } else {
                    if !(error is DownloadMetadataPersistenceError)
                        && !(error is DownloadLocalFileInspectionError) {
                        completionMetadataRetryDownloadIDs.remove(download.id)
                        pendingInstalledArtifactReceipts[
                            download.id
                        ] = nil
                    }
                    await publishProcessingFailure(error, for: download,
                        statusText: error is DownloadFinalCompletionSourceChanged
                            ? "Download changed before completion" : "Saving download metadata failed")
                }
            }
            return
        }
        var initialReceiptValidation: InstalledArtifactReceiptValidationResult? = {
            guard transferredFileURL == nil,
                  download.localDestinationChecksum == nil else {
                return nil
            }
            return download.installedArtifactReceiptValidationState()
        }()
        let existingInstalledArtifactReceipt: InstalledArtifactReceipt? = {
            guard transferredFileURL == nil else { return nil }
            if let initialReceiptValidation {
                return initialReceiptValidation.matchedReceipt
            }
            return try? download.metadataStore.installedArtifactReceipt(
                sourceURL: download.url,
                destinationURL: download.localDestination
            )
        }()
        if !recordSuccessfulDownload,
           download.localDestinationChecksum == nil,
           let existingInstalledArtifactReceipt {
            let importable = download as? ImportableDownloadable
            let importIsComplete = if let importable {
                await importable.isImported()
            } else {
                true
            }
            if importIsComplete,
               !Task.isCancelled,
               processingTasks[download.id]?.id == processingTaskID {
                let receiptIdentity = ChecksumVerificationFileIdentity(
                    fileSize: existingInstalledArtifactReceipt.byteCount,
                    modificationTimeIntervalSince1970: existingInstalledArtifactReceipt.modificationTimeIntervalSince1970,
                    fileSystemNumber: existingInstalledArtifactReceipt.fileSystemNumber,
                    fileSystemFileNumber: existingInstalledArtifactReceipt.fileSystemFileNumber
                )
                var validatedFastPathReceipt = existingInstalledArtifactReceipt
                let identityStillMatches: Bool
                let revalidationError: Error?
                if importable == nil {
                    do {
                        try download.requireFileIdentity(receiptIdentity, at: download.localDestination)
                        identityStillMatches = true
                        revalidationError = nil
                    } catch let inspectionError as DownloadLocalFileInspectionError {
                        identityStillMatches = false
                        revalidationError = inspectionError
                    } catch is CancellationError {
                        identityStillMatches = false
                        revalidationError = CancellationError()
                    } catch {
                        identityStillMatches = false
                        revalidationError = nil
                    }
                } else {
                    switch download.validateInstalledArtifact(existingInstalledArtifactReceipt) {
                    case .matched(let validatedReceipt):
                        validatedFastPathReceipt = validatedReceipt
                        identityStillMatches = true
                        revalidationError = nil
                    case .transientError(let underlyingError):
                        identityStillMatches = false
                        revalidationError = underlyingError is CancellationError
                            ? underlyingError
                            : DownloadLocalFileInspectionError(
                                url: download.localDestination,
                                underlyingError: underlyingError
                            )
                    case .missing, .mismatched:
                        identityStillMatches = false
                        revalidationError = nil
                    }
                }
                if let revalidationError {
                    if revalidationError is CancellationError {
                        await markDownloadCancelled(download, error: revalidationError)
                    } else {
                        await publishProcessingFailure(
                            revalidationError,
                            for: download,
                            statusText: "Unable to inspect download"
                        )
                    }
                    return
                }
                if identityStillMatches {
                    let finalFastPathReceipt = validatedFastPathReceipt
                    try? FileManager.default.removeItemIfPresent(
                        at: download.compressedFileURL
                    )
                    do {
                        if finalFastPathReceipt != existingInstalledArtifactReceipt {
                            try download.persistInstalledArtifactReceipt(finalFastPathReceipt)
                        }
                        await MainActor.run {
                            download.fileSize = finalFastPathReceipt.byteCount
                        }
                        try await publishSuccessfulCompletion(download,
                            requiringInstalledArtifact: finalFastPathReceipt)
                        if !completionMetadataRetryDownloadIDs.contains(download.id) {
                            pendingInstalledArtifactReceipts[download.id] = nil
                        }
                        clearDownloadStatusObservers(forDownloadID: download.id)
                    } catch {
                        // Final rejection settles this owner without deleting the
                        // installed artifact (including a replacement) or falling
                        // through to another import.
                        if error is CancellationError || (error as? URLError)?.code == .cancelled {
                            await markDownloadCancelled(download, error: error)
                        } else {
                            await publishProcessingFailure(error, for: download,
                                statusText: error is DownloadLocalFileInspectionError
                                    ? "Unable to inspect download"
                                    : error is DownloadMetadataPersistenceError
                                        ? "Saving download metadata failed"
                                        : "Download changed before completion")
                        }
                    }
                    checksumRedownloadAttempted.remove(download.id)
                    return
                }
                // File identity no longer matches after suspension; discard stale validation.
                initialReceiptValidation = nil
            } else {
                if importable != nil {
                    // `importable.isImported()` suspended; require fresh validation below.
                    initialReceiptValidation = nil
                }
                if Task.isCancelled || processingTasks[download.id]?.id != processingTaskID {
                    if processingTasks[download.id]?.id == processingTaskID {
                        await markDownloadCancelled(download)
                    }
                    return
                }
                if !importIsComplete {
                    switch download.validateInstalledArtifact(existingInstalledArtifactReceipt) {
                    case .matched:
                        // A completed installed receipt supersedes any leftover transfer
                        // archive, but the importer must rerun if its derived state is gone.
                        try? FileManager.default.removeItemIfPresent(
                            at: download.compressedFileURL
                        )
                    case .transientError(let underlyingError):
                        if underlyingError is CancellationError {
                            await markDownloadCancelled(download, error: underlyingError)
                        } else {
                            await publishProcessingFailure(
                                DownloadLocalFileInspectionError(
                                    url: download.localDestination,
                                    underlyingError: underlyingError
                                ),
                                for: download,
                                statusText: "Unable to inspect download"
                            )
                        }
                        return
                    case .missing, .mismatched:
                        // Keep any `.br` archive so recovery can re-decompress it below.
                        break
                    }
                }
            }
        }
        let transferredCompressedFileURL = transferredFileURL.flatMap { url in
            download.isCompressedDownload
                && url != download.localDestination ? url : nil
        }
        let compressedCandidateURL: URL?
        if download.isCompressedDownload {
            compressedCandidateURL = transferredCompressedFileURL
                ?? (FileManager.default.fileExists(
                    atPath: download.compressedFileURL.path
                ) ? download.compressedFileURL : nil)
        } else {
            // An uncompressed transfer must never be shadowed by a stale
            // compressed cache left by an earlier archive version.
            compressedCandidateURL = nil
            try? FileManager.default.removeItemIfPresent(
                at: download.compressedFileURL
            )
        }
        var stagedUncompressedFileURL = transferredFileURL.flatMap { url in
            url != download.localDestination && url != compressedCandidateURL
                ? url : nil
        }
        let attemptOwnedTransferredFileURL = transferredFileURL.flatMap { url in
            url != download.localDestination ? url : nil
        }
        if let attemptOwnedTransferredFileURL {
            activeTransferStagingURLs.insert(attemptOwnedTransferredFileURL)
        }
        defer {
            if let attemptOwnedTransferredFileURL {
                activeTransferStagingURLs.remove(attemptOwnedTransferredFileURL)
                try? FileManager.default.removeItemIfPresent(
                    at: attemptOwnedTransferredFileURL
                )
            }
            if let stagedUncompressedFileURL {
                try? FileManager.default.removeItemIfPresent(
                    at: stagedUncompressedFileURL
                )
            }
            if compressedCandidateURL == download.compressedFileURL {
                try? FileManager.default.removeItemIfPresent(
                    at: download.compressedFileURL
                )
            }
        }

        var finishStartedWithCompressedFile = false
        var processingFileOwnership: (url: URL, identity: ChecksumVerificationFileIdentity)?
        do {
            try Task.checkCancellation()
            if isSilentUpdate, transferredFileURL != nil {
                await MainActor.run {
                    download.downloadProgress = .completed(
                        destinationLocation: download.localDestination,
                        etag: etag,
                        error: nil
                    )
                }
            }
            let alreadyFinished = await MainActor.run {
                download.isFinishedProcessing && !download.isFailed
            }
            if alreadyFinished, transferredFileURL == nil, compressedCandidateURL == nil {
                let importable = download as? ImportableDownloadable
                let importIsComplete = await importable?.isImported() ?? true
                let importedWithoutRetainedSource = importIsComplete
                    && importable?.deleteAfterImport == true
                if importedWithoutRetainedSource
                    || (importIsComplete
                        && (initialReceiptValidation?.isMatched
                            ?? download.hasAdmissibleInstalledArtifact())) {
                    clearDownloadStatusObservers(forDownloadID: download.id)
                    return
                }
            }
            finishStartedWithCompressedFile = compressedCandidateURL != nil
            if transferredFileURL == nil,
               compressedCandidateURL == nil,
               !recordSuccessfulDownload,
               download.localDestinationChecksum == nil {
                switch initialReceiptValidation ?? download.installedArtifactReceiptValidationState() {
                case .matched:
                    break
                case .transientError(let underlyingError):
                    if underlyingError is CancellationError {
                        throw underlyingError
                    }
                    throw DownloadLocalFileInspectionError(
                        url: download.localDestination,
                        underlyingError: underlyingError
                    )
                case .missing, .mismatched:
                    throw InstalledArtifactReceiptValidationError
                        .missingOrInvalid(download.localDestination)
                }
            }
            if let importable = download as? ImportableDownloadable,
               compressedCandidateURL != nil {
                await { @MainActor in
                    importable.importStatusText = "Expanding…"
                    if importable.importProgress == nil {
                        let downloadFraction = download.downloadProgress.fractionCompleted
                        importable.importProgress = min(downloadFraction, 0.999)
                    }
                }()
            }
            if let compressedCandidateURL {
                let runDecompression: @Sendable () async throws -> URL = {
                    let decompressTask = Task.detached(priority: .utility) {
                        try download.decompressCandidate(
                            at: compressedCandidateURL,
                            operationID: processingTaskID
                        )
                    }
                    return try await withTaskCancellationHandler(
                        operation: {
                            try await decompressTask.value
                        },
                        onCancel: {
                            decompressTask.cancel()
                        }
                    )
                }
                if download.compressionFormat == .lzma {
                    stagedUncompressedFileURL = try await LZMADecompressionConcurrencyGate.shared.withPermit(runDecompression)
                } else {
                    stagedUncompressedFileURL = try await runDecompression()
                }
                try Task.checkCancellation()
            }

            // Confirm non-empty. Filesystem/stat failures remain ordinary
            // processing errors; only a successfully observed zero-byte file
            // is classified as deterministic local corruption.
            let processingFileURL = stagedUncompressedFileURL
                ?? download.localDestination
            let resourceValues = try inspectLocalFile(
                at: processingFileURL,
                preservingMissingFileError: false
            ) {
                try processingFileURL.resourceValues(forKeys: [.fileSizeKey])
            }
            // Capture even an empty source before the asynchronous imported-state
            // callback; that callback cannot transfer ownership of a replacement.
            try Task.checkCancellation()
            let processingAttributes = try localFileAttributes(
                at: processingFileURL,
                preservingMissingFileError: false
            )
            guard let processingIdentity = checksumVerificationFileIdentity(from: processingAttributes, allowingEmptyFile: true) else {
                throw DownloadableChecksumVerificationError.emptyFile(processingFileURL)
            }
            processingFileOwnership = (processingFileURL, processingIdentity)
            guard let fileSize = resourceValues.fileSize, fileSize > 0 else {
                if stagedUncompressedFileURL == nil,
                   compressedCandidateURL == nil,
                   let importable = download as? ImportableDownloadable {
                    let alreadyImported = await importable.isImported()
                    try Task.checkCancellation()
                    guard processingTasks[download.id]?.id == processingTaskID else {
                        throw CancellationError()
                    }
                    guard try checksumRecoveryFileOwnership(at: processingFileURL) == .existing(processingIdentity) else {
                        throw DownloadableChecksumVerificationError.fileChangedDuringVerification(processingFileURL)
                    }
                    if alreadyImported {
                        try await markDownloadAsProcessed(
                            download,
                            requiringFileOwnership: (url: processingFileURL, identity: processingIdentity)
                        )
                        clearDownloadStatusObservers(forDownloadID: download.id)
                        return
                    }
                }
                throw DownloadableChecksumVerificationError.emptyFile(
                    processingFileURL
                )
            }

            try Task.checkCancellation()
            let verifiesStagedCandidate = stagedUncompressedFileURL != nil
            let checksumObserver = Self.checksumReadObserver
            let checksumTask = Task.detached(priority: .utility) {
                () throws -> ChecksumVerificationFileIdentity? in
                try Self.$checksumReadObserver.withValue(checksumObserver) {
                    if verifiesStagedCandidate {
                        return try download.ensureVerifiedChecksum(
                            of: processingFileURL
                        )
                    } else {
                        try download.ensureVerifiedLocalDestinationChecksum()
                        return nil
                    }
                }
            }
            let verifiedStagedIdentity = try await withTaskCancellationHandler(operation: {
                try await checksumTask.value
            }, onCancel: {
                checksumTask.cancel()
            })
            try Task.checkCancellation()
            try download.requireFileIdentity(processingIdentity, at: processingFileURL)

            if let importable = download as? ImportableDownloadable {
                try Task.checkCancellation()
                let importObservationGeneration = importable.beginImportObservation()
                defer {
                    importable.endImportObservation(importObservationGeneration)
                }
                await { @MainActor in
                    importable.lastImportError = nil
                    importable.importProgress = 0
                    importable.importStatusText = "Importing…"
                }()
                let progressHandler: ImportableDownloadable.ImportProgressHandler = {
                    [weak importable] progress, status in
                    Task { @MainActor in
                        guard let importable,
                              importable.importObservationIsCurrent(
                                importObservationGeneration
                              ) else {
                            return
                        }
                        if let progress {
                            importable.importProgress = min(max(progress, 0), 1)
                        }
                        if let status {
                            importable.importStatusText = status
                        }
                    }
                }
                try await withTaskCancellationHandler(operation: {
                    // Import-status observers run on MainActor and may have
                    // replaced the path during that publication await.
                    try Task.checkCancellation()
                    try download.requireFileIdentity(processingIdentity, at: processingFileURL)
                    try await importable.importHandler(
                        processingFileURL,
                        progressHandler
                    )
                }, onCancel: {
                    importable.endImportObservation(
                        importObservationGeneration
                    )
                })
                try Task.checkCancellation()
            }

            // A retained source has the same ownership requirement as a
            // staged candidate. Import may suspend while another process
            // replaces the path; that replacement was never imported here.
            try download.requireFileIdentity(processingIdentity, at: processingFileURL)
            if let stagedUncompressedFileURL {
                try Task.checkCancellation()
                guard processingTasks[download.id]?.id == processingTaskID else {
                    throw CancellationError()
                }
                guard let verifiedStagedIdentity else {
                    throw DownloadableChecksumVerificationError
                        .fileChangedDuringVerification(
                            stagedUncompressedFileURL
                        )
                }
                // The importer receives the candidate URL and may suspend or
                // mutate it. Revalidate the exact file which was hashed as the
                // final synchronous step before installing it.
                try download.requireFileIdentity(
                    verifiedStagedIdentity,
                    at: stagedUncompressedFileURL
                )
                // This synchronous block is the install linearization point.
                // No suspension occurs between the last ownership check and
                // replacement of the previously usable artifact.
                if let importable = download as? ImportableDownloadable,
                   importable.deleteAfterImport {
                    try? FileManager.default.removeItemIfPresent(
                        at: download.localDestination
                    )
                    try? FileManager.default.removeItemIfPresent(
                        at: download.checksumVerificationMarkerURL
                    )
                } else {
                    do {
                        try FileManager.default.createDirectory(
                            at: download.localDestination
                                .deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        if FileManager.default.fileExists(
                            atPath: download.localDestination.path
                        ) {
                            _ = try FileManager.default.replaceItemAt(
                                download.localDestination,
                                withItemAt: stagedUncompressedFileURL,
                                backupItemName: nil,
                                options: .usingNewMetadataOnly
                            )
                        } else {
                            try FileManager.default.moveItem(
                                at: stagedUncompressedFileURL,
                                to: download.localDestination
                            )
                        }
                    } catch {
                        throw URLResourceDownloadInstallError
                            .destinationInstallFailed(
                                destination: download.localDestination,
                                underlyingError: error
                            )
                    }
                    try? FileManager.default.removeItemIfPresent(
                        at: download.checksumVerificationMarkerURL
                    )
                    // Atomic replacement must install the exact inode and
                    // metadata which passed checksum verification. Do not
                    // mint a marker for whatever happens to occupy the path.
                    try download.recordVerifiedLocalDestinationChecksum(
                        identity: verifiedStagedIdentity,
                        checkingCancellation: false
                    )
                }
            } else if let importable = download as? ImportableDownloadable,
                      importable.deleteAfterImport {
                try? FileManager.default.removeItem(at: download.localDestination)
            }

            let receiptKey = download.id
            if let importable = download as? ImportableDownloadable,
               importable.deleteAfterImport {
                pendingInstalledArtifactReceipts[receiptKey] = nil
                try? download.removeInstalledArtifactReceipt()
            } else {
                let reusableVerifiedReceipt: InstalledArtifactReceipt? = {
                    guard !recordSuccessfulDownload,
                          transferredFileURL == nil,
                          stagedUncompressedFileURL == nil,
                          download.localDestinationChecksum != nil,
                          download.hasVerifiedLocalDestinationChecksumMarker() else {
                        return nil
                    }
                    return download.storedReceiptMatchingMetadataIdentity(processingIdentity)
                }()
                let receipt: InstalledArtifactReceipt
                if let reusableVerifiedReceipt {
                    receipt = reusableVerifiedReceipt
                } else {
                    receipt = try download.makeInstalledArtifactReceipt(
                        finalResponseURL: finalResponseURL
                            ?? existingInstalledArtifactReceipt?.finalResponseURL
                    )
                }
                let successfulMetadata = recordSuccessfulDownload
                    ? SuccessfulDownloadMetadata(
                        downloadedAt: Date(),
                        etag: etag,
                        remoteModifiedAt: remoteModifiedAt,
                        checkedAt: updatesRemoteModifiedAt ? Date() : nil
                    )
                    : nil
                pendingInstalledArtifactReceipts[receiptKey] =
                    PendingInstalledArtifactReceipt(
                        receipt: receipt,
                        successfulDownloadMetadata: successfulMetadata
                    )
                if reusableVerifiedReceipt == nil {
                    try download.persistInstalledArtifactReceipt(receipt)
                }
            }
//              print("File size = " + ByteCountFormatter().string(fromByteCount: Int64(fileSize)))
            let completionReceipt = pendingInstalledArtifactReceipts[receiptKey]?.receipt
            let successfulMetadata = pendingInstalledArtifactReceipts[
                receiptKey
            ]?.successfulDownloadMetadata
            await MainActor.run {
                download.fileSize = UInt64(fileSize)

                // This timestamp is queued as the baseline for Last-Modified                // comparisons, so advance it only after the downloaded bytes
                // have decompressed, verified, and imported successfully. A
                // failed replacement may deliberately preserve the prior
                // usable destination and must not make that older artifact
                // look like the just-downloaded remote version after relaunch.
                if recordSuccessfulDownload {
                    download.lastDownloaded = successfulMetadata?.downloadedAt
                        ?? Date()
                    // Validators describe the installed GET bytes. Assigning
                    // nil is intentional: a successful response that omits a
                    // validator invalidates the older artifact's value.
                    download.lastDownloadedETag = successfulMetadata?.etag
                        ?? etag
                    // This server validator describes the replacement bytes,
                    // so publish it only after expansion, verification, and
                    // import have all succeeded. Clearing a stale prior value
                    // when the successful response omitted Last-Modified makes
                    // later checks fall back to the install timestamp.
                    download.lastModifiedAt = successfulMetadata?
                        .remoteModifiedAt ?? remoteModifiedAt
                    if let checkedAt = successfulMetadata?.checkedAt {
                        download.lastCheckedETagAt = checkedAt
                    } else if updatesRemoteModifiedAt {
                        download.lastCheckedETagAt = Date()
                    }
                }
            }
            if recordSuccessfulDownload {
                try await download.waitForDownloadMetadataPersistence()
                try Task.checkCancellation()
                guard processingTasks[download.id]?.id == processingTaskID else {
                    throw CancellationError()
                }
            }
            try await publishSuccessfulCompletion(download, requiringInstalledArtifact: completionReceipt)
            completionMetadataRetryDownloadIDs.remove(download.id)
            pendingInstalledArtifactReceipts[
                download.id
            ] = nil
            checksumRedownloadAttempted.remove(download.id)
            clearDownloadStatusObservers(forDownloadID: download.id)
#if DEBUG && targetEnvironment(simulator)
            if recordSuccessfulDownload,
               download.localDestinationChecksum != nil,
               (download as? ImportableDownloadable)?.deleteAfterImport != true,
               DownloadableLocalMirrorSeeder.isEligibleForLocalMirrorSeeding() {
                await Task.detached(priority: .utility) {
                    _ = DownloadableLocalMirrorSeeder.cacheVerifiedArtifactIfEligible(
                        for: download
                    )
                }.value
            }
#endif
        } catch {
            if isSilentUpdate {
                checksumRedownloadAttempted.remove(download.id)
                if error is DownloadMetadataPersistenceError
                    || (error is DownloadLocalFileInspectionError
                        && pendingInstalledArtifactReceipts[download.id]?.successfulDownloadMetadata != nil) {
                    completionMetadataRetryDownloadIDs.insert(download.id)
                }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    if processingTasks[download.id]?.id == processingTaskID {
                        try? removeAllLocalArtifacts(
                            for: download,
                            includingDestination: false
                        )
                    }
                }
                await restoreInstalledStateAfterSilentUpdateFailure(download)
                return
            }
            if error is DownloadMetadataPersistenceError {
                completionMetadataRetryDownloadIDs.insert(download.id)
                if Task.isCancelled
                    || processingTasks[download.id]?.id != processingTaskID {
                    await markDownloadCancelled(download)
                } else {
                    await publishProcessingFailure(error, for: download)
                }
                return
            }
            if error is DownloadLocalFileInspectionError,
               pendingInstalledArtifactReceipts[download.id]?.successfulDownloadMetadata != nil {
                completionMetadataRetryDownloadIDs.insert(download.id)
                if Task.isCancelled
                    || processingTasks[download.id]?.id != processingTaskID {
                    await markDownloadCancelled(download)
                } else {
                    await publishProcessingFailure(
                        error,
                        for: download,
                        statusText: "Unable to inspect download"
                    )
                }
                return
            }
            let lostInstalledFileOwnership: Bool = {
                if error is DownloadFinalCompletionSourceChanged { return true }
                guard let ownership = processingFileOwnership,
                      ownership.url == download.localDestination else { return false }
                do {
                    return try checksumRecoveryFileOwnership(at: ownership.url) != .existing(ownership.identity)
                } catch {
                    return true
                }
            }()
            if requiresCleanChecksumRedownload(error)
                && !lostInstalledFileOwnership
                && download.localDestinationChecksum != nil
                && (!finishStartedWithCompressedFile
                    || transferredCompressedFileURL != nil)
                && !checksumRedownloadAttempted.contains(download.id) {
                let transferResult = await retryDownloadAfterChecksumFailure(
                    download,
                    etag: etag,
                    remoteModifiedAt: remoteModifiedAt,
                    updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                    preserveInstalledDestination: stagedUncompressedFileURL != nil,
                    originalInstalledFileIdentity: processingFileOwnership.flatMap {
                        $0.url == download.localDestination ? $0.identity : nil
                    }
                )
                if !Task.isCancelled, let transferResult {
                    // This processor owns the checksum-recovery attempt from
                    // validation through replacement processing. Re-entering
                    // finishDownload here would await this same task.
                    await finishDownloadBody(
                        download,
                        etag: transferResult.etag,
                        remoteModifiedAt: transferResult.lastModified,
                        finalResponseURL: transferResult.finalResponseURL,
                        updatesRemoteModifiedAt: updatesRemoteModifiedAt,
                        recordSuccessfulDownload: true,
                        transferredFileURL: transferResult.destinationLocation,
                        processingTaskID: processingTaskID
                    )
                } else {
                    discardTransferredCandidate(transferResult, for: download)
                    checksumRedownloadAttempted.remove(download.id)
                    if Task.isCancelled {
                        await markDownloadCancelled(download)
                    }
                }
                return
            }
            checksumRedownloadAttempted.remove(download.id)
            if error is DownloadFinalCompletionSourceChanged {
                // The final publisher rejected a different installed artifact.
                // Preserve it and report a coherent terminal error, rather than
                // letting generic cleanup or old progress claim completion.
                await publishProcessingFailure(error, for: download,
                    statusText: "Download changed before completion")
                return
            }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                if processingTasks[download.id]?.id == processingTaskID {
                    // Retain useful installed input even before checksum marker
                    // publication. An empty source captured by this finish owner
                    // is invalid, but its identity must still match after the
                    // asynchronous imported-state callback. Staged/compressed
                    // candidates have separate cleanup and cannot own this path.
                    let discardsOwnedEmptyDestination =
                        stagedUncompressedFileURL == nil
                        && !finishStartedWithCompressedFile
                        && !lostInstalledFileOwnership
                        && processingFileOwnership.map {
                            $0.url == download.localDestination && $0.identity.fileSize == 0
                        } == true
                    try? removeAllLocalArtifacts(
                        for: download,
                        includingDestination: discardsOwnedEmptyDestination
                    )
                }

                await markDownloadCancelled(download, error: error)
                return
            }
            let preservesInstalledDestination =
                stagedUncompressedFileURL != nil
                || finishStartedWithCompressedFile
                || lostInstalledFileOwnership
            let preservesLocalArtifactsOnInspectionError =
                error is DownloadLocalFileInspectionError
            let shouldDeleteLocal = (
                preservesLocalArtifactsOnInspectionError
                    || error is DownloadCompressedPayloadValidationError
            )
                ? false
                : (download as? ImportableDownloadable)?.deleteAfterImport
                    ?? true
            // Keep ownership inspection and cleanup on this actor without a
            // UI-publication await in between. A replacement arriving during
            // that hop must not inherit the rejected source's cleanup.
            try? FileManager.default.removeItem(at: download.compressedFileURL)
            if shouldDeleteLocal && !preservesInstalledDestination {
                try? FileManager.default.removeItem(at: download.localDestination)
                pendingInstalledArtifactReceipts[download.id] = nil
                try? download.removeInstalledArtifactReceipt()
            }
            if !preservesInstalledDestination && !preservesLocalArtifactsOnInspectionError {
                try? FileManager.default.removeItem(at: download.checksumVerificationMarkerURL)
            }
            await MainActor.run { [weak self] in
                if let importable = download as? ImportableDownloadable {
                    importable.lastImportError = error
                    importable.importStatusText = "Import failed"
                } else {
                    download.downloadProgress = .completed(
                        destinationLocation: download.localDestination,
                        etag: download.lastDownloadedETag,
                        error: error
                    )
                }
                self?.failedDownloads.insert(download)
                self?.activeDownloads.remove(download)
                self?.finishedDownloads.remove(download)
                download.isFailed = true
                download.isActive = false
                download.isFinishedDownloading = false
                download.isFinishedProcessing = true
                download.isUpdatingInstalledArtifact = false
            }
            clearDownloadStatusObservers(forDownloadID: download.id)
        }
    }

    @DownloadActor
    private func markDownloadAsProcessed(
        _ download: Downloadable,
        requiringFileOwnership: (url: URL, identity: ChecksumVerificationFileIdentity)? = nil
    ) async throws {
        try Task.checkCancellation()
        if completionMetadataRetryDownloadIDs.contains(download.id) {
            await finishDownload(download, recordSuccessfulDownload: false)
            return
        }
        try await MainActor.run {
            // Imported-state callbacks and the actor hop may outlive their
            // caller. Admit success only while that task and source still own it.
            try Task.checkCancellation()
            if let requiringFileOwnership,
               try checksumRecoveryFileOwnership(at: requiringFileOwnership.url)
                != .existing(requiringFileOwnership.identity) {
                throw DownloadableChecksumVerificationError.fileChangedDuringVerification(
                    requiringFileOwnership.url
                )
            }
            try self.publishSuccessfulCompletion(download)
            self.refreshPublishedDownloadState()
        }
    }

    @MainActor
    private func publishSuccessfulCompletion(
        _ download: Downloadable,
        requiringInstalledArtifact receipt: InstalledArtifactReceipt? = nil
    ) throws {
        // Every caller, including ordinary completion, can be cancelled while
        // waiting for MainActor. Admit success here, immediately before its
        // synchronous effects, so the existing processing owner settles rejection.
        try Task.checkCancellation()
        if let receipt {
            let identity = ChecksumVerificationFileIdentity(
                fileSize: receipt.byteCount,
                modificationTimeIntervalSince1970: receipt.modificationTimeIntervalSince1970,
                fileSystemNumber: receipt.fileSystemNumber,
                fileSystemFileNumber: receipt.fileSystemFileNumber)
            guard receipt.requestedSourceURL == standardizedArtifactSourceURL(download.url),
                  receipt.destinationURL == download.localDestination.standardizedFileURL else {
                throw DownloadFinalCompletionSourceChanged(url: download.localDestination)
            }
            do {
                try download.requireFileIdentity(identity, at: receipt.destinationURL)
            } catch let inspectionError as DownloadLocalFileInspectionError {
                throw inspectionError
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DownloadFinalCompletionSourceChanged(url: receipt.destinationURL)
            }
        }
        // A concurrent caller may cancel while the synchronous stat runs.
        try Task.checkCancellation()
        var setsChanged = false
        if failedDownloads.contains(download) {
            failedDownloads.remove(download)
            setsChanged = true
        }
        if activeDownloads.contains(download) {
            activeDownloads.remove(download)
            setsChanged = true
        }
        if !finishedDownloads.contains(download) {
            finishedDownloads.insert(download)
            setsChanged = true
        }
        if download.isFailed { download.isFailed = false }
        if download.isActive { download.isActive = false }
        if !download.isFinishedDownloading { download.isFinishedDownloading = true }
        if !download.isFinishedProcessing { download.isFinishedProcessing = true }
        if download.isUpdatingInstalledArtifact { download.isUpdatingInstalledArtifact = false }
        // A successful retry supersedes every previous terminal error,
        // including local-copy and standalone-finish failures.
        download.downloadProgress = .completed(
            destinationLocation: download.localDestination,
            etag: download.lastDownloadedETag,
            error: nil
        )
        if let importable = download as? ImportableDownloadable {
            importable.lastImportError = nil
            importable.importProgress = nil
            importable.importStatusText = nil
        }
        if setsChanged {
            refreshPublishedDownloadState()
        }
    }

    @DownloadActor
    private func publishProcessingFailure(
        _ error: Error,
        for download: Downloadable,
        statusText: String = "Saving download metadata failed"
    ) async {
        await MainActor.run { [weak self] in
            if let importable = download as? ImportableDownloadable {
                importable.lastImportError = error
                importable.importProgress = nil
                importable.importStatusText = statusText
            }
            self?.failedDownloads.insert(download)
            self?.activeDownloads.remove(download)
            self?.finishedDownloads.remove(download)
            download.isFailed = true
            download.isActive = false
            download.isFinishedDownloading = false
            download.isFinishedProcessing = true
            download.isUpdatingInstalledArtifact = false
            download.downloadProgress = .completed(
                destinationLocation: download.localDestination,
                etag: download.lastDownloadedETag,
                error: error
            )
        }
        clearDownloadStatusObservers(forDownloadID: download.id)
    }
    
    enum RemoteModificationCheckResult: Sendable {
        case available(modified: Bool, modifiedAt: Date?, etag: String?)
        case unavailable
    }

    /// Checks if file at given URL is modified.
    /// Using "Last-Modified" header value to compare it with given date.
    @DownloadActor
    public func checkFileModifiedAt(download: Downloadable) async -> (Bool, Date?, String?) {
        switch await checkRemoteModification(for: download) {
        case let .available(modified, modifiedAt, etag):
            return (modified, modifiedAt, etag)
        case .unavailable:
            return (false, nil, nil)
        }
    }

    @DownloadActor
    func checkRemoteModification(
        for download: Downloadable
    ) async -> RemoteModificationCheckResult {
        guard !Task.isCancelled, !isPausedForBackgrounding else { return .unavailable }
        let generation = remoteModificationGeneration
        let id = UUID()
        let task = Task { @DownloadActor in
            await self.performRemoteModificationCheck(for: download)
        }
        remoteModificationTasks[id] = (download.id, task)
        defer { remoteModificationTasks[id] = nil }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, !task.isCancelled, !isPausedForBackgrounding,
              remoteModificationGeneration == generation else { return .unavailable }
        return result
    }

    @DownloadActor
    private func performRemoteModificationCheck(
        for download: Downloadable
    ) async -> RemoteModificationCheckResult {
        await download.waitForDownloadMetadata()
        guard !Task.isCancelled, !isPausedForBackgrounding else { return .unavailable }
        var request = URLRequest(url: download.url)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            guard let httpURLResponse = response as? HTTPURLResponse,
                  httpURLResponse.statusCode == 200 else {
                return .unavailable
            }

            let etag = httpURLResponse.value(forHTTPHeaderField: "ETag")
            let remoteModifiedAt = httpURLResponse
                .value(forHTTPHeaderField: "Last-Modified")
                .flatMap(parseHTTPDate)
            let localModificationDate = (try? download.localDestination.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? nil
            let metadataBaseline = await MainActor.run {
                download.lastModifiedAt ?? download.lastDownloaded
            }
            let baseline = metadataBaseline ?? localModificationDate ?? Date(timeIntervalSince1970: 0)
            let lastDownloadedETag = await MainActor.run {
                download.lastDownloadedETag
            }

            if let remoteModifiedAt, remoteModifiedAt > baseline {
                return .available(
                    modified: true,
                    modifiedAt: remoteModifiedAt,
                    etag: etag
                )
            }

            if let etag {
                // A remote validator can establish equality only when the
                // installed artifact has a validator to compare with it.
                // Otherwise treating the response as unchanged would attach
                // the remote identity to unverified local bytes.
                guard let lastDownloadedETag else {
                    return .available(
                        modified: true,
                        modifiedAt: nil,
                        etag: etag
                    )
                }
                if etag != lastDownloadedETag {
                    return .available(
                        modified: true,
                        modifiedAt: nil,
                        etag: etag
                    )
                }
            }

            return .available(
                modified: false,
                modifiedAt: remoteModifiedAt,
                etag: etag
            )
        } catch {
            return .unavailable
        }
    }
}
