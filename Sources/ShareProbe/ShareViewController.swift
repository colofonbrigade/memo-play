import UIKit
import UniformTypeIdentifiers
import os.log

private let logger = Logger(subsystem: "dev.prescient.memoplay.shareprobe", category: "handoff")

// Reads physical memory footprint via TASK_VM_INFO — same number Xcode's memory gauge shows.
private func memMB() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr: kern_return_t = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
}

// All data extracted from the loadItem callback — only Sendable types so we can safely
// resume the continuation from the completion handler's arbitrary thread.
private struct ProbeResult: Sendable {
    var ext: String = ""
    var sizeBytes: Int = -1
    var itemTypeName: String = ""
}

@MainActor
final class ShareViewController: UIViewController {

    private var didComplete = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        logger.info("▶︎ viewDidLoad pid=\(ProcessInfo.processInfo.processIdentifier, privacy: .public) mem=\(memMB(), privacy: .public)MB")

        logStaticProviderInfo()

        Task {
            await probeAllLoads()
            finish(reason: "loads-done")
        }

        // Safety watchdog — must complete before the OS 30 s kill.
        Task {
            try? await Task.sleep(for: .seconds(25))
            finish(reason: "25s-watchdog")
        }
    }

    // MARK: - Synchronous static logging (no I/O)

    private func logStaticProviderInfo() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            logger.error("inputItems unavailable")
            return
        }
        logger.info("inputItems count=\(items.count, privacy: .public)")

        for (i, item) in items.enumerated() {
            let attachments = item.attachments ?? []
            logger.info("item[\(i, privacy: .public)] attachments=\(attachments.count, privacy: .public)")

            for (j, provider) in attachments.enumerated() {
                let utis = provider.registeredTypeIdentifiers.joined(separator: " | ")
                logger.info("item[\(i, privacy: .public)][\(j, privacy: .public)] registeredTypeIdentifiers: \(utis, privacy: .public)")

                let contentTypes = provider.registeredContentTypes.map(\.identifier).joined(separator: " | ")
                logger.info("item[\(i, privacy: .public)][\(j, privacy: .public)] registeredContentTypes: \(contentTypes, privacy: .public)")

                let hasAudio   = provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier)
                let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                let hasData    = provider.hasItemConformingToTypeIdentifier(UTType.data.identifier)
                logger.info("item[\(i, privacy: .public)][\(j, privacy: .public)] conformance audio=\(hasAudio, privacy: .public) fileURL=\(hasFileURL, privacy: .public) data=\(hasData, privacy: .public)")

                if let name = provider.suggestedName {
                    logger.info("item[\(i, privacy: .public)][\(j, privacy: .public)] suggestedName=\(name, privacy: .public)")
                }
            }
        }
    }

    // MARK: - Async load probes (sequential — no cross-actor captures needed)

    private func probeAllLoads() async {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else { return }
        for (i, item) in items.enumerated() {
            for (j, provider) in (item.attachments ?? []).enumerated() {
                await probeProvider(provider, i: i, j: j)
            }
        }
    }

    private func probeProvider(_ provider: NSItemProvider, i: Int, j: Int) async {
        // Prefer file URL (lightweight path only); fall back to audio, then raw data.
        let uti: String
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            uti = UTType.fileURL.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) {
            uti = UTType.audio.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            uti = UTType.data.identifier
        } else {
            logger.info("probe[\(i, privacy: .public)][\(j, privacy: .public)] no probeable UTI — skipping")
            return
        }

        logger.info("probe[\(i, privacy: .public)][\(j, privacy: .public)] → loadItem uti=\(uti, privacy: .public) mem=\(memMB(), privacy: .public)MB")
        let t0 = ContinuousClock.now

        // Extract only Sendable data inside the completion handler so the continuation
        // resumes with a Sendable value (no NSSecureCoding crossing the actor boundary).
        do {
            let result: ProbeResult = try await withCheckedThrowingContinuation { cont in
                provider.loadItem(forTypeIdentifier: uti, options: nil) { value, error in
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    var r = ProbeResult()
                    if let url = value as? URL {
                        r.ext = url.pathExtension
                        r.itemTypeName = "URL"
                        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
                            r.sizeBytes = (attrs[.size] as? Int) ?? -1
                        }
                    } else {
                        r.itemTypeName = value.map { String(describing: type(of: $0)) } ?? "nil"
                    }
                    cont.resume(returning: r)
                }
            }
            let elapsed = t0.duration(to: .now)
            let mem = memMB()
            if result.itemTypeName == "URL" {
                logger.info("probe[\(i, privacy: .public)][\(j, privacy: .public)] ✅ URL ext=.\(result.ext, privacy: .public) size=\(result.sizeBytes, privacy: .public)B elapsed=\(elapsed, privacy: .public) mem=\(mem, privacy: .public)MB")
            } else {
                logger.info("probe[\(i, privacy: .public)][\(j, privacy: .public)] ✅ done type=\(result.itemTypeName, privacy: .public) elapsed=\(elapsed, privacy: .public) mem=\(mem, privacy: .public)MB")
            }
        } catch {
            let elapsed = t0.duration(to: .now)
            logger.error("probe[\(i, privacy: .public)][\(j, privacy: .public)] ❌ error=\(error.localizedDescription, privacy: .public) elapsed=\(elapsed, privacy: .public)")
        }
    }

    // MARK: - Extension lifecycle

    private func finish(reason: String) {
        guard !didComplete else { return }
        didComplete = true
        logger.info("◀︎ completeRequest reason=\(reason, privacy: .public) mem=\(memMB(), privacy: .public)MB")
        extensionContext?.completeRequest(returningItems: nil)
    }
}
