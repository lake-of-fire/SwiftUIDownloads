import SwiftUI

public struct DownloadProgress: View {
    @ObservedObject var download: Downloadable
    @ObservedObject private var downloadController = DownloadController.shared
    let retryAction: (() async throws -> Void)
    let redownloadAction: (() async throws -> Void)
    
    private var displayName: String {
        return download.name
    }

    private var statusText: String {
        if isFailed {
            if let message = download.failureMessage, !message.isEmpty {
                return "Error: \(message)"
            }
            return "Failed"
        }
        if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact {
            return "Installed"
        }
        switch download.downloadProgress {
        case .downloading(let progress):
            return DownloadProgressMetrics.statusText(for: progress)
        case .waitingForResponse:
            return "Waiting for response from server…"
        case .completed(let destinationLocation, _, let error):
            if let error = error {
                return "Error: \(error.localizedDescription)"
            } else if destinationLocation != nil {
                if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact {
                    return "Installed"
                } else {
                    if let importable = download as? ImportableDownloadable,
                       let status = importable.importStatusText {
                        return status
                    }
                    return "Installing…"
                }
            }
        default:
            break
        }
        return download.isUpdatingInstalledArtifact ? "Updating…" : ""
    }
    
    private var isFailed: Bool {
        if download.isFailed {
            return true
        }
        if downloadController.failedDownloads.contains(download) {
            return true
        }
        switch download.downloadProgress {
        case .completed(_, _, let urlError):
            return urlError != nil
        default:
            return false
        }
    }
    
    private enum ProgressStyle {
        case none
        case indeterminate
        case determinate(Double)
    }
    
    private var progressStyle: ProgressStyle {
        if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact {
            return .none
        }
        switch download.downloadProgress {
        case .downloading(let progress):
            if let fraction = DownloadProgressMetrics.determinateFraction(for: progress) {
                return .determinate(fraction)
            }
            return .indeterminate
        case .completed(let destinationLocation, _, let error):
            guard destinationLocation != nil, error == nil else { return .none }
            if let importable = download as? ImportableDownloadable,
               let importProgress = importable.importProgress,
               importProgress.isFinite {
                return .determinate(importProgress)
            }
            return .indeterminate
        default:
            return .indeterminate
        }
    }
    
    private var shouldShowProgress: Bool {
        if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact {
            return false
        }
        return !isFailed
    }
    
    private var fractionCompleted: Double {
        if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact {
            return 1.0
        }
        switch download.downloadProgress {
        case .downloading(let progress):
            return progress.fractionCompleted
        case .completed(let destinationLocation, _, let error):
            if destinationLocation != nil && error == nil {
                if let importable = download as? ImportableDownloadable,
                   let importProgress = importable.importProgress,
                   importProgress.isFinite {
                    return importProgress
                }
                return 1.0
            }
            return 0
        default:
            return 0
        }
    }
    
