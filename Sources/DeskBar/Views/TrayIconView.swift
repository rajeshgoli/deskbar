import AppKit
import ApplicationServices

final class TrayIconView: NSView {
    private let application: TrayApplicationInfo
    private let pinnedAppManager: PinnedAppManager
    private let accessibilityService: AccessibilityService
    private let hideFromTray: (() -> Void)?
    private let iconView = NSImageView()
    private let iconSize: CGFloat

    init(
        application: TrayApplicationInfo,
        iconSize: CGFloat = TaskbarSettings.defaultIconSize,
        pinnedAppManager: PinnedAppManager,
        accessibilityService: AccessibilityService = AccessibilityService(),
        hideFromTray: (() -> Void)? = nil
    ) {
        self.application = application
        self.iconSize = iconSize
        self.pinnedAppManager = pinnedAppManager
        self.accessibilityService = accessibilityService
        self.hideFromTray = hideFromTray
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        toolTip = application.name
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(application.name)

        configureSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: iconSize, height: iconSize)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            showContextMenu(with: event)
            return
        }

        IconClickFeedback.show(on: iconView)
        activateApplication()
    }

    override func rightMouseDown(with event: NSEvent) {
        showContextMenu(with: event)
    }

    private func configureSubviews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = application.icon

        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: iconSize),
            heightAnchor.constraint(equalToConstant: iconSize),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: trailingAnchor),
            iconView.topAnchor.constraint(equalTo: topAnchor),
            iconView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private func activateApplication() {
        switch TrayActivationPlanner.action(
            bundleIdentifier: application.bundleIdentifier,
            hasAnyWindows: hasAnyApplicationWindows()
        ) {
        case .activateApplication:
            activateOrReopenApplication(shouldReopen: false)
        case .reopenApplication:
            activateOrReopenApplication(shouldReopen: true)
        case .openFinderWindow:
            LauncherApplicationActivator.openFinderWindow()
        }
    }

    private func activateOrReopenApplication(shouldReopen: Bool) {
        guard let bundleIdentifier = application.bundleIdentifier else {
            application.runningApplication?.unhide()
            application.runningApplication?.activate(options: .activateAllWindows)
            return
        }

        if let runningApplication = application.runningApplication {
            LauncherApplicationActivator.activate(
                runningApplication,
                bundleIdentifier: bundleIdentifier,
                applicationURL: application.bundleURL,
                shouldReopen: shouldReopen
            )
        } else if shouldReopen {
            LauncherApplicationActivator.reopen(
                bundleIdentifier: bundleIdentifier,
                applicationURL: application.bundleURL
            )
        } else {
            LauncherApplicationActivator.launch(
                bundleIdentifier: bundleIdentifier,
                applicationURL: application.bundleURL
            )
        }
    }

    private func hasAnyApplicationWindows() -> Bool? {
        guard let runningApplication = application.runningApplication else {
            return nil
        }

        return LauncherApplicationActivator.hasApplicationWindows(
            for: runningApplication,
            accessibilityService: accessibilityService
        )
    }

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApplication(_:)), keyEquivalent: "")
        quitItem.target = self
        quitItem.isEnabled = application.runningApplication != nil
        menu.addItem(quitItem)

        let hideItem = NSMenuItem(title: "Hide", action: #selector(hideApplication(_:)), keyEquivalent: "")
        hideItem.target = self
        hideItem.isEnabled = application.runningApplication != nil
        menu.addItem(hideItem)

        let hideFromTrayItem = NSMenuItem(title: "Hide from Tray", action: #selector(hideTrayIcon(_:)), keyEquivalent: "")
        hideFromTrayItem.target = self
        hideFromTrayItem.isEnabled = hideFromTray != nil
        menu.addItem(hideFromTrayItem)

        let pinItem = NSMenuItem(title: "Pin to Launcher", action: #selector(pinToLauncher(_:)), keyEquivalent: "")
        pinItem.target = self
        pinItem.isEnabled = application.bundleIdentifier != nil
        menu.addItem(pinItem)

        return menu
    }

    private func showContextMenu(with event: NSEvent) {
        NSMenu.popUpContextMenu(makeContextMenu(), with: event, for: self)
    }

    @objc
    private func quitApplication(_ sender: Any?) {
        application.runningApplication?.terminate()
    }

    @objc
    private func hideApplication(_ sender: Any?) {
        application.runningApplication?.hide()
    }

    @objc
    private func hideTrayIcon(_ sender: Any?) {
        hideFromTray?()
    }

    @objc
    private func pinToLauncher(_ sender: Any?) {
        guard let bundleIdentifier = application.bundleIdentifier else {
            return
        }

        pinnedAppManager.pin(
            bundleIdentifier: bundleIdentifier,
            name: application.name
        )
    }
}
