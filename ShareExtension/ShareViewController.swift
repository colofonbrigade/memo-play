import CryptoKit
import os
import UIKit
import UniformTypeIdentifiers

private let providerLog  = Logger(subsystem: "dev.prescient.memoplay.diag", category: "provider")
private let payloadLog   = Logger(subsystem: "dev.prescient.memoplay.diag", category: "payload")
private let lifecycleLog = Logger(subsystem: "dev.prescient.memoplay.diag", category: "lifecycle")

private let appGroupID = "group.dev.prescient.memoplay.diag"

// UTIs we expect Voice Memos to advertise. Includes pre-iOS-26 set + iOS 26 additions
// (quicktime-audio for the new .qta container, voice-memo.* for the new namespace).
private let probeUTIs: [String] = [
    "public.audio",
    "public.mpeg-4-audio",
    "com.apple.m4a-audio",
    "com.apple.quicktime-audio",
    "com.apple.quicktime-movie",
    "com.apple.voice-memo",
    "com.apple.voice-memo.audio",
]

// Physical memory footprint via TASK_VM_INFO — same number Xcode's memory gauge shows.
// Cheap; safe to call from any actor.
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

// All data extracted from inside the loadItem callback. Sendable so it crosses the
// actor boundary safely; we never resume the continuation with NSSecureCoding values.
private struct ProbeResult: Sendable {
    var itemTypeName: String = "nil"
    var ext: String = ""
    var sizeBytes: Int = -1
    var sha256: String = ""
    var creationDate: Date? = nil
    var modificationDate: Date? = nil
    var copiedTo: String = ""
    var copyError: String = ""
}

@MainActor
final class ShareViewController: UIViewController {

    private var didComplete = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        lifecycleLog.info("viewDidLoad pid=\(ProcessInfo.processInfo.processIdentifier, privacy: .public) mem=\(memMB(), privacy: .public)MB")

        Task { @MainActor in
            await probeAllItems()
            finish(reason: "probes-done")
        }

