import SwiftUI
import UIKit
import CryptoKit

extension Color {
    /// DF Download Manager's brand purple (inherited from AB Download Manager).
    static let dfdm = Color(red: 0.537, green: 0.482, blue: 1.0)
}

struct ContentView: View {
    @EnvironmentObject private var manager: DownloadManager
    @AppStorage(AppSettings.appearanceKey) private var appearance: String = "system"
    @State private var showAdd = false
    @State private var showBrowser = false
    @State private var showSettings = false
    @State private var statusFilter: DownloadStatus? = nil
    @State private var categoryFilter: String? = nil
    @State private var searchText = ""
    @State private var shareItem: DownloadItem?
    @State private var vlcItem: DownloadItem?
    @State private var deleteItem: DownloadItem?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                filterBar
                list
            }
            .navigationTitle("DF Download Manager")
            .searchable(text: $searchText, prompt: "Search downloads")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { manager.resumeAll() } label: { Label("Resume all", systemImage: "play.circle") }
                        Button { manager.pauseAll() } label: { Label("Pause all", systemImage: "pause.circle") }
                        Divider()
                        Link(destination: URL(string: "https://github.com/c12n/DFDownloadManager-iOS")!) {
                            Label("DF Download Manager on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                        Button(role: .destructive) { manager.clearCompleted() } label: {
                            Label("Clear completed list", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Queue actions")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showBrowser = true } label: { Image(systemName: "globe") }
                        .accessibilityLabel("Built-in browser")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus.circle.fill") }
                        .foregroundStyle(Color.dfdm)
                        .accessibilityLabel("Add download")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if manager.totalSpeed > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.dfdm)
                        Text("Downloading at \(formatSpeed(manager.totalSpeed))")
                            .font(.footnote.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal).padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                }
            }
            .sheet(isPresented: $showAdd) { AddDownloadView() }
            .fullScreenCover(isPresented: $showBrowser) {
                BrowserView().environmentObject(manager)
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(item: $shareItem) { item in
                ShareSheet(url: manager.finalURL(for: item))
            }
            .sheet(item: $vlcItem) { item in
                DocumentOpener(url: manager.finalURL(for: item))
            }
            .alert("Delete this download?", isPresented: Binding(
                get: { deleteItem != nil },
                set: { if !$0 { deleteItem = nil } })) {
                Button("Delete", role: .destructive) {
                    if let deleteItem { manager.delete(deleteItem) }
                    deleteItem = nil
                }
                Button("Cancel", role: .cancel) { deleteItem = nil }
            } message: {
                Text(deleteItem?.status == .completed
                     ? "The finished file is removed too."
                     : "The partial download is removed.")
            }
        }
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .tint(Color.dfdm)
    }

    // MARK: Filters (the original's status + category filters)

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", symbol: "tray.full", selected: statusFilter == nil && categoryFilter == nil) {
                    statusFilter = nil; categoryFilter = nil
                }
                chip("Downloading", symbol: "arrow.down.circle", selected: statusFilter == .downloading) {
                    statusFilter = statusFilter == .downloading ? nil : .downloading
                }
                chip("Paused", symbol: "pause.circle", selected: statusFilter == .paused) {
                    statusFilter = statusFilter == .paused ? nil : .paused
                }
                chip("Completed", symbol: "checkmark.circle", selected: statusFilter == .completed) {
                    statusFilter = statusFilter == .completed ? nil : .completed
                }
                chip("Failed", symbol: "exclamationmark.circle", selected: statusFilter == .failed) {
                    statusFilter = statusFilter == .failed ? nil : .failed
                }
                Divider().frame(height: 22)
                ForEach(DownloadCategory.all) { category in
                    chip(category.name, symbol: category.symbol, selected: categoryFilter == category.name) {
                        categoryFilter = categoryFilter == category.name ? nil : category.name
                    }
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
        }
    }

    private func chip(_ title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selected ? Color.dfdm : Color(.secondarySystemBackground), in: Capsule())
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: Completed-download actions (long-press menu)

    private var vlcInstalled: Bool {
        UIApplication.shared.canOpenURL(URL(string: "vlc://")!)
    }

    private func isVideo(_ item: DownloadItem) -> Bool {
        if item.isHLS || item.categoryName == DownloadCategory.videos.name { return true }
        let videoExts: Set<String> = ["mp4", "mkv", "mov", "m4v", "webm", "avi", "ts",
                                      "m2ts", "mpg", "mpeg", "wmv", "flv", "3gp", "rmvb"]
        return videoExts.contains((item.filename as NSString).pathExtension.lowercased())
    }

    /// Opens the Files app at the file's location (the file lives in
    /// the app's Files-visible Downloads folder).
    private func openInFiles(_ item: DownloadItem) {
        let fileURL = manager.finalURL(for: item)
        let encoded = fileURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileURL.path
        if let filesURL = URL(string: "shareddocuments://\(encoded)") {
            UIApplication.shared.open(filesURL)
        }
    }

    private var filteredItems: [DownloadItem] {
        manager.items.filter { item in
            if let statusFilter, item.status != statusFilter { return false }
            if let categoryFilter, item.categoryName != categoryFilter { return false }
            if !searchText.isEmpty,
               !item.filename.localizedCaseInsensitiveContains(searchText),
               !item.host.localizedCaseInsensitiveContains(searchText) { return false }
            return true
        }
    }

    private var list: some View {
        Group {
            if manager.items.isEmpty {
                ContentUnavailableView("No downloads yet",
                                       systemImage: "arrow.down.circle",
                                       description: Text("Tap + to add a link, or the globe to browse and capture downloads with your login session. Files download in parts with multiple connections, like the original AB Download Manager."))
            } else if filteredItems.isEmpty {
                if searchText.isEmpty {
                    ContentUnavailableView("Nothing in this filter",
                                           systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("No downloads match the selected filter."))
                } else {
                    ContentUnavailableView.search(text: searchText)
                }
            } else {
                List {
                    ForEach(filteredItems) { item in
                        NavigationLink {
                            DownloadDetailView(itemID: item.id)
                        } label: {
                            DownloadRow(item: item)
                        }
                        .contextMenu {
                            if item.status == .completed {
                                Button {
                                    openInFiles(item)
                                } label: {
                                    Label("Open in Files", systemImage: "folder")
                                }
                                if isVideo(item) && vlcInstalled {
                                    Button {
                                        vlcItem = item
                                    } label: {
                                        Label("Open in VLC", systemImage: "play.rectangle")
                                    }
                                }
                                Button {
                                    shareItem = item
                                } label: {
                                    Label("Share", systemImage: "square.and.arrow.up")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    deleteItem = item
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { deleteItem = item } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .leading) {
                            if item.status == .downloading || item.status == .queued {
                                Button { manager.pause(item) } label: { Label("Pause", systemImage: "pause.fill") }
                                    .tint(.orange)
                            } else if item.status == .paused || item.status == .failed {
                                Button { manager.resume(item) } label: { Label("Resume", systemImage: "play.fill") }
                                    .tint(.green)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

// MARK: - Row

struct DownloadRow: View {
    let item: DownloadItem
    @EnvironmentObject private var manager: DownloadManager

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.category.symbol)
                .font(.title3)
                .foregroundStyle(Color.dfdm)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                SegmentProgressView(item: item)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            actionButton
        }
        .padding(.vertical, 4)
    }

    private var statusLine: String {
        if let phase = item.debridPhase, item.status == .downloading {
            return phase
        }
        switch item.status {
        case .queued: return "Queued · \(item.host)"
        case .downloading:
            var parts: [String] = []
            if item.isHLS {
                parts.append("HLS stream")
            } else if item.totalBytes > 0 {
                parts.append("\(formatBytes(item.effectiveDownloaded)) of \(formatBytes(item.totalBytes))")
            } else {
                parts.append(formatBytes(item.effectiveDownloaded) + " downloaded")
            }
            let speed = formatSpeed(item.speedBytesPerSec)
            if !speed.isEmpty { parts.append(speed) }
            let eta = formatETA(item.etaSeconds)
            if !eta.isEmpty { parts.append(eta) }
            if item.segments.count > 1 { parts.append("\(item.segments.count) parts") }
            return parts.joined(separator: " · ")
        case .paused:
            return item.totalBytes > 0
                ? "Paused · \(formatBytes(item.effectiveDownloaded)) of \(formatBytes(item.totalBytes))"
                : "Paused"
        case .completed:
            return "Completed · \(formatBytes(item.totalBytes)) · \(item.category.name)"
        case .failed:
            return item.errorMessage ?? "Failed"
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch item.status {
        case .downloading, .queued:
            Button { manager.pause(item) } label: {
                Image(systemName: "pause.circle.fill").font(.title2)
            }.buttonStyle(.plain).foregroundStyle(.orange)
            .accessibilityLabel("Pause \(item.filename)")
        case .paused:
            Button { manager.resume(item) } label: {
                Image(systemName: "play.circle.fill").font(.title2)
            }.buttonStyle(.plain).foregroundStyle(.green)
            .accessibilityLabel("Resume \(item.filename)")
        case .failed:
            Button { manager.retry(item) } label: {
                Image(systemName: "arrow.clockwise.circle.fill").font(.title2)
            }.buttonStyle(.plain).foregroundStyle(Color.dfdm)
            .accessibilityLabel("Retry \(item.filename)")
        case .completed:
            Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
        }
    }
}

/// The segmented progress bar: each part of the download gets its
/// own slice, filled by that part's progress (the original shows
/// per-part progress the same way).
struct SegmentProgressView: View {
    let item: DownloadItem

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 2) {
                if item.isHLS || item.segments.isEmpty {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.dfdm)
                                .frame(width: geo.size.width * item.fraction)
                        }
                } else if item.segments.count == 1 {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.dfdm)
                                .frame(width: geo.size.width * item.fraction)
                        }
                } else {
                    ForEach(Array(item.segments.enumerated()), id: \.offset) { _, seg in
                        Capsule()
                            .fill(Color(.tertiarySystemFill))
                            .overlay(alignment: .leading) {
                                GeometryReader { inner in
                                    Capsule().fill(Color.dfdm)
                                        .frame(width: inner.size.width * segmentFraction(seg))
                                }
                            }
                    }
                }
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Download progress")
        .accessibilityValue("\(Int(item.fraction * 100)) percent")
    }

    private func segmentFraction(_ seg: SegmentInfo) -> Double {
        guard seg.length > 0 else { return seg.displayDownloaded > 0 ? 1 : 0 }
        return min(1, Double(seg.displayDownloaded) / Double(seg.length))
    }
}

// MARK: - Add download (single + batch, like the original)

struct AddDownloadView: View {
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var linksText = ""
    @State private var filename = ""
    @State private var connections: Int = AppSettings.connections
    @State private var useCustomConnections = false
    @State private var showHeaders = false
    @State private var userAgent = ""
    @State private var referer = ""
    @State private var cookie = ""
    @State private var authorization = ""
    @State private var resultNote: String?
    @State private var ytdlpLink = ""
    @State private var ytdlpBusy = false
    @State private var ytdlpError: String?
    @State private var ytdlpInfo: YTDLPInfo?
    @State private var ytdlpPicked = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $linksText)
                        .frame(height: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { linksText = first }
                    }
                } header: {
                    Text("Links")
                } footer: {
                    Text("One link per line for a batch download. Links are http(s) file links; .m3u8 links download as HLS streams and are saved as MP4.")
                }
                Section("File name (single link only)") {
                    TextField("Leave empty to use the server's name", text: $filename)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section {
                    Toggle("Custom connections for these downloads", isOn: $useCustomConnections)
                    if useCustomConnections {
                        Stepper("Connections: \(connections)", value: $connections, in: 1...32)
                    }
                } footer: {
                    Text("More connections split the file into more parts downloading at once. Default is \(AppSettings.connections) (Settings). Servers without range support download in a single stream.")
                }
                Section {
                    DisclosureGroup("Request headers", isExpanded: $showHeaders) {
                        TextField("User-Agent", text: $userAgent).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("Referer", text: $referer).autocorrectionDisabled().textInputAutocapitalization(.never)
                        SecureField("Cookie", text: $cookie).autocorrectionDisabled().textInputAutocapitalization(.never)
                        SecureField("Authorization", text: $authorization).autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                } footer: {
                    Text("For links that need them (the original calls these the download's HTTP credentials). Sent only with this download's requests.")
                }
                if let resultNote {
                    Section { Text(resultNote).font(.footnote).foregroundStyle(.secondary) }
                }
                ytdlpSection
            }
            .sheet(item: $ytdlpInfo, onDismiss: {
                if ytdlpPicked { dismiss() }
            }) { info in
                YTDLPFormatPicker(info: info) { format in
                    let name = sanitizeFilename(info.title) + "." + (format.isHLS ? "mp4" : format.ext)
                    let (added, _, duplicates) = manager.addURLs(
                        text: format.url.absoluteString, customFilename: name,
                        headers: format.headers, directOnly: true)
                    if added > 0 {
                        ytdlpPicked = true
                    } else {
                        ytdlpError = duplicates > 0
                            ? "That format link is already in the queue."
                            : "That format link could not be added."
                    }
                }
            }
            .navigationTitle("New download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { add() }
                        .disabled(linksText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func add() {
        var headers: [String: String] = [:]
        if !userAgent.isEmpty { headers["User-Agent"] = userAgent }
        if !referer.isEmpty { headers["Referer"] = referer }
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        if !authorization.isEmpty { headers["Authorization"] = authorization }
        let (added, invalid, duplicates) = manager.addURLs(
            text: linksText, customFilename: filename,
            headers: headers,
            connections: useCustomConnections ? connections : nil)
        if added > 0 && invalid == 0 && duplicates == 0 {
            dismiss()
        } else {
            var note = "Added \(added)."
            if duplicates > 0 { note += " \(duplicates) already in the queue." }
            if invalid > 0 { note += " \(invalid) line(s) weren't valid http(s) links." }
            resultNote = note
            if added > 0 { linksText = "" }
        }
    }
}

// MARK: - Detail (parts, checksum, actions)

struct DownloadDetailView: View {
    let itemID: UUID
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var showShare = false
    @State private var showDeleteConfirm = false
    @State private var checksumMD5: String?
    @State private var checksumSHA: String?
    @State private var checksumBusy = false
    @State private var expectedChecksum = ""
    @State private var checksumVerdict: String?

    private var item: DownloadItem? { manager.items.first { $0.id == itemID } }

    var body: some View {
        Group {
            if let item {
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(item.filename, systemImage: item.category.symbol)
                                .font(.headline)
                            SegmentProgressView(item: item)
                            Text(detailStatus(item))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    Section("Download") {
                        LabeledContent("Source", value: item.host)
                        if let via = item.viaDebrid {
                            LabeledContent("Via", value: via)
                        } else if item.isTelegram == true {
                            LabeledContent("Via", value: "Telegram (public post)")
                        }
                        LabeledContent("Category", value: item.category.name)
                        LabeledContent("Size", value: item.totalBytes > 0 ? formatBytes(item.totalBytes) : "Unknown")
                        if item.isHLS {
                            LabeledContent("Type", value: "HLS stream (saved as MP4)")
                        } else if item.probed {
                            LabeledContent("Parts", value: "\(item.segments.count)")
                            LabeledContent("Range support", value: item.supportsRanges ? "Yes" : "No (single stream)")
                        }
                        if !item.headers.isEmpty {
                            LabeledContent("Custom headers", value: "\(item.headers.count)")
                        }
                    }
                    if !item.isHLS && item.segments.count > 1 {
                        Section("Parts") {
                            ForEach(Array(item.segments.enumerated()), id: \.offset) { index, seg in
                                HStack {
                                    Text("Part \(index + 1)").font(.footnote)
                                    Spacer()
                                    Text("\(formatBytes(seg.downloaded)) / \(seg.length > 0 ? formatBytes(seg.length) : "—")")
                                        .font(.footnote).foregroundStyle(.secondary)
                                    Image(systemName: seg.isDone ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(seg.isDone ? .green : .secondary)
                                }
                            }
                        }
                    }
                    if item.status == .completed {
                        Section {
                            Button { showShare = true } label: {
                                Label("Open / share file", systemImage: "square.and.arrow.up")
                            }
                            checksumButton(item)
                            if let checksumMD5 {
                                LabeledContent("MD5", value: checksumMD5).font(.footnote)
                            }
                            if let checksumSHA {
                                LabeledContent("SHA-256", value: checksumSHA).font(.footnote)
                            }
                            if checksumMD5 != nil {
                                TextField("Paste an expected MD5 or SHA-256 to verify", text: $expectedChecksum)
                                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                                    .onChange(of: expectedChecksum) { _, _ in checksumVerdict = nil }
                                    .onSubmit { verify() }
                                if let checksumVerdict {
                                    Text(checksumVerdict).font(.footnote)
                                        .foregroundStyle(checksumVerdict.hasPrefix("Match") ? .green : .red)
                                }
                            }
                        } header: {
                            Text("File")
                        } footer: {
                            Text("Saved in Files, under DF Download Manager / Downloads / \(item.category.name). The original app has a checksum tool too; here it lives on the finished file.")
                        }
                    }
                    Section {
                        actionButtons(item)
                    }
                    if let error = item.errorMessage, item.status == .failed {
                        Section("Error") {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                    }
                    Section("Link") {
                        Text(Self.redactedURL(item.urlString))
                            .font(.footnote).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .navigationTitle("Download")
                .navigationBarTitleDisplayMode(.inline)
                .sheet(isPresented: $showShare) {
                    ShareSheet(url: manager.finalURL(for: item))
                }
                .alert("Delete this download?", isPresented: $showDeleteConfirm) {
                    Button("Delete", role: .destructive) {
                        manager.delete(item)
                        dismiss()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The partial or finished file is removed too.")
                }
            } else {
                ContentUnavailableView("Removed", systemImage: "trash")
            }
        }
    }

    static func redactedURL(_ string: String) -> String {
        guard var comps = URLComponents(string: string) else { return string }
        if comps.query != nil { comps.query = "…" }
        comps.user = nil
        comps.password = nil
        return comps.string ?? string
    }

    private func detailStatus(_ item: DownloadItem) -> String {
        switch item.status {
        case .queued: return "Queued"
        case .downloading:
            var s = "Downloading"
            let speed = formatSpeed(item.speedBytesPerSec)
            if !speed.isEmpty { s += " · \(speed)" }
            let eta = formatETA(item.etaSeconds)
            if !eta.isEmpty { s += " · \(eta)" }
            if item.totalBytes > 0 { s += " · \(Int(item.fraction * 100))%" }
            return s
        case .paused: return "Paused · \(Int(item.fraction * 100))%"
        case .completed: return "Completed"
        case .failed: return "Failed"
        }
    }

    @ViewBuilder
    private func actionButtons(_ item: DownloadItem) -> some View {
        if item.status == .downloading || item.status == .queued {
            Button { manager.pause(item) } label: { Label("Pause", systemImage: "pause.fill") }
        }
        if item.status == .paused {
            Button { manager.resume(item) } label: { Label("Resume", systemImage: "play.fill") }
        }
        if item.status == .failed {
            Button { manager.retry(item) } label: { Label("Retry", systemImage: "arrow.clockwise") }
        }
        Button(role: .destructive) { showDeleteConfirm = true } label: {
            Label("Delete download", systemImage: "trash")
        }
    }

    private func checksumButton(_ item: DownloadItem) -> some View {
        Button {
            checksumBusy = true
            checksumVerdict = nil
            let url = manager.finalURL(for: item)
            Task.detached {
                let result = Self.hashFile(url: url)
                await MainActor.run {
                    checksumMD5 = result?.md5
                    checksumSHA = result?.sha
                    if result == nil {
                        checksumVerdict = "The file could not be read. It may have been moved or deleted in Files."
                    }
                    checksumBusy = false
                }
            }
        } label: {
            HStack {
                Label("Compute checksum", systemImage: "number.hash")
                if checksumBusy { Spacer(); ProgressView() }
            }
        }
        .disabled(checksumBusy)
    }

    private func verify() {
        let expected = expectedChecksum.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expected.isEmpty else { return }
        if expected == checksumMD5?.lowercased() || expected == checksumSHA?.lowercased() {
            checksumVerdict = "Match: the file's checksum equals the expected value."
        } else {
            checksumVerdict = "No match: the file's checksum differs from the expected value."
        }
    }

    /// One streaming pass updating both hashers; any read error
    /// fails the whole checksum instead of hashing a prefix.
    nonisolated private static func hashFile(url: URL) -> (md5: String, sha: String)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var md5Hasher = Insecure.MD5()
        var shaHasher = SHA256()
        do {
            while true {
                let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
                if chunk.isEmpty { break }
                md5Hasher.update(data: chunk)
                shaHasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return (md5Hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                shaHasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

extension AddDownloadView {
    var ytdlpSection: some View {
        Section {
            TextField("Video page link (YouTube, etc.)", text: $ytdlpLink)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button {
                ytdlpBusy = true
                ytdlpError = nil
                let link = ytdlpLink
                Task {
                    do {
                        ytdlpInfo = try await YTDLPClient.info(pageURL: link)
                    } catch {
                        ytdlpError = (error as? YTDLPError)?.errorDescription ?? error.localizedDescription
                    }
                    ytdlpBusy = false
                }
            } label: {
                HStack {
                    Text("Get formats")
                    if ytdlpBusy { Spacer(); ProgressView() }
                }
            }
            .disabled(ytdlpLink.trimmingCharacters(in: .whitespaces).isEmpty || ytdlpBusy)
            if let ytdlpError {
                Text(ytdlpError).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Video sites (YT-DLP)")
        } footer: {
            Text("Video sites are handled by your yt-dlp server (set it in Settings): it reads the page and lists real formats, then the file downloads in DF Download Manager's own engine. Telegram public post links (t.me/channel/123) can just be pasted in Links above.")
        }
    }
}

struct YTDLPFormatPicker: View {
    let info: YTDLPInfo
    let onPick: (YTDLPFormat) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(info.formats) { format in
                        Button {
                            onPick(format)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(format.label) · \(format.ext.uppercased())")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(format.note)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let size = format.sizeBytes {
                                    Text(formatBytes(size)).font(.caption).foregroundStyle(.secondary)
                                }
                                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.dfdm)
                            }
                        }
                    }
                } header: {
                    Text(info.title).lineLimit(2)
                } footer: {
                    Text("Video + audio formats are complete files. Video-only and audio-only formats download as separate files (iOS can't merge them without re-encoding).")
                }
            }
            .navigationTitle("Choose format")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Cancel") { dismiss() }
            }
        }
    }
}

/// Presents the system "Open in..." menu for a file. This is the
/// only sandbox-safe way to hand a file to another app (the system
/// copies it into the receiving app): used for "Open in VLC", where
/// VLC appears in the menu when installed.
struct DocumentOpener: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        OpenerRepresentable(url: url) { dismiss() }
            .ignoresSafeArea()
    }

    private struct OpenerRepresentable: UIViewControllerRepresentable {
        let url: URL
        let onFinish: () -> Void

        func makeUIViewController(context: Context) -> OpenerController {
            let controller = OpenerController()
            controller.targetURL = url
            controller.onFinish = onFinish
            return controller
        }
        func updateUIViewController(_ uiViewController: OpenerController, context: Context) {}
    }

    final class OpenerController: UIViewController, UIDocumentInteractionControllerDelegate {
        var targetURL: URL?
        var onFinish: (() -> Void)?
        private var interaction: UIDocumentInteractionController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let targetURL, interaction == nil else { return }
            let dic = UIDocumentInteractionController(url: targetURL)
            dic.delegate = self
            interaction = dic
            if !dic.presentOpenInMenu(from: view.bounds, in: view, animated: true) {
                onFinish?()
            }
        }

        func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
            onFinish?()
        }
        func documentInteractionController(_ controller: UIDocumentInteractionController,
                                           didEndSendingToApplication application: String?) {
            onFinish?()
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
