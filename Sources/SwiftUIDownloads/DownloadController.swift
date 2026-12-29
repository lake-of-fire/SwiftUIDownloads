import Foundation
import SwiftUI
import Combine
import BackgroundAssets
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif


enum DownloadAttemptExecutionError: LocalizedError {
    case completedStateMissing(url: URL)

    var errorDescription: String? {
        switch self {
        case .completedStateMissing(let url):
            return "Download finished without a terminal state" + downloadErrorLocationDescription(url)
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

final class DownloadAttemptTerminalWaiter: @unchecked Sendable {
    let lock = NSLock()
    let url: URL
    let lastModified: @Sendable () -> Date?
    let finalResponseURL: @Sendable () -> URL?
    var continuation: CheckedContinuation<DownloadTransferResult, Error>?
    var cancellable: AnyCancellable?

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

    func finish(_ result: Result<DownloadTransferResult, Error>) {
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
    struct ProcessingTaskRecord {
        let id: UUID
        let task: Task<Void, Never>
        let completion: DownloadWorkCompletion
        var isSilentUpdate = false
    }
    struct SuccessfulDownloadMetadata: Sendable {
        let downloadedAt: Date
        let etag: String?
        let remoteModifiedAt: Date?
        let checkedAt: Date?
    }
    struct PendingInstalledArtifactReceipt: Sendable {
        let receipt: InstalledArtifactReceipt
        let successfulDownloadMetadata: SuccessfulDownloadMetadata?
    }
    enum DownloadAdmission {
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

    var observation: NSKeyValueObservation?
    var cancellables = Set<AnyCancellable>()
    var downloadStatusCancellables = [DownloadOperationKey: Set<AnyCancellable>]()
    var processingTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    var checksumRecoveryTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    var downloadTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    var deferredSilentUpdateTasks = [DownloadOperationKey: ProcessingTaskRecord]()
    var interruptedSilentUpdates = Set<DownloadOperationKey>()
    var remoteModificationTasks = [UUID: (
        key: DownloadOperationKey, task: Task<RemoteModificationCheckResult, Never>
    )]()
    enum AppLifecycleIntent: Equatable, Sendable {
        case foreground
        case background
    }

    struct LifecycleTransitionState {
        var latestGeneration: UInt64 = 0
        var latestIntent: AppLifecycleIntent = .foreground
        var latestBackgroundGeneration: UInt64 = 0
        var lastExecutedGeneration: UInt64 = 0
        var lastExecutedIntent: AppLifecycleIntent?
        var drainTask: Task<Void, Never>?
        var activeForegroundResumeTask: Task<Void, Never>?
    }

    var remoteModificationChecksPaused = false
    var remoteModificationGeneration: UInt64 = 0
    let lifecycleTransitionLock = NSLock()
    var lifecycleTransitionState = LifecycleTransitionState()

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
    var downloadAttemptIDs = [DownloadOperationKey: UUID]()
    var activeTransferStagingURLs = Set<URL>()
    var checksumRecoveriesReadyForProcessing = Set<DownloadOperationKey>()
    var checksumRedownloadAttempted = Set<DownloadOperationKey>()
    var completionMetadataRetryDownloadIDs = Set<DownloadOperationKey>()
    var pendingInstalledArtifactReceipts = [
        DownloadOperationKey: PendingInstalledArtifactReceipt
    ]()
    var admittedDownloads = [DownloadOperationKey: Downloadable]()
    let session: URLSession
    let attemptExecutor: DownloadAttemptExecutor?
    let retryPolicyProvider: @Sendable () -> DownloadRetryPolicy
    let retrySleeper: @Sendable (UInt64) async throws -> Void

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

    func configureStateObservers() {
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
    func refreshPublishedDownloadState() {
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

    func configureAppLifecycleObservers() {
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

    func currentLifecycleIntent() -> AppLifecycleIntent {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        return lifecycleTransitionState.latestIntent
    }

    func currentLifecycleState() -> (generation: UInt64, intent: AppLifecycleIntent) {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        return (lifecycleTransitionState.latestGeneration, lifecycleTransitionState.latestIntent)
    }

    @DownloadActor
    func takeNextLifecycleTransition() -> (generation: UInt64, intent: AppLifecycleIntent)? {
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

    func registerActiveForegroundResumeTask(
        _ task: Task<Void, Never>
    ) -> Bool {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        lifecycleTransitionState.activeForegroundResumeTask = task
        return lifecycleTransitionState.latestIntent == .background
    }

    func clearActiveForegroundResumeTask() {
        lifecycleTransitionLock.lock()
        defer { lifecycleTransitionLock.unlock() }
        lifecycleTransitionState.activeForegroundResumeTask = nil
    }

    func beginDirectLifecycleIntent(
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

    func recordCompletedLifecycleIntent(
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

    func recordCompletedForegroundLifecycleIntent(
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
    func cancelInFlightWorkImmediatelyForBackgroundIntent() {
        guard currentLifecycleIntent() == .background else { return }
        _ = captureAndCancelBackgroundWork()
    }

    @DownloadActor
    func captureAndCancelBackgroundWork() -> (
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
    func drainAppLifecycleTransitions() async {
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
    static let maxAllowedDelaySeconds: Double = 86_400.0

    let maxAttempts: Int
    let initialDelaySeconds: Double
    let maxDelaySeconds: Double
    let jitterFraction: Double
    let maxServerRetryAfterSeconds: Double

    static var `default`: DownloadRetryPolicy {
        fromEnvironment(ProcessInfo.processInfo.environment)
    }

    static func fromEnvironment(_ env: [String: String]) -> DownloadRetryPolicy {
        func finiteDouble(_ key: String, defaultValue: Double) -> Double {
            guard let raw = env[key], let value = Double(raw), value.isFinite else {
                return defaultValue
            }
            return value
        }

        let attempts = max(1, Int(env["MANABI_DOWNLOAD_MAX_ATTEMPTS"] ?? "") ?? 3)
        let initialDelay = min(
            maxAllowedDelaySeconds,
            max(0.05, finiteDouble("MANABI_DOWNLOAD_INITIAL_RETRY_DELAY_SECONDS", defaultValue: 0.7))
        )
        let maxDelay = min(
            maxAllowedDelaySeconds,
            max(initialDelay, finiteDouble("MANABI_DOWNLOAD_MAX_RETRY_DELAY_SECONDS", defaultValue: 6.0))
        )
        let jitter = min(
            max(finiteDouble("MANABI_DOWNLOAD_RETRY_JITTER_FRACTION", defaultValue: 0.35), 0),
            1
        )
        let maxRetryAfter = min(
            maxAllowedDelaySeconds,
            max(maxDelay, finiteDouble("MANABI_DOWNLOAD_MAX_SERVER_RETRY_AFTER_SECONDS", defaultValue: 120.0))
        )
        return DownloadRetryPolicy(
            maxAttempts: attempts,
            initialDelaySeconds: initialDelay,
            maxDelaySeconds: maxDelay,
            jitterFraction: jitter,
            maxServerRetryAfterSeconds: maxRetryAfter
        )
    }

    static func retrySleepNanoseconds(forDelaySeconds seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let nanoseconds = seconds * 1_000_000_000
        let maxRepresentable = Double(UInt64.max).nextDown
        guard nanoseconds.isFinite else { return UInt64(maxRepresentable) }
        return UInt64(min(nanoseconds, maxRepresentable))
    }

    func delayBeforeRetrySeconds(forAttempt attempt: Int) -> Double {
        guard attempt > 1 else { return 0 }
        let safeInitial = initialDelaySeconds.isFinite ? min(max(initialDelaySeconds, 0), Self.maxAllowedDelaySeconds) : 0
        let safeMax = maxDelaySeconds.isFinite ? min(max(maxDelaySeconds, safeInitial), Self.maxAllowedDelaySeconds) : safeInitial
        let safeJitter = jitterFraction.isFinite ? min(max(jitterFraction, 0), 1) : 0
        let exponent = Double(max(0, attempt - 2))
        let baseDelay = min(safeMax, safeInitial * pow(2.0, exponent))
        let safeBase = baseDelay.isFinite ? max(0, baseDelay) : safeMax
        let jitterMagnitude = safeBase * safeJitter
        let lower = max(0, safeBase - jitterMagnitude)
        let upper = min(Self.maxAllowedDelaySeconds, max(lower, safeBase + jitterMagnitude))
        return Double.random(in: lower...upper)
    }

    func retryDelaySeconds(forAttempt attempt: Int, error: Error) -> Double {
        let localDelay = delayBeforeRetrySeconds(forAttempt: attempt)
        let safeMaxRetryAfter = maxServerRetryAfterSeconds.isFinite
            ? min(max(maxServerRetryAfterSeconds, 0), Self.maxAllowedDelaySeconds)
            : Self.maxAllowedDelaySeconds
        let serverDelay = serverSuggestedRetryDelaySeconds(from: error)
            .flatMap { $0.isFinite && $0 > 0 ? min($0, safeMaxRetryAfter) : nil }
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

extension FileManager {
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
            // Preserve the legacy archive until its expanded replacement is verified.
            if let legacy = download.legacyBrotliURL, !download.hasVerifiedLocalDestinationChecksumMarker() {
                saveFiles.insert(legacy)
            }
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
        interruptedSilentUpdates.remove(download.id)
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
        if let legacy = download.cachedLegacyBrotliURL {
            try FileManager.default.removeItemIfPresent(at: legacy)
        }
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