        // Safety watchdog: must finish before the OS 30s kill so completeRequest fires
        // even if a probe hangs. Logs show whichever path completed first.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(25))
            finish(reason: "25s-watchdog")
        }
    }

    private func probeAllItems() async {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            lifecycleLog.error("inputItems unavailable")
            return
        }
        lifecycleLog.info("inputItems count=\(items.count, privacy: .public)")

        for (i, item) in items.enumerated() {
            let attachments = item.attachments ?? []
            lifecycleLog.info("item[\(i, privacy: .public)] attachments=\(attachments.count, privacy: .public)")

            for (j, provider) in attachments.enumerated() {
                logProviderShape(provider, i: i, j: j)
                await probeProvider(provider, i: i, j: j)
            }
        }
    }

    // MARK: - Synchronous provider shape logging (no I/O)

    private func logProviderShape(_ provider: NSItemProvider, i: Int, j: Int) {
        let pfx = "item[\(i)].prov[\(j)]"

        let suggestedName = provider.suggestedName ?? "<nil>"
        providerLog.info("\(pfx, privacy: .public) suggestedName=\(suggestedName, privacy: .public)")

        let registered = provider.registeredTypeIdentifiers
        providerLog.info("\(pfx, privacy: .public) registeredTypeIdentifiers=\(registered.joined(separator: " | "), privacy: .public)")

        let contentTypes = provider.registeredContentTypes.map(\.identifier).joined(separator: " | ")
        providerLog.info("\(pfx, privacy: .public) registeredContentTypes=\(contentTypes, privacy: .public)")

        for uti in probeUTIs {
            let has = provider.hasItemConformingToTypeIdentifier(uti)
            providerLog.info("\(pfx, privacy: .public) hasItem(\(uti, privacy: .public))=\(has, privacy: .public)")
        }

        let voiceMemoUTIs = registered.filter { $0.hasPrefix("com.apple.voice-memo") }
        let voiceStr = voiceMemoUTIs.isEmpty ? "<none>" : voiceMemoUTIs.joined(separator: " | ")
        providerLog.info("\(pfx, privacy: .public) voice-memo UTIs=\(voiceStr, privacy: .public)")
    }

    // MARK: - Async load probe (no decode; metadata + SHA + copy-to-appgroup only)

    private func probeProvider(_ provider: NSItemProvider, i: Int, j: Int) async {
        let pfx = "item[\(i)].prov[\(j)]"

        // Prefer the lightweight fileURL representation; fall back to audio, then raw data.
        // The fallback order matters: fileURL gives us a path we can copy without forcing
        // re-encode; audio/data force the provider to materialize bytes.
        let uti: String
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            uti = UTType.fileURL.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) {
            uti = UTType.audio.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            uti = UTType.data.identifier
        } else {
            lifecycleLog.info("\(pfx, privacy: .public) no probeable UTI — skipping load")
            return
        }

        lifecycleLog.info("\(pfx, privacy: .public) loadItem uti=\(uti, privacy: .public) memBefore=\(memMB(), privacy: .public)MB")
        let t0 = ContinuousClock.now

        do {
            let result: ProbeResult = try await withCheckedThrowingContinuation { cont in
                provider.loadItem(forTypeIdentifier: uti, options: nil) { value, error in
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    var r = ProbeResult()
                    if let url = value as? URL {
                        r.itemTypeName = "URL"
                        r.ext = url.pathExtension
                        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
                            r.sizeBytes = (attrs[.size] as? Int) ?? -1
                            r.creationDate = attrs[.creationDate] as? Date
                            r.modificationDate = attrs[.modificationDate] as? Date
                        }
                        if let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                            r.sha256 = SHA256.hash(data: data)
                                .compactMap { String(format: "%02x", $0) }.joined()
                        }
                        // Copy synchronously inside the callback — the source URL is only
                        // valid until we return from this closure.
                        switch copyToAppGroup(src: url) {
                        case .success(let path): r.copiedTo = path
                        case .failure(let err):  r.copyError = err
                        }
                    } else {
                        r.itemTypeName = value.map { String(describing: type(of: $0)) } ?? "nil"
                    }
                    cont.resume(returning: r)
                }
            }
            let elapsed = t0.duration(to: .now)
            payloadLog.info("\(pfx, privacy: .public) ✅ type=\(result.itemTypeName, privacy: .public) ext=.\(result.ext, privacy: .public) size=\(result.sizeBytes, privacy: .public)B elapsed=\(elapsed, privacy: .public) memAfter=\(memMB(), privacy: .public)MB")
            if !result.sha256.isEmpty {
                payloadLog.info("\(pfx, privacy: .public) sha256=\(result.sha256, privacy: .public)")
            }
            if let ctime = result.creationDate {
                payloadLog.info("\(pfx, privacy: .public) ctime=\(ctime.description, privacy: .public) ageSeconds=\(Date().timeIntervalSince(ctime), privacy: .public)")
            }
            if let mtime = result.modificationDate {
                payloadLog.info("\(pfx, privacy: .public) mtime=\(mtime.description, privacy: .public) ageSeconds=\(Date().timeIntervalSince(mtime), privacy: .public)")
            }
            if !result.copiedTo.isEmpty {
                payloadLog.info("\(pfx, privacy: .public) copiedTo=\(result.copiedTo, privacy: .public)")
            } else if !result.copyError.isEmpty {
                payloadLog.error("\(pfx, privacy: .public) copyToAppGroup failed: \(result.copyError, privacy: .public)")
            }
        } catch {
            let elapsed = t0.duration(to: .now)
            payloadLog.error("\(pfx, privacy: .public) ❌ error=\(error.localizedDescription, privacy: .public) elapsed=\(elapsed, privacy: .public) memAfter=\(memMB(), privacy: .public)MB")
        }
    }

    // MARK: - Extension lifecycle

    private func finish(reason: String) {
        guard !didComplete else { return }
        didComplete = true
        lifecycleLog.info("completeRequest reason=\(reason, privacy: .public) mem=\(memMB(), privacy: .public)MB")
        extensionContext?.completeRequest(returningItems: nil)
    }
}

// Copy a received file into the app-group container under `received/<ms-timestamp>-<basename>`.
// Returns the destination path on success or a short error description.
// Nonisolated free function so the loadItem callback can call it from its own thread
// without needing a hop to the main actor.
private enum CopyResult {
    case success(String)
    case failure(String)
}

private func copyToAppGroup(src: URL) -> CopyResult {
    guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
        return .failure("no container URL — app group entitlement missing?")
    }
    let receivedDir = container.appendingPathComponent("received", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
    } catch {
        return .failure("mkdir: \(error.localizedDescription)")
    }
    let ts = Int(Date().timeIntervalSince1970 * 1000)
    let basename = src.lastPathComponent.isEmpty ? "memo" : src.lastPathComponent
    let dst = receivedDir.appendingPathComponent("\(ts)-\(basename)")
    do {
        try FileManager.default.copyItem(at: src, to: dst)
        return .success(dst.path)
    } catch {
        return .failure("copyItem: \(error.localizedDescription)")
    }
}