    public var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if isFailed {
                Image(systemName: "exclamationmark.circle")
                    .foregroundColor(.red)
                    .font(.title)
            } else if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact {
                Image(systemName: "checkmark.circle")
                    .foregroundColor(.green)
                    .font(.title)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.caption)
                if shouldShowProgress {
                    switch progressStyle {
                    case .determinate(let progress):
                        ProgressView(value: progress.isFinite ? min(max(progress, 0), 1) : 0)
                            .progressViewStyle(.linear)
                            .frame(height: 5)
                            .clipShape(Capsule())
                    default:
                        ProgressView()
                            .progressViewStyle(.linear)
                            .frame(height: 5)
                            .clipShape(Capsule())
                    }
                }
                Text(statusText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(isFailed ? .red : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isFailed {
                Button("Retry") {
                    Task { @MainActor in
                        try? await retryAction()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            if download.isFinishedProcessing && !download.isUpdatingInstalledArtifact && !isFailed {
                Menu {
                    Button {
                        Task { @MainActor in
                            try? await redownloadAction()
                        }
                    } label: {
                        Label("Redownload", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .tint(.secondary)
            }
        }
    }
    
    public init(download: Downloadable, retryAction: @escaping (() async throws -> Void), redownloadAction: @escaping (() async throws -> Void)) {
        self.download = download
        self.retryAction = retryAction
        self.redownloadAction = redownloadAction
    }
}

public struct ActiveDownloadsList: View {
    @ObservedObject private var downloadController = DownloadController.shared
    
    public var body: some View {
        let downloads = downloadController.unfinishedDownloadsIncludingImports
        ScrollView {
            LazyVStack {
                ForEach(downloads.indices, id: \.self) { index in
                    let download = downloads[index]
                    DownloadProgress(download: download, retryAction: {
                        Task { @MainActor in
                            await downloadController.ensureDownloaded([download])
                        }
                    }, redownloadAction: {
                        Task { @MainActor in
                            await downloadController.download(download)
                        }
                    })
                    .padding(.horizontal, 12)
                    if index < downloads.count - 1 {
                        Divider()
                            .padding(.horizontal, 6)
                    }
                }
            }
            .padding(.bottom, 6)
        }
    }
    
    public init() {
    }
}

public struct ActiveDownloadsBox: View {
    let title: String
    
    @ScaledMetric(relativeTo: .body) private var listHeight = 105
    
    @AppStorage("ActiveDownloadsBox.isExpanded") private var isExpanded = true
    
    public var body: some View {
        downloadsBox
            .background(.regularMaterial)
    }

    private var downloadsBox: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 12)
                    Text(title)
                        .font(.headline)
                        .bold()
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, isExpanded ? 6 : 8)

            if isExpanded {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    ActiveDownloadsList()
                        .frame(maxHeight: listHeight)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
        }
    }
    
    public init(title: String) {
        self.title = title
    }
}

public struct DownloadProgressView: View {
    private let size: CGFloat // Size parameter for circle, path, and stop image
    @ObservedObject private var downloadable: Downloadable
    @Binding var downloadURLs: [String]

    public init(size: CGFloat, downloadable: Downloadable, downloadURLs: Binding<[String]>) {
        self.size = size
        self.downloadable = downloadable
        _downloadURLs = downloadURLs
    }

    public var body: some View {
        InnerDownloadProgressView(
            size: size,
            downloadable: downloadable,
            fractionCompleted: DownloadProgressMetrics.determinateFraction(for: downloadable.downloadProgress),
            downloadURLs: $downloadURLs
        )
    }
}

public struct DownloadButton: View {
    @ObservedObject var downloadable: Downloadable
    @Binding var downloadURLs: [String]
    let text: String
    let downloadAction: ((Downloadable) async -> Void)?
    
    @ScaledMetric(relativeTo: .caption) private var downloadButtonHorizontalPadding = 8
    
    public init(downloadable: Downloadable, downloadURLs: Binding<[String]> = .constant([]), text: String = "Download", downloadAction: ((Downloadable) async -> Void)? = nil) {
        self.downloadable = downloadable
        _downloadURLs = downloadURLs
        self.text = text
        self.downloadAction = downloadAction
    }
    
    @ViewBuilder private var button: some View {
        Button(action: {
            downloadURLs = Array(Set(downloadURLs).union(Set([downloadable.id.taskDescription])))
            if let downloadAction = downloadAction {
                Task {
                    await downloadAction(downloadable)
                }
            }
        }) {
            Text(text)
                .padding(.horizontal, downloadButtonHorizontalPadding)
                .padding(.vertical, 2)
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(.primary, lineWidth: 1)
                }
        }
#if os(macOS)
        .buttonStyle(.plain)
#endif
    }
    
    public var body: some View {
        Group {
            if #available(iOS 16, macOS 14, *) {
                button
                    .buttonBorderShape(.capsule)
            } else {
                button
            }
        }
//#if os(iOS)
//        .textCase(.uppercase)
//#endif
    }
}

struct CancelDownloadButton: View {
    @ObservedObject var downloadable: Downloadable
    @Binding var downloadURLs: [String]
    
