import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var manager: DownloadManager
    @AppStorage(AppSettings.connectionsKey) private var connections: Int = 16
    @AppStorage(AppSettings.maxSimultaneousKey) private var maxSimultaneous: Int = 3
    @AppStorage(AppSettings.speedLimitKey) private var speedLimit: Int = 0
    @AppStorage(AppSettings.wifiOnlyKey) private var wifiOnly: Bool = false
    @AppStorage(AppSettings.keepAwakeKey) private var keepAwake: Bool = true
    @AppStorage(AppSettings.appearanceKey) private var appearance: String = "system"
    @AppStorage("ytdlp.serverURL") private var ytdlpServer: String = ""
    @State private var ytdlpTestBusy = false
    @State private var ytdlpTestResult: String?

    private struct SpeedOption: Identifiable {
        let label: String
        let bytes: Int
        var id: Int { bytes }
    }

    private let speedOptions: [SpeedOption] = [
        SpeedOption(label: "Unlimited", bytes: 0),
        SpeedOption(label: "256 KB/s", bytes: 256 * 1024),
        SpeedOption(label: "512 KB/s", bytes: 512 * 1024),
        SpeedOption(label: "1 MB/s", bytes: 1_048_576),
        SpeedOption(label: "2 MB/s", bytes: 2_097_152),
        SpeedOption(label: "5 MB/s", bytes: 5_242_880),
        SpeedOption(label: "10 MB/s", bytes: 10_485_760),
        SpeedOption(label: "25 MB/s", bytes: 26_214_400),
    ]

    var body: some View {
        NavigationStack {
            Form {
                downloadsSection
                DebridSettingsSection()
                ytdlpSection
                appearanceSection
                aboutSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: maxSimultaneous) { _, _ in manager.settingsChanged() }
            .onChange(of: wifiOnly) { _, _ in manager.settingsChanged() }
            .onChange(of: keepAwake) { _, _ in manager.settingsChanged() }
            .onChange(of: speedLimit) { _, _ in manager.settingsChanged() }
            .toolbar {
                Button("Done") { dismiss() }
            }
        }
    }

    private var downloadsSection: some View {
        Section {
            Button {
                // Fastest-speed profile: most parallel parts per file,
                // a few files at once so they do not split bandwidth,
                // no speed limit, no Wi-Fi restriction.
                connections = 16
                maxSimultaneous = 3
                speedLimit = 0
                wifiOnly = false
            } label: {
                Label("Fastest speed", systemImage: "bolt.fill")
                    .font(.subheadline.weight(.semibold))
            }
            Stepper("Connections per download: \(connections)", value: $connections, in: 1...32)
            Stepper("Downloads at once: \(maxSimultaneous)", value: $maxSimultaneous, in: 1...10)
            Picker("Speed limit", selection: $speedLimit) {
                ForEach(speedOptions) { option in
                    Text(option.label).tag(option.bytes)
                }
            }
            Toggle("Wi-Fi only downloads", isOn: $wifiOnly)
            Toggle("Keep screen awake while downloading", isOn: $keepAwake)
        } header: {
            Text("Downloads")
        } footer: {
            Text("Fastest speed sets 16 connections per download, 3 downloads at once, no speed limit and no Wi-Fi restriction. (The original AB Download Manager defaults to 8 connections; raise it to 32 here if a server allows it.) Connections only help when the server supports range requests; otherwise a download runs in a single stream. The speed limit paces all running downloads together.")
        }
    }

    private var ytdlpSection: some View {
        Section {
            TextField("Server address, e.g. https://yt.example.com:8080", text: $ytdlpServer)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button {
                ytdlpTestBusy = true
                ytdlpTestResult = nil
                Task {
                    let result = await YTDLPClient.test()
                    ytdlpTestResult = result.message
                    ytdlpTestBusy = false
                }
            } label: {
                HStack {
                    Text("Test server")
                    if ytdlpTestBusy { Spacer(); ProgressView() }
                }
            }
            .disabled(ytdlpTestBusy || ytdlpServer.isEmpty)
            if let ytdlpTestResult {
                Text(ytdlpTestResult).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("YT-DLP server")
        } footer: {
            Text("For video sites (YouTube and the other sites yt-dlp supports). Run a youtube-dl-server with yt-dlp anywhere reachable, for example on your home server: docker run -d -p 9191:8080 jaimevalero/youtube-dl-server, or the yt-dlp-server project. The app reads formats from it; downloads run in the app itself. Do not put a password in the server address; it is stored as typed.")
        }
    }

    private var appearanceSection: some View {
        Section {
            Picker("Appearance", selection: $appearance) {
                Text("System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Appearance")
        } footer: {
            Text("The original offers dark, light and black themes; on iOS the app follows this choice or your system setting.")
        }
    }

    static var versionLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(version) (\(build))"
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: Self.versionLabel)
            Link(destination: URL(string: "https://github.com/amir1376/ab-download-manager")!) {
                HStack {
                    Text("Original project")
                    Spacer()
                    Text("amir1376/ab-download-manager")
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.up.forward.app")
                        .foregroundStyle(.secondary)
                }
            }
            Link(destination: URL(string: "https://github.com/c12n/DFDownloadManager-iOS")!) {
                HStack {
                    Text("This fork")
                    Spacer()
                    Text("c12n/DFDownloadManager-iOS")
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.up.forward.app")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("About")
        } footer: {
            Text("DF Download Manager is an iOS fork of AB Download Manager by Amir Hossein Ghasemi and contributors, built from the original's design: multi-connection part downloads, queues, categories, per-download headers and checksums, plus a built-in browser with download capture. The original is Apache License 2.0; this fork keeps that license and credit. It is not affiliated with the original project.\n\niOS differences: there is no foreground service or reboot resume on iOS, so file downloads run on iOS's background transfer system (they continue with the app closed and are picked up again on launch), and HLS downloads that are interrupted by a relaunch settle as paused. There is no browser extension on iOS, so Safari downloads cannot be intercepted; use the built-in browser, or share a link to DF Download Manager from any app's share sheet.")
        }
    }
}


