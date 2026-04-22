import AVFoundation
import CryptoKit
import os
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {

    private let providerLog = Logger(subsystem: "dev.prescient.memoplay.diag", category: "provider")
    private let payloadLog  = Logger(subsystem: "dev.prescient.memoplay.diag", category: "payload")
    private let lifecycleLog = Logger(subsystem: "dev.prescient.memoplay.diag", category: "lifecycle")

    private static let probeUTIs: [String] = [
        "public.audio",
        "public.mpeg-4-audio",
        "com.apple.m4a-audio",
        "com.apple.quicktime-audio",
        "com.apple.quicktime-movie",
        "com.apple.voice-memo",
        "com.apple.voice-memo.audio",
    ]

    override func viewDidLoad() {
        super.viewDidLoad()
        lifecycleLog.info("viewDidLoad")
    }

    override func beginRequest(with context: NSExtensionContext) {
        super.beginRequest(with: context)
        let itemCount = context.inputItems.count
        lifecycleLog.info("beginRequest: inputItems=\(itemCount, privacy: .public)")

        Task { @MainActor in
            for (itemIdx, rawItem) in context.inputItems.enumerated() {
                guard let extensionItem = rawItem as? NSExtensionItem else { continue }
                let attachments = extensionItem.attachments ?? []
                for (provIdx, provider) in attachments.enumerated() {
                    logProviderShape(provider, itemIdx: itemIdx, provIdx: provIdx)
                    await loadAndLogPayload(provider, itemIdx: itemIdx, provIdx: provIdx)
                }
            }
            lifecycleLog.info("beginRequest: all providers processed")
        }
    }

    // MARK: - Provider shape (on beginRequest)

    private func logProviderShape(_ provider: NSItemProvider, itemIdx: Int, provIdx: Int) {
        let pfx = "item[\(itemIdx)].prov[\(provIdx)]"

        let name = provider.suggestedName ?? "<nil>"
        providerLog.info("\(pfx, privacy: .public) suggestedName=\(name, privacy: .public)")

        let registered = provider.registeredTypeIdentifiers
        providerLog.info("\(pfx, privacy: .public) registeredTypeIdentifiers=\(registered.joined(separator: " | "), privacy: .public)")

        for uti in Self.probeUTIs {
            let has = provider.hasItemConformingToTypeIdentifier(uti)
            providerLog.info("\(pfx, privacy: .public) hasItem(\(uti, privacy: .public))=\(has, privacy: .public)")
        }

        let voiceMemoUTIs = registered.filter { $0.hasPrefix("com.apple.voice-memo") }
        let voiceStr = voiceMemoUTIs.isEmpty ? "<none>" : voiceMemoUTIs.joined(separator: " | ")
        providerLog.info("\(pfx, privacy: .public) voice-memo UTIs=\(voiceStr, privacy: .public)")
    }

    // MARK: - Payload loading + logging (after load)

    private func loadAndLogPayload(_ provider: NSItemProvider, itemIdx: Int, provIdx: Int) async {
        let pfx = "item[\(itemIdx)].prov[\(provIdx)]"

        let loadUTI: String
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            loadUTI = UTType.fileURL.identifier
        } else if provider.hasItemConformingToTypeIdentifier("public.audio") {
            loadUTI = "public.audio"
        } else {
            payloadLog.info("\(pfx, privacy: .public) no loadable file/audio; skipping payload log")
            return
        }

        lifecycleLog.info("\(pfx, privacy: .public) loading typeIdentifier=\(loadUTI, privacy: .public)")

        do {
            let url = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                provider.loadItem(forTypeIdentifier: loadUTI, options: nil) { item, error in
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    if let url = item as? URL {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(throwing: DiagError.notURL(String(describing: type(of: item))))
                    }
                }
            }
            lifecycleLog.info("\(pfx, privacy: .public) loaded url=\(url.path, privacy: .public)")
            await logFilePayload(url: url, pfx: pfx)
        } catch {
            payloadLog.error("\(pfx, privacy: .public) load error=\(error.localizedDescription, privacy: .public)")
        }
    }

    private func logFilePayload(url: URL, pfx: String) async {
        payloadLog.info("\(pfx, privacy: .public) pathExtension=\(url.pathExtension, privacy: .public)")

        // File system attributes
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? Int64) ?? Int64((attrs[.size] as? Int) ?? -1)
            let now = Date()
            payloadLog.info("\(pfx, privacy: .public) fileSize=\(size, privacy: .public) bytes")
            if let mtime = attrs[.modificationDate] as? Date {
                let age = now.timeIntervalSince(mtime)
                payloadLog.info("\(pfx, privacy: .public) mtime=\(mtime.description, privacy: .public) ageSeconds=\(age, privacy: .public)")
            }
            if let ctime = attrs[.creationDate] as? Date {
                let age = now.timeIntervalSince(ctime)
                payloadLog.info("\(pfx, privacy: .public) ctime=\(ctime.description, privacy: .public) ageSeconds=\(age, privacy: .public)")
            }
        } catch {
            payloadLog.error("\(pfx, privacy: .public) fileAttributes error=\(error.localizedDescription, privacy: .public)")
        }

        // SHA-256
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let hex = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
            payloadLog.info("\(pfx, privacy: .public) sha256=\(hex, privacy: .public)")
        } catch {
            payloadLog.error("\(pfx, privacy: .public) sha256 error=\(error.localizedDescription, privacy: .public)")
        }

        // AVURLAsset
        let asset = AVURLAsset(url: url)
        var assetDurationSec: Double = -1

        do {
            let tracks = try await asset.load(.tracks)
            payloadLog.info("\(pfx, privacy: .public) AVURLAsset.tracks.count=\(tracks.count, privacy: .public)")
            for (idx, track) in tracks.enumerated() {
                // Synchronous track properties; deprecated since iOS 16 but still functional
                let mediaType = track.mediaType
                let timeScale = track.naturalTimeScale
                let fmtDescs  = track.formatDescriptions
                payloadLog.info("\(pfx, privacy: .public) track[\(idx, privacy: .public)] mediaType=\(mediaType.rawValue, privacy: .public) naturalTimeScale=\(timeScale, privacy: .public) fmtDescriptions=\(fmtDescs.count, privacy: .public)")
                for (di, desc) in fmtDescs.enumerated() {
                    payloadLog.info("\(pfx, privacy: .public) track[\(idx, privacy: .public)].fmt[\(di, privacy: .public)]=\(String(describing: desc), privacy: .public)")
                }
            }

            let duration = try await asset.load(.duration)
            assetDurationSec = CMTimeGetSeconds(duration)
            payloadLog.info("\(pfx, privacy: .public) AVURLAsset.duration=\(assetDurationSec, privacy: .public)s")

            let metadata = try await asset.load(.metadata)
            payloadLog.info("\(pfx, privacy: .public) AVAsset.metadata.count=\(metadata.count, privacy: .public)")
            for metaItem in metadata {
                let key   = metaItem.commonKey?.rawValue ?? metaItem.key.map { String(describing: $0) } ?? "<nil>"
                let ident = metaItem.identifier?.rawValue ?? "<nil>"
                // .value deprecated iOS 16; use load(.value) when async context allows
                let val   = (try? await metaItem.load(.value)).map { String(describing: $0) } ?? "<nil>"
                payloadLog.info("\(pfx, privacy: .public) metadata key=\(key, privacy: .public) id=\(ident, privacy: .public) val=\(val, privacy: .public)")
            }
        } catch {
            payloadLog.error("\(pfx, privacy: .public) AVURLAsset error=\(error.localizedDescription, privacy: .public)")
        }

        // AVAudioFile
        do {
            let audioFile = try AVAudioFile(forReading: url)
            let fmt = audioFile.processingFormat
            payloadLog.info("\(pfx, privacy: .public) AVAudioFile.sampleRate=\(fmt.sampleRate, privacy: .public) channelCount=\(fmt.channelCount, privacy: .public) commonFormat=\(fmt.commonFormat.rawValue, privacy: .public)")
            if let layout = fmt.channelLayout {
                payloadLog.info("\(pfx, privacy: .public) AVAudioFile.channelLayoutTag=\(layout.layoutTag, privacy: .public)")
            }
            let fileLen = audioFile.length
            let derivedDur = fmt.sampleRate > 0 ? Double(fileLen) / fmt.sampleRate : -1.0
            payloadLog.info("\(pfx, privacy: .public) AVAudioFile.length=\(fileLen, privacy: .public) sampleRate=\(fmt.sampleRate, privacy: .public) derivedDuration=\(derivedDur, privacy: .public)s")
            if assetDurationSec >= 0, derivedDur >= 0 {
                let delta = assetDurationSec - derivedDur
                payloadLog.info("\(pfx, privacy: .public) durationDelta(assetMinusAudioFile)=\(delta, privacy: .public)s")
            }
        } catch {
            payloadLog.error("\(pfx, privacy: .public) AVAudioFile error=\(error.localizedDescription, privacy: .public)")
        }
    }
}

private enum DiagError: Error {
    case notURL(String)
}
