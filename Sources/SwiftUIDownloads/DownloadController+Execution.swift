import Foundation
import SwiftUI
import Combine
import BackgroundAssets
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif


extension DownloadController {
    @DownloadActor
    func admit(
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
    func markRejectedDownload(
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
    func hasPendingCompletionMetadataRetry(for id: DownloadOperationKey) -> Bool {
        completionMetadataRetryDownloadIDs.contains(id)
    }

    @DownloadActor
    func currentWork(for key: DownloadOperationKey) -> ProcessingTaskRecord? {
        // A transfer owns its finish phase; recovery likewise owns its processor.
        // Prefer the enclosing producer so a join includes its entire lifetime.
        downloadTasks[key] ?? checksumRecoveryTasks[key] ?? processingTasks[key]
    }

    @DownloadActor
    func joinCurrentWorkIfNeeded(
        for key: DownloadOperationKey,
        deferringSilentUpdateChecks: Bool = false
    ) async -> Bool {
        guard let work = currentWork(for: key) else { return false }
        if deferringSilentUpdateChecks && work.isSilentUpdate { return true }
        _ = await work.completion.wait()
        return true
    }

    @DownloadActor
    func performCompatibleReplay(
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
    func mirrorTerminalState(
        from owner: Downloadable,
        to replay: Downloadable
    ) async {
        await DownloadReplayObservation.copyState(from: owner, to: replay)
    }

    struct LocalArtifactValidationSnapshot: Sendable {
        let receiptValidation: InstalledArtifactReceiptValidationResult?
        let isAdmissible: Bool
        let hasProcessableLocalArtifact: Bool
        let hasTransientReceiptError: Bool
    }

    @DownloadActor
    func validatePendingReceipt(
        for download: Downloadable
    ) -> InstalledArtifactReceiptValidationResult? {
        guard let pendingReceipt = pendingInstalledArtifactReceipts[download.id] else {
            return nil
        }
        return download.validateInstalledArtifact(pendingReceipt.receipt)
    }

    @DownloadActor
    func inspectLocalArtifact(
        for download: Downloadable
    ) -> LocalArtifactValidationSnapshot {
        let localDestinationExists = FileManager.default.fileExists(
            atPath: download.localDestination.path
        )
        let compressedArtifactExists = download.localArchive != nil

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
    func clearDownloadStatusObservers(forDownloadID downloadID: DownloadOperationKey) {
        guard let cancellables = downloadStatusCancellables.removeValue(forKey: downloadID) else {
            return
        }
        cancellables.forEach { $0.cancel() }
    }

    @DownloadActor
    func resetDownloadStatusObservers(for download: Downloadable) {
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
    func runSingleDownloadAttempt(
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
    func ensureDownloaded(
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
        if assuredDownloads.contains(download) && !failedDownloads.contains(download),
           await !hasPendingCompletionMetadataRetry(for: download.id) {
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
                    runSilently: runSilently,
                    importedWithoutRetainedSource: importedWithoutRetainedSource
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
            replacing: nil
        )
    }

    @DownloadActor
    func performManagedDownload(
        _ download: Downloadable,
        etag: String? = nil,
        remoteModifiedAt: Date? = nil,
        updatesRemoteModifiedAt: Bool = false,
        replacing installedReceipt: InstalledArtifactReceipt?
    ) async {
        let isSilentUpdate = installedReceipt != nil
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
                    replacing: installedReceipt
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
                    replacing: installedReceipt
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
        })
    }

    @DownloadActor
    func performDownload(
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
                && $0.state == .running
        }) != nil {
            // Active task exists.
            if isSilentUpdate {
                await restoreInstalledStateAfterSilentUpdateFailure(download)
            } else {
                let conflictError = URLError(.resourceUnavailable)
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
                        error: conflictError
                    )
                }
                clearDownloadStatusObservers(forDownloadID: download.id)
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
                let nanoseconds = DownloadRetryPolicy.retrySleepNanoseconds(
                    forDelaySeconds: delaySeconds
                )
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
    func cancelUnownedSessionTasks(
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
    func cancelOwnedDownloadWork(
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
    func performBackgroundCancellation(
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
    func performForegroundRecovery(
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
    func clearProcessingTask(
        forDownloadID downloadID: DownloadOperationKey,
        processingTaskID: UUID
    ) {
        guard processingTasks[downloadID]?.id == processingTaskID else { return }
        processingTasks[downloadID] = nil
    }

    @DownloadActor
    func clearChecksumRecoveryTask(
        forDownloadID downloadID: DownloadOperationKey,
        taskID: UUID
    ) {
        guard checksumRecoveryTasks[downloadID]?.id == taskID else { return }
        checksumRecoveryTasks[downloadID] = nil
        checksumRecoveriesReadyForProcessing.remove(downloadID)
        checksumRedownloadAttempted.remove(downloadID)
    }

    @MainActor
    func updateCheckIsDue(for download: Downloadable) -> Bool {
        guard let lastCheck = download.lastCheckedETagAt else { return true }
        return lastCheck.distance(to: Date()) > 2 * 60 * 60
    }

    @DownloadActor
    func resumeInterruptedSilentUpdate(for download: Downloadable) async {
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
    func clearDeferredSilentUpdateTask(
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
    func scheduleDeferredSilentUpdateCheck(for download: Downloadable) {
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
    func performRemoteUpdateCheckAndUpdate(
        for download: Downloadable,
        runSilently: Bool,
        importedWithoutRetainedSource: Bool = false,
        expectedDeferredTaskID: UUID? = nil
    ) async {
        guard !Task.isCancelled, !isPausedForBackgrounding else { return }
        if let expectedDeferredTaskID,
           deferredSilentUpdateTasks[download.id]?.id != expectedDeferredTaskID {
            return
        }
        // Capture the locally verified generation before HEAD can suspend.
        let installedReceipt: InstalledArtifactReceipt?
        if runSilently {
            guard let receipt = try? download.metadataStore.installedArtifactReceipt(
                sourceURL: download.url, destinationURL: download.localDestination
            ) else { return }
            installedReceipt = receipt
        } else {
            installedReceipt = nil
        }
        switch await checkRemoteModification(
            for: download, importedWithoutRetainedSource: importedWithoutRetainedSource
        ) {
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
                    guard !Task.isCancelled else { return }
                    if let installedReceipt {
                        do { try download.requireInstalledIdentity(installedReceipt) }
                        catch { return }
                    }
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
                if let installedReceipt {
                    let ready = await MainActor.run {
                        download.isFinishedProcessing && !download.isFailed
                    }
                    guard ready, !Task.isCancelled, !isPausedForBackgrounding else { return }
                    do { try download.requireInstalledIdentity(installedReceipt) }
                    catch { return }
                }
                await self.performManagedDownload(
                    download,
                    updatesRemoteModifiedAt: true,
                    replacing: installedReceipt
                )
            }
        case .unavailable:
            break
        }
    }

    @DownloadActor
    func markDownloadCancelled(_ download: Downloadable, error: Error = CancellationError()) async {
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
    func restoreInstalledStateAfterSilentUpdateFailure(_ download: Downloadable) async {
        // A failed refresh is silent only while an installation still exists.
        // An installed candidate awaiting metadata persistence has a newer
        // receipt than the one in the durable store.
        do {
            let receipt = try pendingInstalledArtifactReceipts[download.id]?.receipt
                ?? download.metadataStore.installedArtifactReceipt(
                    sourceURL: download.url, destinationURL: download.localDestination
                )
            guard let receipt else {
                throw DownloadFinalCompletionSourceChanged(url: download.localDestination)
            }
            try download.requireInstalledIdentity(receipt)
        } catch let error as DownloadFinalCompletionSourceChanged {
            await publishProcessingFailure(error, for: download, statusText: "Installed download changed")
            return
        } catch {
            // Temporary read failures (including Data Protection) cannot
            // establish that the installation disappeared.
        }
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
    func discardTransferredCandidate(_ transferResult: DownloadTransferResult?, for download: Downloadable) {
        guard let candidateURL = transferResult?.destinationLocation,
              candidateURL != download.localDestination else { return }
        activeTransferStagingURLs.remove(candidateURL)
        try? FileManager.default.removeItemIfPresent(at: candidateURL)
    }

    @DownloadActor
    func removeAllLocalArtifacts(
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

}