// MARK: - Debrid services (TorBox / Premiumize / Real-Debrid)

struct DebridSettingsSection: View {
    @ObservedObject private var store = DebridStore.shared

    var body: some View {
        Section {
            ForEach(DebridServiceID.allCases) { service in
                DebridServiceRow(service: service, store: store)
            }
        } header: {
            Text("Debrid services")
        } footer: {
            Text("With a verified service, hoster links it supports are fetched through it automatically, and magnet links and .torrent files are downloaded through it (the service fetches the torrent, DF Download Manager downloads the files). Keys stay in the iOS Keychain on this device.")
        }
    }
}

private struct DebridServiceRow: View {
    let service: DebridServiceID
    @ObservedObject var store: DebridStore
    @State private var keyText: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(service.displayName).font(.subheadline.weight(.semibold))
                Spacer()
                if store.verified[service] == true {
                    Label(store.accountLabel[service].flatMap { $0.isEmpty ? nil : $0 } ?? "Verified",
                          systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                } else if store.hasKey(service) {
                    Text("Not verified").font(.caption).foregroundStyle(.orange)
                }
            }
            SecureField("API key", text: $keyText)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { store.setKey(keyText, for: service) }
            HStack {
                Button("Save key") { store.setKey(keyText, for: service) }
                    .font(.footnote)
                Spacer()
                Button {
                    store.setKey(keyText, for: service)
                    Task { await store.verify(service) }
                } label: {
                    HStack(spacing: 6) {
                        Text("Test")
                        if store.testing == service { ProgressView() }
                    }
                    .font(.footnote.weight(.semibold))
                }
                .disabled(store.testing != nil || keyText.isEmpty)
            }
            if let error = store.lastError[service], !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .onAppear { keyText = store.key(for: service) }
    }
}
