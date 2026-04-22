import UIKit
import os.log

private let logger = Logger(
    subsystem: "dev.prescient.memoplay.diag",
    category: "ShareExtension"
)

@MainActor
final class ShareViewController: UIViewController {

    private var statusLabel: UILabel!
    // Retain providers on self — prevents the load from being torn down before resolution
    private var itemProviders: [NSItemProvider] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let label = UILabel()
        label.text = "Processing…"
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
        ])
        statusLabel = label
    }

    override func beginRequest(with context: NSExtensionContext) {
        logger.info("beginRequest: \(context.inputItems.count) input item(s)")

        let providers: [NSItemProvider] = context.inputItems
            .compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] }

        // Retain all providers on self before any async work begins
        itemProviders = providers

        guard !providers.isEmpty else {
            logger.warning("No attachments found — completing with nothing")
            statusLabel.text = "Nothing received"
            context.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        for (i, provider) in providers.enumerated() {
            logger.info("Provider [\(i)] registered UTIs: \(provider.registeredTypeIdentifiers)")
        }

        let group = DispatchGroup()

        for provider in providers {
            guard let uti = provider.registeredTypeIdentifiers.first else { continue }
            group.enter()
            provider.loadItem(forTypeIdentifier: uti, options: nil) { item, error in
                if let error {
                    logger.error("Load failed (\(uti)): \(error.localizedDescription)")
                } else {
                    logger.info("Loaded (\(uti)): \(type(of: item as Any))")
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { @MainActor [weak self] in
            guard let self else { return }
            logger.info("All loads complete — \(providers.count) item(s) processed")
            self.statusLabel.text = "Logged \(providers.count) item(s)"
            context.completeRequest(returningItems: [], completionHandler: nil)
        }
    }
}
