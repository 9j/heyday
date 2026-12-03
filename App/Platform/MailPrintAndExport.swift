import Foundation
import HeydayKit
import UniformTypeIdentifiers
import WebKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Renders a `MailPrintDocument` in an offscreen non-scriptable WebKit view and hands it
/// to the system print sheet (`NSPrintOperation` on macOS, `UIPrintInteractionController`
/// on iOS/iPadOS).
@MainActor
final class MailPrintController {
    static let shared = MailPrintController()

    private var activeJobs: [ObjectIdentifier: PrintJob] = [:]

    private init() {}

    func printDocument(_ document: MailPrintDocument, onProblem: @escaping @MainActor (String) -> Void) {
        #if !os(macOS)
        guard UIPrintInteractionController.isPrintingAvailable else {
            onProblem("Printing isn’t available on this device.")
            return
        }
        #endif

        let job = PrintJob(document: document, onProblem: onProblem)
        let id = ObjectIdentifier(job)
        activeJobs[id] = job
        job.onFinish = { [weak self] in
            self?.activeJobs.removeValue(forKey: id)
        }
        job.start()
    }

    /// Prepares print-ready messages from an already-loaded thread, keeping revealed images
    /// and fetching non-tracking shared images via `imageLoader` (online or from offline cache).
    static func prepareMessages(
        _ targets: [FullMessage],
        from loaded: ThreadFeature.Loaded,
        imageLoader: any RemoteImageLoader
    ) async -> [MailPrintMessage] {
        var prepared: [MailPrintMessage] = []
        prepared.reserveCapacity(targets.count)
        for message in targets {
            let shownAsSent = loaded.shownAsSent.contains(message.id)
            if shownAsSent {
                prepared.append(MailPrintMessage(
                    summary: message.summary,
                    bodyHTML: message.html,
                    attachments: message.attachments,
                    isShownAsSent: true
                ))
            } else {
                let body = loaded.bodies[message.id] ?? MailBodyProtector.protect(message.html)
                let images = await fetchSharedImages(
                    for: body,
                    existing: loaded.images(in: message.id),
                    loader: imageLoader
                )
                prepared.append(MailPrintMessage(
                    summary: message.summary,
                    bodyHTML: body.htmlForPrinting(loadedImages: images),
                    attachments: message.attachments,
                    isShownAsSent: false
                ))
            }
        }
        return prepared
    }

    private static func fetchSharedImages(
        for body: ProtectedBody,
        existing: [Int: ImageLoad],
        loader: any RemoteImageLoader
    ) async -> [Int: RemoteImage] {
        var resolved: [Int: RemoteImage] = [:]
        for (index, state) in existing {
            if case .loaded(let image) = state {
                resolved[index] = image
            }
        }

        let toFetch: [(Int, URL)] = body.images.enumerated().compactMap { index, held in
            guard held.looksShared, resolved[index] == nil else { return nil }
            return (index, held.url)
        }
        guard !toFetch.isEmpty else { return resolved }

        await withTaskGroup(of: (Int, RemoteImage?).self) { group in
            for (index, url) in toFetch {
                group.addTask {
                    let fetched = try? await loader.image(at: url)
                    return (index, fetched)
                }
            }
            for await (index, image) in group {
                if let image { resolved[index] = image }
            }
        }
        return resolved
    }
}

@MainActor
private final class PrintJob: NSObject, WKNavigationDelegate {
    let document: MailPrintDocument
    let onProblem: @MainActor (String) -> Void
    var onFinish: (@MainActor () -> Void)?

    private var webView: WKWebView?
    private var settleTask: Task<Void, Never>?
    private var hasPresented = false

    #if os(macOS)
    private var offscreenWindow: NSWindow?
    private var printInfo: NSPrintInfo?
    private var printOperation: NSPrintOperation?
    #endif

    init(document: MailPrintDocument, onProblem: @escaping @MainActor (String) -> Void) {
        self.document = document
        self.onProblem = onProblem
    }

    func start() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false

        #if os(macOS)
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = false
        info.topMargin = 36
        info.bottomMargin = 36
        info.leftMargin = 36
        info.rightMargin = 36
        self.printInfo = info

        let contentWidth = max(info.paperSize.width - info.leftMargin - info.rightMargin, 480)
        let contentHeight = max(info.paperSize.height - info.topMargin - info.bottomMargin, 640)