    public init(downloadable: Downloadable, downloadURLs: Binding<[String]>) {
        self.downloadable = downloadable
        _downloadURLs = downloadURLs
    }
    
    public var body: some View {
        Button(role: .cancel, action: {
            Task { @MainActor in
                downloadURLs = Array(Set(downloadURLs).subtracting(Set([downloadable.id.taskDescription])))
                await DownloadController.shared.cancelInProgressDownload(downloadable)
            }
        }) {
            Text("Cancel")
        }
        .buttonStyle(.borderless)
    }
}
    
public struct FailureMessagesButton: View {
    var messages: [String]?
    
    public init(messages: [String]? = nil) {
        self.messages = messages
    }
    
    public var body: some View {
        Group {
            if let messages = messages, !messages.isEmpty {
                Menu {
                    ForEach(messages, id: \.self) { message in
                        Text(message)
                    }
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
            }
        }
    }
}

struct InnerDownloadProgressView: View {
    let size: CGFloat // Size parameter for circle, path, and stop image
    let downloadable: Downloadable
    let fractionCompleted: Double?
    @Binding var downloadURLs: [String]

    public var body: some View {
        Button(action: {
            Task {
                downloadURLs = Array(Set(downloadURLs).subtracting(Set([downloadable.id.taskDescription])))
                await DownloadController.shared.cancelInProgressDownload(downloadable)
            }
        }) {
            ZStack {
                Color.init(white: 1, opacity: 0.00000000001) // Clickability

                if let fractionCompleted, fractionCompleted.isFinite {
                    let radius = size / 2 - size / 20
                    Path { path in
                        path.addArc(center: CGPoint(x: size / 2, y: size / 2), radius: radius, startAngle: Angle(degrees: 0), endAngle: Angle(degrees: 360), clockwise: false)
                    }
                    .stroke(style: StrokeStyle(lineWidth: size / 7, lineCap: .round, lineJoin: .round))
                    .foregroundColor(.gray)
                    .opacity(0.5)
                    .frame(width: size, height: size) // Use the size parameter

                    Path { path in
                        let startAngle = Angle(degrees: 0)
                        let endAngle = Angle(degrees: 360 * min(max(fractionCompleted, 0.0), 1.0))
                        path.addArc(center: CGPoint(x: size / 2, y: size / 2), radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
                    }
                    .stroke(style: StrokeStyle(lineWidth: size / 7, lineCap: .round, lineJoin: .round))
                    .foregroundColor(.accentColor)
                    .frame(width: size, height: size) // Use the size parameter
                    .rotationEffect(Angle(degrees: -90))
                    .animation(.linear, value: fractionCompleted)
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .allowsHitTesting(false)
                }

//                Image(systemName: "stop.fill")
//                    .resizable()
//                    .aspectRatio(contentMode: .fit)
//                    .padding(8)
            }
            .frame(width: size, height: size) // Use the size parameter
        }
        .buttonStyle(.borderless)
    }
}

public struct HidingDownloadButton: View {
    @ObservedObject var downloadable: Downloadable
    @Binding var downloadURLs: [String]
    let downloadText: String
    let downloadedText: String?
    let downloadAction: ((Downloadable) async -> Void)?
    
    @State private var downloadExistedOnDisk = false
    
    @ObservedObject private var downloadController = DownloadController.shared
    @ScaledMetric(relativeTo: .caption) private var downloadProgressSize: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var downloadedRadius: CGFloat = 3
    @ScaledMetric(relativeTo: .body) private var downloadButtonHorizontalPadding = 8
    
