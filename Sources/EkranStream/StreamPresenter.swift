import AppKit
import EkranCore

/// Events from a window that shows a stream (PIP window or full-screen cover). Main thread.
protocol StreamPresenterDelegate: AnyObject {
    /// The user closed the window (close button, ⌘W, hover close button).
    func presenterDidRequestClose(_ presenter: StreamPresenter)
    /// The area available for the picture changed (resize, backing scale, screen change).
    func presenterAvailableSizeDidChange(_ presenter: StreamPresenter)
    /// The window was minimized, restored, covered or uncovered.
    func presenterVisibilityDidChange(_ presenter: StreamPresenter)
    /// The user changed options from the window's own UI (context menu, double-click).
    func presenter(_ presenter: StreamPresenter, didRequest options: PIPOptions)
    /// One-line description of the session for the context menu header.
    func presenterStatusText(_ presenter: StreamPresenter) -> String?
}

/// A window that shows captured frames. Main thread only.
protocol StreamPresenter: AnyObject {
    var delegate: StreamPresenterDelegate? { get set }
    var contentView: StreamContentView { get }
    /// Pixels available for the picture, in displayed orientation (used when not capturing at native resolution).
    var availablePixelSize: CGSize { get }
    /// True while nobody can see the window (minimized / fully covered / display asleep).
    var isHidden: Bool { get }
    func show()
    /// `sourceSize` is the displayed source size in points (crop and option rotation applied).
    func apply(options: PIPOptions, sourceSize: CGSize)
    /// Displays were added, removed or reconfigured.
    func displayConfigurationDidChange()
    /// The session's name changed (window sessions follow the captured window's title).
    func setTitle(_ title: String)
    /// The captured display changed (a display session follows its panel to the HiDPI helper and back).
    func sourceDisplayDidChange(_ display: DisplayID)
    func close()
}
