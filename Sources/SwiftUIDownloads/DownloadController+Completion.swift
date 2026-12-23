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
    func discardTransferredFileURL(_ transferredFileURL: URL?, for download: Downloadable) {
        guard let transferredFileURL,
              transferredFileURL != download.localDestination else { return }
        activeTransferStagingURLs.remove(transferredFileURL)
        try? FileManager.default.removeItemIfPresent(at: transferredFileURL)
    }

    @DownloadActor
    func clearSilentUpdateFlagIfNeeded(_ download: Downloadable) async {
        await MainActor.run { [weak self] in
            guard download.isUpdatingInstalledArtifact else { return }
            download.isUpdatingInstalledArtifact = false
            self?.refreshPublishedDownloadState()
        }
    }

    @DownloadActor
    func finishDownloadedFile(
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
    func retryDownloadAfterChecksumFailure(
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
    func finishDownloadBody(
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
    func markDownloadAsProcessed(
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
    func publishSuccessfulCompletion(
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
    func publishProcessingFailure(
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
    func performRemoteModificationCheck(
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
