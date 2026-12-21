//
//  ShareExtension.swift
//  DF Download Manager Share Extension
//
//  "DF Download Manager" in the iOS share sheet: takes shared web URLs or
//  text containing links (magnets included) and queues them in the
//  main app through the shared App Group container. The app drains
//  the queue when it next comes to the foreground, or right away if
//  the user picks "Add and open DF".
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let appGroupID = "group.com.c12n.dfdm"

final class DFDMShareController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        extractLinks { [weak self] links in
            guard let self else { return }
            let root = ShareRootView(
                links: links,
                onAdd: { [weak self] openApp in
                    guard let self else { return }
                    guard Self.save(links) else {
                        let alert = UIAlertController(
                            title: "Couldn't queue links",
                            message: "DF Download Manager's shared container is unavailable. Open DF Download Manager once, then share again.",
                            preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                            self.extensionContext?.cancelRequest(
                                withError: NSError(domain: "com.c12n.dfdm.share", code: 1))
                        })
                        self.present(alert, animated: true)
                        return
                    }
                    if openApp { self.openMainApp() }
                    self.extensionContext?.completeRequest(returningItems: nil)
                },
                onCancel: { [weak self] in
                    let error = NSError(domain: "com.c12n.dfdm.share", code: 0, userInfo: nil)
                    self?.extensionContext?.cancelRequest(withError: error)
                })
            let host = UIHostingController(rootView: root)
            addChild(host)
            host.view.frame = view.bounds
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(host.view)
            host.didMove(toParent: self)
        }
    }

    /// Collect every http(s) or magnet link from what was shared:
    /// URL attachments directly, links inside shared text otherwise.
    private func extractLinks(completion: @escaping ([String]) -> Void) {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else { completion([]); return }
        let group = DispatchGroup()
        let lock = NSLock()
        var found: [String] = []
        func collect(_ candidates: [String]) {
            lock.lock()
            for c in candidates where !found.contains(c) { found.append(c) }
            lock.unlock()
        }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.url.identifier) { value, _ in
                    if let url = value as? URL {
                        collect(Self.validLinks([url.absoluteString]))
                    } else if let text = value as? String {
                        collect(Self.links(in: text))
                    }
                    group.leave()
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { value, _ in
                    if let text = value as? String { collect(Self.links(in: text)) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { completion(found) }
    }

    static func validLinks(_ candidates: [String]) -> [String] {
        candidates.compactMap { raw in
            var link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while let last = link.last, ").,;!".contains(last) { link.removeLast() }
            let lower = link.lowercased()
            if lower.hasPrefix("magnet:?") {
                return lower.contains("xt=urn:btih:") ? link : nil
            }
            guard let url = URL(string: link),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil else { return nil }
            return link
        }
    }

    static func links(in text: String) -> [String] {
        var found: [String] = []
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(text.startIndex..., in: text)
            for match in detector.matches(in: text, range: range) {
                if let url = match.url { found.append(url.absoluteString) }
            }
        }
        for token in text.components(separatedBy: .whitespacesAndNewlines)
        where token.lowercased().hasPrefix("magnet:?") {
            found.append(token)
        }
        return validLinks(found)
    }

    /// One file per share batch, written under file coordination,
    /// so concurrent shares and the app's drain cannot lose links.
    @discardableResult
    static func save(_ links: [String]) -> Bool {
        let valid = validLinks(links)
        guard !valid.isEmpty,
              let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupID),
              let data = try? JSONEncoder().encode(valid) else { return false }
        let file = container.appendingPathComponent(
            "pending-\(UUID().uuidString).json")
        var ok = false
        var coordError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing,
                                       error: &coordError) { url in
            ok = (try? data.write(to: url, options: .atomic)) != nil
        }
        return ok && coordError == nil
    }

    /// Opens the main app through the responder chain (share
    /// extensions have no direct open-URL API). If it does not work,
    /// the links are still saved and start on the next manual open.
    private func openMainApp() {
        guard let url = URL(string: "dfdm://queue") else { return }
        // Modern open(_:options:completionHandler:) via the responder
        // chain first; the links are saved either way and drain on
        // the next foreground if opening is refused.
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                app.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = r.next
        }
    }
}

// MARK: - UI

private struct ShareRootView: View {
    let links: [String]
    var onAdd: (Bool) -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Link\(links.count == 1 ? "" : "s")") {
                    if links.isEmpty {
                        Text("No download link found in what you shared.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(links, id: \.self) { link in
                            Text(link).font(.footnote).lineLimit(3)
                        }
                    }
                }
                if !links.isEmpty {
                    Section {
                        Button {
                            onAdd(false)
                        } label: {
                            HStack { Spacer(); Text("Add to DF Download Manager").font(.headline); Spacer() }
                        }
                        Button {
                            onAdd(true)
                        } label: {
                            HStack { Spacer(); Text("Add and open DF"); Spacer() }
                        }
                    } footer: {
                        Text("Plain Add queues the links; they start downloading the next time DF Download Manager is opened.")
                    }
                }
                Section {
                    Button(links.isEmpty ? "Done" : "Cancel", role: .cancel) { onCancel() }
                }
            }
            .navigationTitle("DF Download Manager")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
