import UIKit

/// Interface stub — full HAR export configuration sheet UI is delivered in wt-har.
@MainActor
final class HARExportViewController: UIViewController {
    let context: HARExportContext

    init(context: HARExportContext) {
        self.context = context
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