    public init(downloadable: Downloadable, downloadURLs: Binding<[String]> = .constant([]), downloadText: String = "Download", downloadedText: String? = nil, downloadAction: ((Downloadable) async -> Void)? = nil) {
        self.downloadable = downloadable
        _downloadURLs = downloadURLs
        self.downloadText = downloadText
        self.downloadedText = downloadedText
        self.downloadAction = downloadAction
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            if downloadExistedOnDisk, let downloadedText = downloadedText {
                Text(downloadedText)
                    .padding(.horizontal, downloadButtonHorizontalPadding)
                    .padding(.vertical, 2)
                    .overlay {
                        RoundedRectangle(cornerRadius: downloadedRadius)
                            .stroke(.secondary, lineWidth: 1)
                    }
                    .foregroundStyle(.secondary)
            } else if !downloadExistedOnDisk {
                if downloadable.isActive {
                    DownloadProgressView(size: downloadProgressSize, downloadable: downloadable, downloadURLs: $downloadURLs)
                    CancelDownloadButton(downloadable: downloadable, downloadURLs: $downloadURLs)
                        .foregroundStyle(.secondary)
                } else if !downloadable.isFinishedDownloading {
                    DownloadButton(downloadable: downloadable, downloadURLs: $downloadURLs, text: downloadText, downloadAction: downloadAction)
                    //                    .onChange(of: viewModel.selectedDownloadable) { downloadable in
                    //                    }
                }
            }
        }
        .task { @MainActor in
            await refreshDownloadable()
        }
        .onChange(of: downloadable.isFinishedDownloading) { _ in
            Task { @DownloadActor in
                await refreshDownloadable()
            }
        }
    }
    
    @MainActor
    private func refreshDownloadable() async {
        let hasAdmissibleArtifact = await Task.detached(priority: .utility) {
            downloadable.isReadyForImmediateLocalRead()
        }.value
        // A retained payload can be useful for diagnosis/retry after a
        // processing failure, but it is not a successful downloaded state.
        let isUsableDownload = hasAdmissibleArtifact && !downloadable.isFailed
        downloadExistedOnDisk = isUsableDownload
        downloadable.isFinishedDownloading = isUsableDownload
    }
}

public struct DownloadControls: View {
    @ObservedObject var downloadable: Downloadable
    @Binding var downloadURLs: [String]
    
    @ObservedObject private var downloadController = DownloadController.shared
    @ScaledMetric(relativeTo: .caption) private var downloadProgressSize: CGFloat = 20
    
    public init(downloadable: Downloadable, downloadURLs: Binding<[String]>) {
        self.downloadable = downloadable
        _downloadURLs = downloadURLs
    }
    
    public var body: some View {
        Group {
            if let humanizedFileSize = downloadable.humanizedFileSize {
                Text(humanizedFileSize)
                    .bold()
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if downloadable.isActive {
                DownloadProgressView(size: downloadProgressSize, downloadable: downloadable, downloadURLs: $downloadURLs)
                CancelDownloadButton(downloadable: downloadable, downloadURLs: $downloadURLs)
                    .foregroundStyle(.secondary)
            } else if downloadable.isFinishedDownloading {
                modelDeleteButton
            } else {
                DownloadButton(downloadable: downloadable, downloadURLs: $downloadURLs)
                    .buttonStyle(.borderedProminent)
                //                    .onChange(of: viewModel.selectedDownloadable) { downloadable in
                //                    }
                
                FailureMessagesButton(messages: downloadController.failureMessages)
            }
        }
    }
    
    private var modelDeleteButton: some View {
        Button {
            Task { @MainActor in
                downloadURLs = Array(
                    Set(downloadURLs).subtracting(Set([downloadable.id.taskDescription]))
                ).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                _ = try? await downloadController.delete(download: downloadable)
            }
        } label: {
            Image(systemName: "trash")
                .font(.caption)
        }
        .buttonStyle(.borderless)
        .tint(.secondary)
    }
}
//struct DownloadProgressView_Previews: PreviewProvider {
//    static var previews: some View {
//        Text("hi")
////            .previewLayout(.sizeThatFits)
//    }
//}
//
//#Preview {
//    Text("hiuyiui2")
//}
//#Preview("Download in Progress") {
////    InnerDownloadProgressView(size: 100, url: URL(string: "https://example.example")!, fractionCompleted: 0.6)
//    Text("hiuyiui")
//}