        let host = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: contentWidth, height: contentHeight),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        host.alphaValue = 0
        self.offscreenWindow = host

        let view = WKWebView(
            frame: NSRect(origin: .zero, size: NSSize(width: contentWidth, height: contentHeight)),
            configuration: configuration
        )
        host.contentView = view
        #else
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 612, height: 792), configuration: configuration)
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        if let container = PlatformUI.activeRootView() {
            container.addSubview(view)
        }
        #endif

        view.navigationDelegate = self
        self.webView = view
        view.loadHTMLString(document.html, baseURL: nil)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        navigationAction.request.url?.scheme == "about" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !hasPresented else { return }
        hasPresented = true
        settleTask = Task { [weak self] in
            // Allow embedded data-URL images and layout metrics to flush before print pagination.
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.presentPrintSheet()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail(error.localizedDescription)
    }

    private func presentPrintSheet() {
        guard let webView else {
            finish()
            return
        }

        #if os(macOS)
        let info = printInfo ?? NSPrintInfo.shared
        let operation = webView.printOperation(with: info)
        operation.jobTitle = document.jobTitle
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        self.printOperation = operation

        if let parentWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            operation.runModal(
                for: parentWindow,
                delegate: self,
                didRun: #selector(printOperationDidRun(_:success:contextInfo:)),
                contextInfo: nil
            )
        } else {
            operation.run()
            finish()
        }
        #else
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = document.jobTitle
        controller.printInfo = info
        controller.printFormatter = webView.viewPrintFormatter()

        let completion: UIPrintInteractionController.CompletionHandler = { [weak self] _, _, error in
            MainActor.assumeIsolated {
                self?.finish()
                if let error {
                    self?.onProblem(error.localizedDescription)
                }
            }
        }
        if UIDevice.current.userInterfaceIdiom == .pad, let rootView = PlatformUI.activeRootView() {
            let anchor = CGRect(x: rootView.bounds.midX, y: rootView.bounds.midY, width: 1, height: 1)
            controller.present(from: anchor, in: rootView, animated: true, completionHandler: completion)
        } else {
            controller.present(animated: true, completionHandler: completion)
        }
        #endif
    }

    #if os(macOS)
    @objc private func printOperationDidRun(
        _ operation: NSPrintOperation,
        success: Bool,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        finish()
    }
    #endif

    private func fail(_ message: String) {
        finish()
        onProblem(message)
    }

    private func finish() {
        settleTask?.cancel()
        settleTask = nil
        webView?.navigationDelegate = nil
        #if os(macOS)
        printOperation = nil
        offscreenWindow?.contentView = nil
        offscreenWindow?.close()
        offscreenWindow = nil
        #else
        webView?.removeFromSuperview()
        #endif
        webView = nil
        let callback = onFinish
        onFinish = nil
        callback?()
    }
}

// MARK: - Original .eml Export

/// Saves raw RFC 5322 `.eml` messages using the platform's native save/share surface.
@MainActor
enum MailFileExporter {
    struct ExportItem: Sendable {
        let filename: String
        let data: Data
    }

    private static var emlContentType: UTType {
        UTType(filenameExtension: "eml") ?? .emailMessage
    }

    static func saveOriginal(_ item: ExportItem, onProblem: @escaping @MainActor (String) -> Void) {
        guard !item.data.isEmpty else {
            onProblem("The original email source isn’t available for this message.")
            return
        }

        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.filename
        panel.allowedContentTypes = [emlContentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            do {
                try item.data.write(to: destination, options: .atomic)
            } catch {
                onProblem("\(item.filename): \(error.localizedDescription)")
            }
        }

        if let parentWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: parentWindow) { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
        } else {
            panel.begin { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
        }
        #else
        do {
            let folder = FileManager.default.temporaryDirectory
                .appending(path: "eml-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fileURL = folder.appending(path: item.filename)
            try item.data.write(to: fileURL, options: .atomic)
            presentShareSheet(items: [fileURL], onProblem: onProblem)
        } catch {
            onProblem("\(item.filename): \(error.localizedDescription)")
        }
        #endif
    }

    static func saveMultipleOriginals(_ items: [ExportItem], onProblem: @escaping @MainActor (String) -> Void) {
        let valid = items.filter { !$0.data.isEmpty }
        guard !valid.isEmpty else {
            onProblem("The original email source isn’t available for these messages.")
            return
        }
        if valid.count == 1, let only = valid.first {
            saveOriginal(only, onProblem: onProblem)
            return
        }

        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.message = "Choose a folder to save \(valid.count) original emails (.eml)."
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let directory = panel.url else { return }
            do {
                var written: [URL] = []
                for item in valid {
                    let destination = uniqueDestination(in: directory, preferredName: item.filename)
                    try item.data.write(to: destination, options: .atomic)
                    written.append(destination)
                }
                if !written.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(written)
                }
            } catch {
                onProblem(error.localizedDescription)
            }
        }

        if let parentWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: parentWindow) { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
        } else {
            panel.begin { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
        }
        #else
        do {
            let folder = FileManager.default.temporaryDirectory
                .appending(path: "eml-thread-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var urls: [URL] = []
            for item in valid {
                let fileURL = uniqueDestination(in: folder, preferredName: item.filename)
                try item.data.write(to: fileURL, options: .atomic)
                urls.append(fileURL)
            }
            presentShareSheet(items: urls, onProblem: onProblem)
        } catch {
            onProblem(error.localizedDescription)
        }
        #endif
    }

    private static func uniqueDestination(in directory: URL, preferredName: String) -> URL {
        let stem = (preferredName as NSString).deletingPathExtension
        let ext = (preferredName as NSString).pathExtension
        var candidate = directory.appending(path: preferredName)
        var copy = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(stem) \(copy)" : "\(stem) \(copy).\(ext)"
            candidate = directory.appending(path: name)
            copy += 1
        }
        return candidate
    }

    #if !os(macOS)
    private static func presentShareSheet(items: [URL], onProblem: @escaping @MainActor (String) -> Void) {
        guard let presenter = PlatformUI.topViewController() else {
            onProblem("Couldn’t find an active window to export the email.")
            return
        }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }
    #endif
}

#if !os(macOS)
@MainActor
private enum PlatformUI {
    static func activeKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first
    }

    static func activeRootView() -> UIView? {
        activeKeyWindow()?.rootViewController?.view
    }

    static func topViewController() -> UIViewController? {
        var top = activeKeyWindow()?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
#endif
