import Foundation

#if canImport(UIKit)
import UIKit
import WebKit
#endif

/// Presents the decoy.
///
/// Android swaps a launcher `activity-alias` — the icon itself changes. **iOS cannot do that**:
/// an app's icon is fixed per build and a non-App-Store install path would be required to change
/// it at runtime. So the disguise here is "the app shows a decoy page until unlocked", which is
/// weaker and must be documented as such rather than presented as feature parity.
public protocol SafeModeScenePresenter: AnyObject {
    /// Shows the decoy page (or the decoy scene).
    func showDecoy(_ config: SafeModeConfig)
    /// Tears the decoy down and shows the real UI.
    func showRealContent()
    /// Whether the decoy is currently on screen.
    var isShowingDecoy: Bool { get }
}

/// Records calls instead of presenting anything — the default on a non-UIKit host, and what
/// tests use.
public final class RecordingSafeModeScenePresenter: SafeModeScenePresenter {
    private let lock = NSLock()
    private var decoyShown = false
    private var log: [String] = []

    public init() {}

    public func showDecoy(_ config: SafeModeConfig) {
        lock.lock()
        decoyShown = true
        log.append("showDecoy \(config.decoyURL.absoluteString)")
        lock.unlock()
    }

    public func showRealContent() {
        lock.lock()
        decoyShown = false
        log.append("showRealContent")
        lock.unlock()
    }

    public var isShowingDecoy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return decoyShown
    }

    public var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }
}

#if canImport(UIKit)
/// The decoy screen: a `WKWebView` pointed at the configured URL, with no app chrome.
///
/// Deliberately a plain view controller rather than a SwiftUI view so it can be pushed from
/// either a UIKit or a SwiftUI host (`UIViewControllerRepresentable` wraps it). It has no
/// back button, no title and no app branding — the whole point is that it looks like a browser.
public final class DecoyViewController: UIViewController {
    private let config: SafeModeConfig
    private lazy var webView: WKWebView = {
        let view = WKWebView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    public init(config: SafeModeConfig) {
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        webView.load(URLRequest(url: config.decoyURL))
    }
}

/// Presents `DecoyViewController` over the host's window.
public final class UIKitSafeModeScenePresenter: SafeModeScenePresenter {
    private weak var hostViewController: UIViewController?
    private var presented: UIViewController?
    private let makeRoot: (UIViewController) -> UIViewController

    /// - Parameter makeRoot: wraps the presented controller (typically in a `UINavigationController`
    ///   or a container that also hosts the hold-gesture overlay the host draws).
    public init(
        hostViewController: UIViewController,
        makeRoot: @escaping (UIViewController) -> UIViewController = { $0 }
    ) {
        self.hostViewController = hostViewController
        self.makeRoot = makeRoot
    }

    public var isShowingDecoy: Bool { presented != nil }

    public func showDecoy(_ config: SafeModeConfig) {
        guard let hostViewController, presented == nil else { return }
        let decoy = makeRoot(DecoyViewController(config: config))
        decoy.modalPresentationStyle = .fullScreen
        hostViewController.present(decoy, animated: false)
        presented = decoy
    }

    public func showRealContent() {
        presented?.dismiss(animated: false)
        presented = nil
    }
}
#endif
