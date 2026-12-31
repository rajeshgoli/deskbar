import AppKit
import ApplicationServices
import Combine
import Darwin

final class TaskbarContentView: NSView {
    private typealias AXUIElementGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private let windowManager: WindowManager
    private let badgeMonitor: BadgeMonitor
    private let appStateMonitor: AppStateMonitor
    private let smPluginService: SMPluginService?
    private let permissionsManager: PermissionsManager
    private let settings: TaskbarSettings
    private let blacklistManager: BlacklistManager
    private let displayID: CGDirectDisplayID
    private let launcherZoneView: LauncherZoneView
    private let sessionManagerWidgetView: SessionManagerWidgetView?
    private let systemResourceWidgetView: SystemResourceWidgetView
    private let runningAppTrayView: RunningAppTrayView
    private let axGetWindow: AXUIElementGetWindowFunc?
    private let accessibilityService = AccessibilityService()

    private let rootStackView = NSStackView()
    private let bannerButton = NSButton()
    private let zonesStackView = TaskbarZonesStackView()
    private let taskZoneLayoutStackView = NSStackView()
    private let leftTaskZoneStackView = NSStackView()
    private let neutralTaskZoneStackView = NSStackView()
    private let rightTaskZoneStackView = NSStackView()
    private let leftTaskZoneSeparatorView = TaskZoneSeparatorView()
    private let rightTaskZoneSeparatorView = TaskZoneSeparatorView()
    private let clusterLeadingSpacerView = TaskZoneFlexibleSpacerView()
    private let clusterTrailingSpacerView = TaskZoneFlexibleSpacerView()
    private var minimumZoneContentHeight: CGFloat { IconMetrics.rowHeight }
    private var taskZoneItemSpacing: CGFloat { IconMetrics.itemSpacing }
    private let taskZoneGroupSpacing: CGFloat = 12
    private let compactTaskZoneSpacerWidth: CGFloat = 8
    static let minimumResponsiveContentWidth: CGFloat = 320
    static let compactOuterInsetContentWidthThreshold: CGFloat = 2200
    static let compactTrailingOverflowGuardWidth: CGFloat = 16
    private let regularZoneEdgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
    private let compactZoneEdgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)

    private let pinnedAppManager: PinnedAppManager
    private let thumbnailService: ThumbnailService?
    private let openSettingsHandler: () -> Void
    private let taskZoneContainer = NSView()
    private var taskZoneContainerWidthConstraint: NSLayoutConstraint?
    private var taskZoneLayoutTrailingConstraint: NSLayoutConstraint?
    private var cancellables = Set<AnyCancellable>()
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var expandedGroupID: String?
    private weak var expandedGroupView: NSView?
    private var clusterSpacerEqualWidthConstraint: NSLayoutConstraint?
    private var groupedTaskOrderState = TaskZoneOrderingState()
    private var ungroupedTaskOrderState = TaskZoneOrderingState()
    private var taskItemViews: [String: NSView] = [:]
    private var preferredWidthNotificationScheduled = false
    private var taskZoneRebuildScheduled = false
    private var lastNotifiedPreferredCompactWidth: CGFloat?
    private var lastAppliedUsesAdaptiveTaskLayout = false
    private var lastAppliedTaskWidthCap: CGFloat?
    private var lastAppliedTrayVisibleApplicationCapacity: Int?
    private var lastAppliedUsesCompactOuterInsets = false
    private var lastAppliedTaskZoneContainerWidth: CGFloat?
    /// Set when every task button has been replaced, so the next responsive
    /// pass hands the new buttons the width mode even if the layout state is
    /// unchanged: a new button starts with full width and no cap.
    private var needsTaskWidthModeReapply = false
    private var responsiveWidthUpdateScheduled = false
    private var lastResponsiveLayoutContentWidth: CGFloat?
    private var isActivityModeActive = false
    private var previousBadgedBundleIdentifiers = Set<String>()

    var preferredWidthDidChange: (() -> Void)?

    init(
        windowManager: WindowManager,
        badgeMonitor: BadgeMonitor,
        appStateMonitor: AppStateMonitor,
        smPluginService: SMPluginService? = nil,
        permissionsManager: PermissionsManager,
        settings: TaskbarSettings,
        blacklistManager: BlacklistManager,
        pinnedAppManager: PinnedAppManager,
        systemResourceMonitor: SystemResourceMonitor,
        thumbnailService: ThumbnailService? = nil,
        displayID: CGDirectDisplayID,
        openSettingsHandler: @escaping () -> Void
    ) {
        self.windowManager = windowManager
        self.badgeMonitor = badgeMonitor
        self.appStateMonitor = appStateMonitor
        self.smPluginService = smPluginService
        self.permissionsManager = permissionsManager
        self.settings = settings
        self.blacklistManager = blacklistManager
        self.pinnedAppManager = pinnedAppManager
        self.thumbnailService = thumbnailService
        self.displayID = displayID
        self.openSettingsHandler = openSettingsHandler
        launcherZoneView = LauncherZoneView(
            settings: settings,
            pinnedAppManager: pinnedAppManager,
            windowManager: windowManager,
            displayID: displayID
        )
        systemResourceWidgetView = SystemResourceWidgetView(
            settings: settings,
            monitor: systemResourceMonitor,
            displayID: displayID
        )
        if let smPluginService {
            sessionManagerWidgetView = SessionManagerWidgetView(
                settings: settings,
                service: smPluginService,
                displayID: displayID
            )
        } else {
            sessionManagerWidgetView = nil
        }
        runningAppTrayView = RunningAppTrayView(
            windowManager: windowManager,
            pinnedAppManager: pinnedAppManager,
            settings: settings,
            systemResourceMonitor: systemResourceMonitor,
            displayID: displayID
        )
        if let symbol = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") {
            axGetWindow = unsafeBitCast(symbol, to: AXUIElementGetWindowFunc.self)
        } else {
            axGetWindow = nil
        }
        super.init(frame: .zero)

        // Clicking a minimized window parked in the tray runs the same activation path as a task
        // button, so unhide/unminimize/raise and the SM agent-tab case all behave identically.
        runningAppTrayView.activateWindow = { [weak self] windowInfo in
            self?.activate(windowInfo: windowInfo)
        }
        wantsLayer = true
        autoresizingMask = [.width, .height]

        configureLayout()
        bindState()
        installCollapseMonitors()
        installModifierMonitors()
        observePinRequests()
        systemResourceWidgetView.preferredWidthDidChange = { [weak self] in
            self?.schedulePreferredWidthNotification()
            self?.applyResponsiveWidthCapsNowOrSchedule()
        }
        sessionManagerWidgetView?.preferredWidthDidChange = { [weak self] in
            self?.schedulePreferredWidthNotification()
            self?.applyResponsiveWidthCapsNowOrSchedule()
        }
        runningAppTrayView.preferredWidthDidChange = { [weak self] in
            self?.schedulePreferredWidthNotification()
            self?.applyResponsiveWidthCapsNowOrSchedule()
        }
        updateTaskbarLayout()
        rebuildTaskZone()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
        }

        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
        }

        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
        }

        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
        }
    }

    func handleAccessibilityPermissionChange() {
        launcherZoneView.refresh()
        runningAppTrayView.refresh()
        rebuildTaskZone()
    }

    func preferredCompactWidth() -> CGFloat {
        layoutSubtreeIfNeeded()
        let contentWidth =
            launcherZoneView.preferredContentWidth() +
            preferredTaskZoneWidth() +
            (sessionManagerWidgetView?.preferredContentWidth() ?? 0) +
            systemResourceWidgetView.preferredContentWidth() +
            runningAppTrayView.preferredContentWidth() +
            zonesStackView.edgeInsets.left +
            zonesStackView.edgeInsets.right

        return ceil(max(contentWidth, 1))
    }

    override func layout() {
        super.layout()
        let contentWidth = availableContentWidth
        if lastResponsiveLayoutContentWidth.map({ abs($0 - contentWidth) >= 0.5 }) ?? true {
            lastResponsiveLayoutContentWidth = contentWidth
            scheduleResponsiveWidthUpdate()
        }
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        applyResponsiveWidthCapsNowOrSchedule()
    }

    private func preferredTaskZoneWidth() -> CGFloat {
        let leftWidth = preferredWidth(forArrangedSubviewsIn: leftTaskZoneStackView, spacing: taskZoneItemSpacing)
        let neutralWidth = preferredWidth(forArrangedSubviewsIn: neutralTaskZoneStackView, spacing: taskZoneItemSpacing)
        let rightWidth = preferredWidth(forArrangedSubviewsIn: rightTaskZoneStackView, spacing: taskZoneItemSpacing)
        let hasTaskContent = leftWidth > 0 || neutralWidth > 0 || rightWidth > 0

        guard hasTaskContent else {
            return 0
        }

        var componentWidths: [CGFloat] = [compactTaskZoneSpacerWidth]
        if leftWidth > 0 {
            componentWidths.append(leftWidth)
        }

        if !leftTaskZoneSeparatorView.isHidden {
            componentWidths.append(preferredWidth(for: leftTaskZoneSeparatorView))
        }

        if neutralWidth > 0 {
            componentWidths.append(neutralWidth)
        }

        if !rightTaskZoneSeparatorView.isHidden {
            componentWidths.append(preferredWidth(for: rightTaskZoneSeparatorView))
        }

        if rightWidth > 0 {
            componentWidths.append(rightWidth)
        }
        componentWidths.append(compactTaskZoneSpacerWidth)

        let spacing = CGFloat(max(componentWidths.count - 1, 0)) * taskZoneGroupSpacing
        return componentWidths.reduce(0, +) + spacing
    }

    private func preferredWidth(forArrangedSubviewsIn stackView: NSStackView, spacing: CGFloat) -> CGFloat {
        let visibleSubviews = stackView.arrangedSubviews.filter { !$0.isHidden }
        guard !visibleSubviews.isEmpty else {
            return 0
        }

        let contentWidth = visibleSubviews.map(preferredWidth(for:)).reduce(0, +)
        return contentWidth + CGFloat(visibleSubviews.count - 1) * spacing
    }

    private func preferredWidth(for view: NSView) -> CGFloat {
        let intrinsicWidth = view.intrinsicContentSize.width
        if intrinsicWidth != NSView.noIntrinsicMetric, intrinsicWidth > 0 {
            return intrinsicWidth
        }

        return max(0, view.fittingSize.width)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard shouldOpenSettingsMenu(for: event) else {
            super.rightMouseDown(with: event)
            return
        }

        let menu = NSMenu()
        let settingsItem = NSMenuItem(
            title: "Settings...",
            action: #selector(openSettingsFromContextMenu(_:)),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func shouldOpenSettingsMenu(for event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)

        guard bounds.contains(point), convertedBounds(of: zonesStackView).contains(point) else {
            return false
        }

        let occupiedViews: [NSView] = [
            bannerButton,
            launcherZoneView,
            sessionManagerWidgetView,
            systemResourceWidgetView,
            runningAppTrayView,
            leftTaskZoneSeparatorView,
            rightTaskZoneSeparatorView
        ].compactMap { $0 } + Array(taskItemViews.values)

        return !occupiedViews.contains { view in
            !view.isHidden &&
                view.window === window &&
                convertedBounds(of: view).contains(point)
        }
    }

    private func convertedBounds(of view: NSView) -> NSRect {
        view.convert(view.bounds, to: self)
    }

    private func configureLayout() {
        rootStackView.orientation = .vertical
        rootStackView.alignment = .width
        rootStackView.distribution = .fill
        rootStackView.spacing = 0
        rootStackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStackView)

        NSLayoutConstraint.activate([
            rootStackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStackView.topAnchor.constraint(equalTo: topAnchor),
            rootStackView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let permissionName = PermissionsManager.accessibilityPermissionName()
        bannerButton.title = "\(permissionName) permission required — Click to open System Settings"
        bannerButton.toolTip = "Enable DeskBar in System Settings > Privacy & Security > \(permissionName). If it is already enabled but access is denied after an update, remove DeskBar from the list and add /Applications/DeskBar.app again."
        bannerButton.isBordered = false
        bannerButton.bezelStyle = .regularSquare
        bannerButton.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        bannerButton.contentTintColor = NSColor.black.withAlphaComponent(0.85)
        bannerButton.alignment = .center
        bannerButton.wantsLayer = true
        bannerButton.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
        bannerButton.translatesAutoresizingMaskIntoConstraints = false
        bannerButton.target = self
        bannerButton.action = #selector(openAccessibilitySettings)
        rootStackView.addArrangedSubview(bannerButton)

        NSLayoutConstraint.activate([
            bannerButton.leadingAnchor.constraint(equalTo: rootStackView.leadingAnchor),
            bannerButton.trailingAnchor.constraint(equalTo: rootStackView.trailingAnchor),
            bannerButton.heightAnchor.constraint(equalToConstant: 32)
        ])

        zonesStackView.orientation = .horizontal
        zonesStackView.alignment = .centerY
        zonesStackView.distribution = .fill
        zonesStackView.spacing = 0
        zonesStackView.edgeInsets = zoneEdgeInsets(usesCompactOuterInsets: false)
        zonesStackView.translatesAutoresizingMaskIntoConstraints = false
        rootStackView.addArrangedSubview(zonesStackView)

        NSLayoutConstraint.activate([
            zonesStackView.leadingAnchor.constraint(equalTo: rootStackView.leadingAnchor),
            zonesStackView.trailingAnchor.constraint(equalTo: rootStackView.trailingAnchor)
        ])

        taskZoneContainer.translatesAutoresizingMaskIntoConstraints = false
        taskZoneContainer.wantsLayer = true
        taskZoneContainer.layer?.masksToBounds = true
        taskZoneContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        taskZoneContainer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let taskZoneContainerWidthConstraint = taskZoneContainer.widthAnchor.constraint(equalToConstant: 0)
        taskZoneContainerWidthConstraint.isActive = true
        self.taskZoneContainerWidthConstraint = taskZoneContainerWidthConstraint

        taskZoneLayoutStackView.orientation = .horizontal
        taskZoneLayoutStackView.alignment = .centerY
        taskZoneLayoutStackView.distribution = .fill
        taskZoneLayoutStackView.spacing = taskZoneGroupSpacing
        taskZoneLayoutStackView.translatesAutoresizingMaskIntoConstraints = false
        taskZoneContainer.addSubview(taskZoneLayoutStackView)

        [leftTaskZoneStackView, neutralTaskZoneStackView, rightTaskZoneStackView].forEach { stackView in
            stackView.orientation = .horizontal
            stackView.alignment = .centerY
            stackView.distribution = .fill
            stackView.spacing = taskZoneItemSpacing
            stackView.translatesAutoresizingMaskIntoConstraints = false
            stackView.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            stackView.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }

        taskZoneLayoutStackView.addArrangedSubview(clusterLeadingSpacerView)
        taskZoneLayoutStackView.addArrangedSubview(leftTaskZoneStackView)
        taskZoneLayoutStackView.addArrangedSubview(leftTaskZoneSeparatorView)
        taskZoneLayoutStackView.addArrangedSubview(neutralTaskZoneStackView)
        taskZoneLayoutStackView.addArrangedSubview(rightTaskZoneSeparatorView)
        taskZoneLayoutStackView.addArrangedSubview(rightTaskZoneStackView)
        taskZoneLayoutStackView.addArrangedSubview(clusterTrailingSpacerView)
        clusterSpacerEqualWidthConstraint = clusterLeadingSpacerView.widthAnchor.constraint(
            equalTo: clusterTrailingSpacerView.widthAnchor
        )
        clusterSpacerEqualWidthConstraint?.isActive = true
        taskZoneLayoutStackView.setCustomSpacing(0, after: clusterLeadingSpacerView)

        let taskZoneLayoutTrailingConstraint = taskZoneLayoutStackView.trailingAnchor.constraint(
            equalTo: taskZoneContainer.trailingAnchor
        )
        taskZoneLayoutTrailingConstraint.priority = Self.taskZoneLayoutTrailingPriority(
            usesEdgeSpacers: true
        )
        self.taskZoneLayoutTrailingConstraint = taskZoneLayoutTrailingConstraint

        NSLayoutConstraint.activate([
            taskZoneLayoutStackView.leadingAnchor.constraint(equalTo: taskZoneContainer.leadingAnchor),
            taskZoneLayoutTrailingConstraint,
            taskZoneLayoutStackView.topAnchor.constraint(equalTo: taskZoneContainer.topAnchor),
            taskZoneLayoutStackView.bottomAnchor.constraint(equalTo: taskZoneContainer.bottomAnchor),
            taskZoneContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 32)
        ])

        zonesStackView.addArrangedSubview(launcherZoneView)
        zonesStackView.addArrangedSubview(taskZoneContainer)
        zonesStackView.taskZoneView = taskZoneContainer
        if let sessionManagerWidgetView {
            zonesStackView.addArrangedSubview(sessionManagerWidgetView)
        }
        zonesStackView.addArrangedSubview(systemResourceWidgetView)
        zonesStackView.addArrangedSubview(runningAppTrayView)
    }

    private func bindState() {
        windowManager.$visibleWindows
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        windowManager.$focusRevision
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        badgeMonitor.$appBadges
            .receive(on: RunLoop.main)
            .sink { [weak self] badges in
                self?.handleBadgeUpdates(badges)
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        // A count can change while the app keeps its badge (2 -> 3 unread).
        badgeMonitor.$appBadgeLabels
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$showUnreadCounts
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        appStateMonitor.$states
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$enableSessionManagerPlugin
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$showSessionManagerAgentTitles
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$enableSessionManagerTerminalActions
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$showSessionManagerActionButton
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        smPluginService?.$agentTabs
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        smPluginService?.$terminalTabCountByWindowID
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        smPluginService?.$watchWindows
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$groupingMode
            .receive(on: RunLoop.main)
            .sink { [weak self] groupingMode in
                guard let self else {
                    return
                }

                if groupingMode == .never {
                    self.expandedGroupID = nil
                }

                self.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        windowManager.$windows
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        pinnedAppManager.$pinnedApps
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$dragReorder
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$flashAttentionIndicators
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$showProgressIndicators
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$enableActivityMode
            .receive(on: RunLoop.main)
            .sink { [weak self] isEnabled in
                guard let self else {
                    return
                }

                if !isEnabled {
                    self.isActivityModeActive = false
                    self.appStateMonitor.setActivitySamplingEnabled(false)
                }

                self.scheduleRebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$taskbarHeight
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateTaskbarLayout()
            }
            .store(in: &cancellables)

        settings.$keepAppOrder
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.rebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.persistentAppOrderChangedByDrag
            .receive(on: RunLoop.main)
            .sink { [weak self] sender in
                guard let self, sender != ObjectIdentifier(self) else {
                    return
                }
                self.rebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$titleFontSize
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$groupWindowsByScreenSide
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.rebuildTaskZone()
            }
            .store(in: &cancellables)

        settings.$maxTaskWidth
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$showTitles
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$compactIconOnlyButtons
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.rebuildTaskZone()
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: IconMetrics.didChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                [self.leftTaskZoneStackView, self.neutralTaskZoneStackView, self.rightTaskZoneStackView].forEach {
                    $0.spacing = self.taskZoneItemSpacing
                }
                // Task views pin their size when created; rebuild them at the new size.
                Array(self.taskItemViews.keys).forEach { self.removeCachedTaskItemView(for: $0) }
                self.needsTaskWidthModeReapply = true
                self.rebuildTaskZone()
                self.updateTaskbarLayout()
                self.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$showSystemResourceWidget
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$systemResourceWidgetCollapsed
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$systemResourceWidgetPinnedDisplayID
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        settings.$systemResourceWidgetLocation
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.schedulePreferredWidthNotification()
            }
            .store(in: &cancellables)

        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        let notificationNames: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification
        ]

        notificationNames.forEach { name in
            workspaceNotifications.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.scheduleRebuildTaskZone()
                }
                .store(in: &cancellables)
        }
    }

    /// Coalesces task-zone rebuilds to the next main-runloop turn. Many state
    /// publishers (window/focus changes, badges, app states, SM agent tabs and
    /// watch windows) can fire in the same runloop cycle; without coalescing each
    /// emission triggers a full, expensive rebuild (per-button text measurement
    /// plus dynamic casts), which dominates DeskBar's while-awake energy use.
    /// Batching a burst into one rebuild collapses that redundant work.
    private func scheduleRebuildTaskZone() {
        guard !taskZoneRebuildScheduled else {
            return
        }

        taskZoneRebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }

            self.taskZoneRebuildScheduled = false
            self.rebuildTaskZone()
        }
    }

    private func rebuildTaskZone() {
        bannerButton.isHidden = permissionsManager.isAccessibilityGranted
        expandedGroupView = nil

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let baseKnownWindows = scopedKnownWindows()
        let frontmostWindowID = currentFrontmostWindowID(
            in: baseKnownWindows.filter(WindowManager.belongsInTaskZone)
        )
        // `knownWindows` includes windows parked in the tray; `scopedWindows` is the subset that
        // actually gets task buttons. Virtual SM agent tabs inherit their terminal window's
        // minimized state, so the same predicate partitions them correctly.
        let knownWindows = smScopedWindows(baseWindows: baseKnownWindows)
        let scopedWindows = knownWindows.filter(WindowManager.belongsInTaskZone)
        let screen = ScreenGeometry.screen(for: displayID)
        let shouldGroupWindows = shouldGroupWindows(scopedWindows)
        if shouldGroupWindows {
            let items = orderedGroupedTaskItems(from: scopedWindows, knownWindows: knownWindows)
            var placedViews: [TaskZonePlacedView] = []
            var retainedItemIDs = Set<String>()

            for item in items {
                let itemID = groupedTaskItemID(for: item)
                let view = groupedTaskView(
                    for: item,
                    itemID: itemID,
                    frontmostPID: frontmostPID,
                    frontmostWindowID: frontmostWindowID
                )
                placedViews.append(
                    TaskZonePlacedView(
                        view: view,
                        zone: taskbarZone(for: item, on: screen)
                    )
                )
                retainedItemIDs.insert(itemID)

                switch item {
                case .group(let group):
                    if group.isExpanded {
                        expandedGroupView = view
                    }
                case .window:
                    break
                }
            }

            removeStaleTaskItemViews(retaining: retainedItemIDs)
            reconcileTaskZone(with: placedViews)
            schedulePreferredWidthNotification()
            return
        }

        if !shouldGroupWindows {
            expandedGroupID = nil
        }
        let orderedWindows = orderedUngroupedWindows(from: scopedWindows, knownWindows: knownWindows)
        let placedViews = orderedWindows.map { window in
            TaskZonePlacedView(
                view: taskButtonView(
                    for: window,
                    itemID: ungroupedTaskItemID(for: window),
                    frontmostPID: frontmostPID,
                    frontmostWindowID: frontmostWindowID,
                    dragItemID: ungroupedTaskItemID(for: window)
                ),
                zone: taskbarZone(for: window, on: screen)
            )
        }
        let retainedItemIDs = Set(orderedWindows.map(ungroupedTaskItemID(for:)))

        removeStaleTaskItemViews(retaining: retainedItemIDs)
        reconcileTaskZone(with: placedViews)
        schedulePreferredWidthNotification()
    }

    /// Every window DeskBar knows about on this display, minimized and hidden ones included.
    /// Only `WindowManager.belongsInTaskZone` members get task buttons — the rest are parked in
    /// the tray — but the ordering state still needs to hear about the parked ones so their slot
    /// survives until the window is genuinely gone. See `rebuildTaskZone()`.
    private func scopedKnownWindows() -> [WindowInfo] {
        guard let screen = ScreenGeometry.screen(for: displayID) else {
            return []
        }

        return windowManager.windows(on: screen)
    }

    /// The windows that actually get task buttons: known windows, SM agent tabs resolved, minus
    /// anything parked in the tray.
    private func scopedTaskZoneWindows() -> [WindowInfo] {
        smScopedWindows(baseWindows: scopedKnownWindows()).filter(WindowManager.belongsInTaskZone)
    }

    private func smScopedWindows(baseWindows: [WindowInfo]) -> [WindowInfo] {
        guard
            let smPluginService,
            settings.enableSessionManagerPlugin,
            ScreenGeometry.screen(for: displayID) != nil
        else {
            return baseWindows
        }

        return SMTaskWindowPlanner.scopedWindows(
            baseWindows: baseWindows,
            annotations: smPluginService.agentTabs,
            terminalTabCountByWindowID: smPluginService.terminalTabCountByWindowID,
            showAgentTitles: settings.showSessionManagerAgentTitles,
            frameProvider: { [windowManager] window in
                windowManager.frame(for: window)
            }
        )
    }

    private func terminalWindowHasNonAgentTabs(windowID: CGWindowID) -> Bool {
        guard let smPluginService else {
            return false
        }

        let agentTabCount = smPluginService.agentTabs.filter {
            $0.terminalWindowID == windowID
        }.count
        guard agentTabCount > 0 else {
            return false
        }

        guard let terminalTabCount = smPluginService.terminalTabCountByWindowID[windowID] else {
            return true
        }

        return terminalTabCount > agentTabCount
    }

    private func terminalWindowHasSelectedAgentTab(windowID: CGWindowID) -> Bool {
        smPluginService?.windowAnnotations[windowID] != nil
    }

    private func updateTaskbarLayout() {
        zonesStackView.edgeInsets = zoneEdgeInsets(usesCompactOuterInsets: lastAppliedUsesCompactOuterInsets)
        layoutSubtreeIfNeeded()
        schedulePreferredWidthNotification()
    }

    private func schedulePreferredWidthNotification() {
        guard !preferredWidthNotificationScheduled else {
            return
        }

        preferredWidthNotificationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }

            self.preferredWidthNotificationScheduled = false
            let width = self.preferredCompactWidth()
            if let lastNotifiedPreferredCompactWidth = self.lastNotifiedPreferredCompactWidth,
               abs(lastNotifiedPreferredCompactWidth - width) < 0.5 {
                return
            }

            self.lastNotifiedPreferredCompactWidth = width
            self.preferredWidthDidChange?()
        }
    }

    @objc
    private func openSettingsFromContextMenu(_ sender: Any?) {
        openSettingsHandler()
    }

    private func taskButtonView(
        for window: WindowInfo,
        itemID: String,
        frontmostPID: pid_t?,
        frontmostWindowID: String?,
        dragItemID: String?
    ) -> TaskButtonView {
        if let existingView = taskItemViews[itemID] as? TaskButtonView {
            existingView.update(
                windowInfo: window,
                isActive: isWindowActive(window, frontmostPID: frontmostPID, frontmostWindowID: frontmostWindowID),
                hasBadge: hasBadge(for: window.bundleIdentifier),
                isAccessibilityAvailable: permissionsManager.isAccessibilityGranted,
                runtimeState: runtimeState(for: window.pid),
                showsActivityOverlay: settings.enableActivityMode && isActivityModeActive,
                agentAnnotation: smAnnotation(for: window),
                pluginMenuConfiguration: smPluginMenuConfiguration(for: window)
            )
            return existingView
        }

        removeCachedTaskItemView(for: itemID)

        let buttonView = TaskButtonView(
            windowInfo: window,
            isActive: isWindowActive(window, frontmostPID: frontmostPID, frontmostWindowID: frontmostWindowID),
            hasBadge: hasBadge(for: window.bundleIdentifier),
            isAccessibilityAvailable: permissionsManager.isAccessibilityGranted,
            runtimeState: runtimeState(for: window.pid),
            showsActivityOverlay: settings.enableActivityMode && isActivityModeActive,
            agentAnnotation: smAnnotation(for: window),
            settings: settings,
            blacklistManager: blacklistManager,
            dragConfiguration: dragItemID.flatMap { [self] in
                makeTaskDragConfiguration(for: $0)
            },
            pluginMenuConfiguration: smPluginMenuConfiguration(for: window)
        ) { [weak self] windowInfo in
            self?.activate(windowInfo: windowInfo)
        }
        if let thumbnailService {
            buttonView.thumbnailProvider = { [weak thumbnailService] cgWindowID in
                await thumbnailService?.captureThumbnail(windowID: cgWindowID)
            }
        }
        buttonView.heightAnchor.constraint(equalToConstant: IconMetrics.rowHeight).isActive = true
        taskItemViews[itemID] = buttonView
        return buttonView
    }

    private func groupedTaskView(
        for item: TaskZoneItem,
        itemID: String,
        frontmostPID: pid_t?,
        frontmostWindowID: String?
    ) -> NSView {
        switch item {
        case .window(let window):
            return taskButtonView(
                for: window,
                itemID: itemID,
                frontmostPID: frontmostPID,
                frontmostWindowID: frontmostWindowID,
                dragItemID: groupedTaskItemID(for: window)
            )
        case .group(let group):
            if let existingView = taskItemViews[itemID] as? TaskZoneGroupContainerView {
                existingView.update(
                    group: group,
                    frontmostPID: frontmostPID,
                    frontmostWindowID: frontmostWindowID,
                    isActive: group.windows.contains {
                        isWindowActive($0, frontmostPID: frontmostPID, frontmostWindowID: frontmostWindowID)
                    },
                    hasBadge: hasBadge(for: group.id),
                    isAccessibilityAvailable: permissionsManager.isAccessibilityGranted,
                    groupRuntimeState: runtimeState(for: group),
                    showsActivityOverlay: settings.enableActivityMode && isActivityModeActive
                )
                return existingView
            }

            removeCachedTaskItemView(for: itemID)

            let groupView = TaskZoneGroupContainerView(
                group: group,
                frontmostPID: frontmostPID,
                frontmostWindowID: frontmostWindowID,
                isActive: group.windows.contains {
                    isWindowActive($0, frontmostPID: frontmostPID, frontmostWindowID: frontmostWindowID)
                },
                hasBadge: hasBadge(for: group.id),
                isAccessibilityAvailable: permissionsManager.isAccessibilityGranted,
                groupRuntimeState: runtimeState(for: group),
                showsActivityOverlay: settings.enableActivityMode && isActivityModeActive,
                settings: settings,
                blacklistManager: blacklistManager,
                dragConfiguration: makeTaskDragConfiguration(for: groupedTaskItemID(forGroupID: group.id)),
                badgeProvider: { [weak self] bundleIdentifier in
                    self?.hasBadge(for: bundleIdentifier) ?? false
                },
                runtimeStateProvider: { [weak self] pid in
                    self?.runtimeState(for: pid) ?? AppRuntimeState()
                },
                agentAnnotationProvider: { [weak self] window in
                    self?.smAnnotation(for: window)
                },
                pluginMenuConfigurationProvider: { [weak self] window in
                    self?.smPluginMenuConfiguration(for: window)
                },
                windowActiveProvider: { [weak self] window, frontmostPID, frontmostWindowID in
                    self?.isWindowActive(
                        window,
                        frontmostPID: frontmostPID,
                        frontmostWindowID: frontmostWindowID
                    ) ?? (window.pid == frontmostPID)
                },
                activationHandler: { [weak self] in
                    self?.toggleGroupExpansion(for: group.id)
                },
                windowActivationHandler: { [weak self] windowInfo in
                    self?.activate(windowInfo: windowInfo)
                }
            )
            taskItemViews[itemID] = groupView
            return groupView
        }
    }

    private func removeCachedTaskItemView(for itemID: String) {
        guard let view = taskItemViews.removeValue(forKey: itemID) else {
            return
        }

        if let stackView = view.superview as? NSStackView {
            stackView.removeArrangedSubview(view)
        }
        view.removeFromSuperview()
    }

    private func removeStaleTaskItemViews(retaining retainedItemIDs: Set<String>) {
        let staleItemIDs = Set(taskItemViews.keys).subtracting(retainedItemIDs)
        for itemID in staleItemIDs {
            removeCachedTaskItemView(for: itemID)
        }
    }

    private func orderedUngroupedWindows(
        from windows: [WindowInfo],
        knownWindows: [WindowInfo]
    ) -> [WindowInfo] {
        let windows = uniqueWindowsByUngroupedTaskItemID(windows)
        let ids = windows.map(ungroupedTaskItemID(for:))
        ungroupedTaskOrderState.reconcile(
            currentIDs: ids,
            knownIDs: Set(knownWindows.map(ungroupedTaskItemID(for:)))
        )

        let orderedIDs = ungroupedTaskOrderState.arrangedIDs(for: ids)
        let windowsByID = Dictionary(preservingFirstValues: windows.map { (ungroupedTaskItemID(for: $0), $0) })
        return applyingPersistentAppOrder(orderedIDs.compactMap { windowsByID[$0] }, appKey: appOrderKey(for:))
    }

    private func uniqueWindowsByUngroupedTaskItemID(_ windows: [WindowInfo]) -> [WindowInfo] {
        var seenItemIDs = Set<String>()
        return windows.filter { window in
            seenItemIDs.insert(ungroupedTaskItemID(for: window)).inserted
        }
    }

    private func orderedGroupedTaskItems(
        from windows: [WindowInfo],
        knownWindows: [WindowInfo]
    ) -> [TaskZoneItem] {
        let items = groupedTaskItems(from: windows)
        let ids = items.map(groupedTaskItemID(for:))
        groupedTaskOrderState.reconcile(
            currentIDs: ids,
            knownIDs: Set(knownWindows.map(groupedTaskItemID(for:)))
        )

        let orderedIDs = groupedTaskOrderState.arrangedIDs(for: ids)
        let itemsByID = Dictionary(preservingFirstValues: items.map { (groupedTaskItemID(for: $0), $0) })
        return applyingPersistentAppOrder(orderedIDs.compactMap { itemsByID[$0] }, appKey: appOrderKey(for:))
    }

    private func groupedTaskItems(from windows: [WindowInfo]) -> [TaskZoneItem] {
        var groups: [AppGroup] = []
        var groupIndexes: [String: Int] = [:]

        for window in windows {
            let groupID = resolvedGroupID(for: window)

            if let index = groupIndexes[groupID] {
                groups[index].windows.append(window)
            } else {
                groupIndexes[groupID] = groups.count
                groups.append(
                    AppGroup(
                        id: groupID,
                        appName: window.appName,
                        icon: window.icon,
                        windows: [window]
                    )
                )
            }
        }

        let multiWindowGroupIDs = Set(
            groups
                .filter { $0.windowCount > 1 }
                .map(\.id)
        )

        if let expandedGroupID, !multiWindowGroupIDs.contains(expandedGroupID) {
            self.expandedGroupID = nil
        }

        return groups.map { group in
            if group.windowCount == 1, let window = group.windows.first {
                return .window(window)
            }

            var expandedGroup = group
            expandedGroup.isExpanded = expandedGroup.id == expandedGroupID
            return .group(expandedGroup)
        }
    }

    private func reconcileTaskZone(with placedViews: [TaskZonePlacedView]) {
        let leftViews = placedViews.filter { $0.zone == .left }.map(\.view)
        let neutralViews = placedViews.filter { $0.zone == .neutral }.map(\.view)
        let rightViews = placedViews.filter { $0.zone == .right }.map(\.view)
        let hasLeftViews = !leftViews.isEmpty
        let hasNeutralViews = !neutralViews.isEmpty
        let hasRightViews = !rightViews.isEmpty
        reconcileArrangedSubviews(leftViews, in: leftTaskZoneStackView)
        reconcileArrangedSubviews(neutralViews, in: neutralTaskZoneStackView)
        reconcileArrangedSubviews(rightViews, in: rightTaskZoneStackView)

        leftTaskZoneStackView.isHidden = !hasLeftViews
        neutralTaskZoneStackView.isHidden = !hasNeutralViews
        rightTaskZoneStackView.isHidden = !hasRightViews

        let separatesLeftAndNeutral = hasLeftViews && hasNeutralViews
        let separatesNeutralAndRight = hasNeutralViews && hasRightViews
        let separatesLeftAndRight = hasLeftViews && hasRightViews && !hasNeutralViews
        leftTaskZoneSeparatorView.isHidden = !(separatesLeftAndNeutral || separatesLeftAndRight)
        rightTaskZoneSeparatorView.isHidden = !separatesNeutralAndRight
        applyResponsiveWidthCapsNowOrSchedule()
    }

    private func taskbarZone(for item: TaskZoneItem, on screen: NSScreen?) -> TaskbarWindowZone {
        switch item {
        case .window(let window):
            return taskbarZone(for: window, on: screen)
        case .group(let group):
            let zones = group.windows.map { taskbarZone(for: $0, on: screen) }
            guard let firstZone = zones.first,
                  zones.allSatisfy({ $0 == firstZone })
            else {
                return .neutral
            }

            return firstZone
        }
    }

    /// The task zone group a window goes in: the side of the screen it fills,
    /// or the middle group for every window when grouping by side is off.
    static func taskbarZone(
        groupingByScreenSide: Bool,
        sideZone: () -> TaskbarWindowZone
    ) -> TaskbarWindowZone {
        groupingByScreenSide ? sideZone() : .neutral
    }

    private func taskbarZone(for window: WindowInfo, on screen: NSScreen?) -> TaskbarWindowZone {
        Self.taskbarZone(groupingByScreenSide: settings.groupWindowsByScreenSide) {
            screenSideZone(for: window, on: screen)
        }
    }

    private func screenSideZone(for window: WindowInfo, on screen: NSScreen?) -> TaskbarWindowZone {
        guard let screen else {
            return .neutral
        }

        if let annotation = smAnnotation(for: window),
           let sourceWindow = scopedKnownWindows().first(where: { $0.cgWindowID == annotation.terminalWindowID }) {
            return windowManager.taskbarZone(for: sourceWindow, on: screen)
        }

        if let annotation = smAnnotation(for: window),
           let terminalFrame = annotation.terminalFrame {
            return ScreenGeometry.taskbarZone(
                for: terminalFrame,
                onDisplay: ScreenGeometry.displayBounds(for: screen),
                topInset: ScreenGeometry.topInset(for: screen),
                taskbarHeight: settings.taskbarHeight
            )
        }

        return windowManager.taskbarZone(for: window, on: screen)
    }

    private func currentFrontmostWindowID(in visibleWindows: [WindowInfo]) -> String? {
        guard let application = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        let matchingVisibleWindows = visibleWindows.filter { $0.pid == application.processIdentifier }
        guard !matchingVisibleWindows.isEmpty else {
            return nil
        }

        if let windowID = topmostCGWindowID(
            for: application.processIdentifier,
            in: matchingVisibleWindows
        ) {
            return windowID
        }

        let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
        let prioritizedAttributes: [CFString] = [
            kAXFocusedWindowAttribute as CFString,
            kAXMainWindowAttribute as CFString
        ]

        for attribute in prioritizedAttributes {
            if let element = copyWindowAttribute(from: applicationElement, attribute: attribute),
               let windowID = matchingVisibleWindowID(for: element, in: matchingVisibleWindows) {
                return windowID
            }
        }

        return matchingVisibleWindows.count == 1 ? matchingVisibleWindows.first?.id : nil
    }

    private func topmostCGWindowID(
        for pid: pid_t,
        in matchingVisibleWindows: [WindowInfo]
    ) -> String? {
        let trackedCGWindowIDs = Set(matchingVisibleWindows.compactMap(\.cgWindowID))
        guard !trackedCGWindowIDs.isEmpty else {
            return nil
        }

        let options = CGWindowListOption(arrayLiteral: .optionOnScreenOnly, .excludeDesktopElements)
        guard
            let windowInfoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
        else {
            return nil
        }

        for windowInfo in windowInfoList {
            guard
                let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t,
                ownerPID == pid,
                let layer = windowInfo[kCGWindowLayer as String] as? Int,
                layer == 0,
                let windowNumber = windowInfo[kCGWindowNumber as String] as? CGWindowID,
                trackedCGWindowIDs.contains(windowNumber)
            else {
                continue
            }

            return "\(pid)-\(windowNumber)"
        }

        return nil
    }

    private func isWindowActive(
        _ window: WindowInfo,
        frontmostPID: pid_t?,
        frontmostWindowID: String?
    ) -> Bool {
        if let annotation = smAnnotation(for: window) {
            return window.pid == frontmostPID &&
                frontmostWindowID == "\(window.pid)-\(annotation.terminalWindowID)"
        }

        if window.bundleIdentifier == SMPluginService.terminalBundleIdentifier,
           let cgWindowID = window.cgWindowID,
           terminalWindowHasNonAgentTabs(windowID: cgWindowID),
           terminalWindowHasSelectedAgentTab(windowID: cgWindowID) {
            return false
        }

        if let frontmostWindowID {
            return window.id == frontmostWindowID
        }

        return window.pid == frontmostPID
    }

    private func matchingVisibleWindowID(for element: AXUIElement, in windows: [WindowInfo]) -> String? {
        if let cgWindowID = axWindowID(for: element),
           let matchedWindow = windows.first(where: { $0.cgWindowID == cgWindowID }) {
            return matchedWindow.id
        }

        let normalizedTitle = axTitle(for: element) ?? ""
        if !normalizedTitle.isEmpty,
           let matchedWindow = windows.first(where: {
               $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedTitle
           }) {
            return matchedWindow.id
        }

        return windows.count == 1 ? windows.first?.id : nil
    }

    private func copyWindowAttribute(from element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?

        guard
            AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
            let value
        else {
            return nil
        }

        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) == AXUIElementGetTypeID() else {
            return nil
        }

        return unsafeBitCast(cfValue, to: AXUIElement.self)
    }

    private func makeTaskDragConfiguration(for itemID: String) -> TaskButtonDragConfiguration {
        TaskButtonDragConfiguration(
            payload: DeskBarDragPayload(zone: .task, itemID: itemID),
            validateDrop: { [weak self] payload, edge in
                self?.validateTaskDrop(payload: payload, targetItemID: itemID, edge: edge) ?? false
            },
            acceptDrop: { [weak self] payload, edge in
                self?.acceptTaskDrop(payload: payload, targetItemID: itemID, edge: edge) ?? false
            }
        )
    }

    private func validateTaskDrop(
        payload: DeskBarDragPayload,
        targetItemID: String,
        edge: DeskBarDropEdge
    ) -> Bool {
        guard settings.dragReorder, payload.zone == .task else {
            return false
        }

        return reorderedItemIDs(
            currentIDs: currentTaskOrderIDs(),
            movingItemID: payload.itemID,
            targetItemID: targetItemID,
            edge: edge
        ) != nil
    }

    private func acceptTaskDrop(
        payload: DeskBarDragPayload,
        targetItemID: String,
        edge: DeskBarDropEdge
    ) -> Bool {
        guard let reorderedIDs = reorderedItemIDs(
            currentIDs: currentTaskOrderIDs(),
            movingItemID: payload.itemID,
            targetItemID: targetItemID,
            edge: edge
        ) else {
            return false
        }

        if shouldGroupWindows(scopedTaskZoneWindows()) {
            groupedTaskOrderState.applyManualOrder(reorderedIDs, userPositionedItemID: payload.itemID)
        } else {
            ungroupedTaskOrderState.applyManualOrder(reorderedIDs, userPositionedItemID: payload.itemID)
        }

        if settings.keepAppOrder {
            let appKeyByItemID = currentTaskAppKeysByItemID()
            let keyedIDs = reorderedIDs.filter { appKeyByItemID[$0] != nil }
            var appOrder = settings.persistentAppOrder
            appOrder.applyManualOrder(
                keyedIDs.compactMap { appKeyByItemID[$0] },
                movedIndex: keyedIDs.firstIndex(of: payload.itemID)
            )
            settings.persistentAppOrder = appOrder
            settings.persistentAppOrderChangedByDrag.send(ObjectIdentifier(self))
        }

        rebuildTaskZone()
        return true
    }

    private func currentTaskOrderIDs() -> [String] {
        let scopedWindows = scopedTaskZoneWindows()

        let orderedIDs: [String]
        if shouldGroupWindows(scopedWindows) {
            let items = groupedTaskItems(from: scopedWindows)
            orderedIDs = groupedTaskOrderState.arrangedIDs(for: items.map(groupedTaskItemID(for:)))
        } else {
            orderedIDs = ungroupedTaskOrderState.arrangedIDs(for: scopedWindows.map(ungroupedTaskItemID(for:)))
        }

        guard settings.keepAppOrder else {
            return orderedIDs
        }
        let appKeyByItemID = currentTaskAppKeysByItemID()
        return settings.persistentAppOrder.arranged(orderedIDs) { appKeyByItemID[$0] ?? $0 }
    }

    private func currentTaskAppKeysByItemID() -> [String: String] {
        let scopedWindows = scopedTaskZoneWindows()
        if shouldGroupWindows(scopedWindows) {
            return Dictionary(preservingFirstValues: groupedTaskItems(from: scopedWindows).map {
                (groupedTaskItemID(for: $0), appOrderKey(for: $0))
            })
        }
        return Dictionary(preservingFirstValues: scopedWindows.map {
            (ungroupedTaskItemID(for: $0), appOrderKey(for: $0))
        })
    }

    /// With "Keep apps in a fixed order" on, sorts the task zone by the saved
    /// per-app order and records apps seen for the first time at its end.
    private func applyingPersistentAppOrder<Item>(_ items: [Item], appKey: (Item) -> String) -> [Item] {
        guard settings.keepAppOrder else {
            return items
        }

        var appOrder = settings.persistentAppOrder
        if appOrder.register(items.map(appKey)) {
            settings.persistentAppOrder = appOrder
        }
        return appOrder.arranged(items, appKey: appKey)
    }

    private func appOrderKey(for window: WindowInfo) -> String {
        if let bundleIdentifier = window.bundleIdentifier, !bundleIdentifier.isEmpty {
            return bundleIdentifier
        }
        return "name:\(window.appName)"
    }

    private func appOrderKey(for item: TaskZoneItem) -> String {
        switch item {
        case .window(let window):
            return appOrderKey(for: window)
        case .group(let group):
            return group.windows.first.map(appOrderKey(for:)) ?? group.id
        }
    }

    private func reorderedItemIDs(
        currentIDs: [String],
        movingItemID: String,
        targetItemID: String,
        edge: DeskBarDropEdge
    ) -> [String]? {
        guard
            movingItemID != targetItemID,
            let sourceIndex = currentIDs.firstIndex(of: movingItemID),
            let targetIndex = currentIDs.firstIndex(of: targetItemID)
        else {
            return nil
        }

        var reorderedIDs = currentIDs
        reorderedIDs.remove(at: sourceIndex)

        let adjustedTargetIndex = sourceIndex < targetIndex ? targetIndex - 1 : targetIndex
        let insertionIndex = edge == .leading ? adjustedTargetIndex : adjustedTargetIndex + 1
        reorderedIDs.insert(movingItemID, at: min(max(insertionIndex, 0), reorderedIDs.count))

        return reorderedIDs == currentIDs ? nil : reorderedIDs
    }

    private func groupedTaskItemID(for item: TaskZoneItem) -> String {
        switch item {
        case .window(let window):
            return groupedTaskItemID(for: window)
        case .group(let group):
            return groupedTaskItemID(forGroupID: group.id)
        }
    }

    private func groupedTaskItemID(for window: WindowInfo) -> String {
        groupedTaskItemID(forGroupID: resolvedGroupID(for: window))
    }

    private func groupedTaskItemID(forGroupID groupID: String) -> String {
        "group:\(groupID)"
    }

    private func ungroupedTaskItemID(for window: WindowInfo) -> String {
        ungroupedTaskItemID(forWindowID: window.id)
    }

    private func ungroupedTaskItemID(forWindowID windowID: String) -> String {
        "window:\(windowID)"
    }

    private func resolvedGroupID(for window: WindowInfo) -> String {
        if let annotation = smAnnotation(for: window) {
            return "sm-agent-\(annotation.sessionID)"
        }

        if let bundleIdentifier = window.bundleIdentifier, !bundleIdentifier.isEmpty {
            return bundleIdentifier
        }

        return "pid-\(window.pid)-\(window.appName)"
    }

    private func hasBadge(for bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else {
            return false
        }

        return badgeMonitor.appBadges[bundleIdentifier] ?? false
    }

    private func runtimeState(for pid: pid_t) -> AppRuntimeState {
        var state = appStateMonitor.state(for: pid)

        if !settings.flashAttentionIndicators {
            state.needsAttention = false
        }

        if !settings.showProgressIndicators {
            state.progressFraction = nil
        }

        return state
    }

    private func runtimeState(for group: AppGroup) -> AppRuntimeState {
        let memberStates = group.windows.map { runtimeState(for: $0.pid) }
        let cpuSamples = memberStates.compactMap(\.cpuPercent)
        let memorySamples = memberStates.compactMap(\.memoryMB)

        return AppRuntimeState(
            isLaunching: memberStates.contains(where: \.isLaunching),
            needsAttention: memberStates.contains(where: \.needsAttention),
            cpuPercent: cpuSamples.isEmpty ? nil : cpuSamples.reduce(0, +),
            memoryMB: memorySamples.isEmpty ? nil : memorySamples.reduce(0, +),
            progressFraction: memberStates.compactMap(\.normalizedProgressFraction).max()
        )
    }

    private func smAnnotation(for window: WindowInfo) -> SMAgentWindowAnnotation? {
        guard settings.enableSessionManagerPlugin else {
            return nil
        }

        if let provisionalID = window.provisionalID,
           provisionalID.hasPrefix("sm-agent:") {
            let sessionID = String(provisionalID.dropFirst("sm-agent:".count))
            return smPluginService?.agentTabs.first { $0.sessionID == sessionID }
        }

        guard
            window.bundleIdentifier == SMPluginService.terminalBundleIdentifier,
            let cgWindowID = window.cgWindowID
        else {
            return nil
        }

        guard !terminalWindowHasNonAgentTabs(windowID: cgWindowID) else {
            return nil
        }

        return smPluginService?.windowAnnotations[cgWindowID]
    }

    private func smVirtualWindowID(for annotation: SMAgentWindowAnnotation) -> String {
        SMTaskWindowPlanner.virtualWindowID(for: annotation)
    }

    private func smPluginMenuConfiguration(for window: WindowInfo) -> TaskButtonPluginMenuConfiguration? {
        guard
            settings.enableSessionManagerPlugin,
            settings.enableSessionManagerTerminalActions
        else {
            return nil
        }

        if let annotation = smAnnotation(for: window) {
            return smAgentPluginMenuConfiguration(for: annotation)
        }

        guard let watchAnnotation = smWatchAnnotation(for: window) else {
            return nil
        }

        return TaskButtonPluginMenuConfiguration(
            buttonTitle: "sm",
            tintColor: watchAnnotation.aggregateState.color,
            showsActionButton: settings.showSessionManagerActionButton,
            menuProvider: { [weak self] in
                self?.makeSMWatchMenu(annotation: watchAnnotation) ?? NSMenu()
            }
        )
    }

    private func smWatchAnnotation(for window: WindowInfo) -> SMWatchWindowAnnotation? {
        guard
            window.bundleIdentifier == SMPluginService.terminalBundleIdentifier,
            let cgWindowID = window.cgWindowID
        else {
            return nil
        }

        return smPluginService?.watchWindows.first {
            $0.terminalWindowID == cgWindowID && $0.isSelectedTerminalTab
        }
    }

    private func makeSMWatchMenu(annotation: SMWatchWindowAnnotation) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(metadataItem("SM Watch"))
        menu.addItem(metadataItem("Active: \(annotation.summary.activeCount) - Thinking: \(annotation.summary.thinkingCount) - Inactive: \(annotation.summary.inactiveCount)"))
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open SM Watch", action: #selector(openSMWatch(_:)), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let newItem = NSMenuItem(title: "New SM Watch Window", action: #selector(openNewSMWatchWindow(_:)), keyEquivalent: "")
        newItem.target = self
        menu.addItem(newItem)

        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshSMPlugin(_:)), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        return menu
    }

    private func metadataItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc
    private func openSMWatch(_ sender: Any?) {
        smPluginService?.openOrActivateWatch()
    }

    @objc
    private func openNewSMWatchWindow(_ sender: Any?) {
        smPluginService?.openNewWatchWindow()
    }

    @objc
    private func refreshSMPlugin(_ sender: Any?) {
        smPluginService?.refresh(forceTerminalMapping: true)
    }

    private func smAgentPluginMenuConfiguration(for annotation: SMAgentWindowAnnotation) -> TaskButtonPluginMenuConfiguration {
        TaskButtonPluginMenuConfiguration(
            buttonTitle: "sm",
            tintColor: annotation.activityState.color,
            showsActionButton: settings.showSessionManagerActionButton,
            menuProvider: { [weak self] in
                SMPluginAgentMenuFactory.makeMenu(
                    annotation: annotation,
                    target: self,
                    action: #selector(TaskbarContentView.handleSMPluginMenuCommand(_:))
                )
            }
        )
    }

    @objc
    private func handleSMPluginMenuCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? SMPluginAgentMenuCommand else {
            return
        }

        switch command.action {
        case .copySessionID:
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(command.annotation.sessionID, forType: .string)
        case .rename:
            smPluginService?.rename(
                annotation: command.annotation,
                presentationView: command.presentationView
            )
        case .openTerminalLikeThis:
            smPluginService?.openTerminalLike(annotation: command.annotation, inWorkingDirectory: true)
        case .retire:
            smPluginService?.retire(annotation: command.annotation, closeTerminal: false)
        case .retireAndClose:
            smPluginService?.retire(annotation: command.annotation, closeTerminal: true)
        }
    }

    private func shouldGroupWindows(_ windows: [WindowInfo]) -> Bool {
        switch settings.groupingMode {
        case .never:
            return false
        case .always:
            return true
        case .automatic:
            let groupIDs = windows.map(resolvedGroupID(for:))
            guard Set(groupIDs).count < groupIDs.count else {
                return false
            }

            return estimatedUngroupedWidth(for: windows) > availableTaskZoneWidth
        }
    }

    private var availableTaskZoneWidth: CGFloat {
        let width = availableTaskZoneContentWidth
        return width > 0 ? width : max(taskZoneLayoutStackView.bounds.width, 320)
    }

    private var availableTaskZoneContentWidth: CGFloat {
        let contentWidth = bounds.width > 0 ? bounds.width : zonesStackView.bounds.width
        guard contentWidth > 0 else {
            return 0
        }

        let fixedZoneWidth =
            launcherZoneView.preferredContentWidth() +
            (sessionManagerWidgetView?.preferredContentWidth() ?? 0) +
            systemResourceWidgetView.preferredContentWidth() +
            runningAppTrayView.minimumOverflowContentWidth() +
            zoneEdgeInsetsWidth(compactZoneEdgeInsets)

        return max(0, contentWidth - fixedZoneWidth)
    }

    private func applyResponsiveWidthCaps() {
        let contentWidth = availableContentWidth
        guard Self.hasMeasuredResponsiveContentWidth(contentWidth) else {
            return
        }

        let fullMeasurement = taskZoneWidthMeasurement(usesAdaptiveTaskWidth: false, includesEdgeSpacers: true)
        let fixedZoneWidth =
            launcherZoneView.preferredContentWidth() +
            (sessionManagerWidgetView?.preferredContentWidth() ?? 0) +
            systemResourceWidgetView.preferredContentWidth() +
            runningAppTrayView.plannedContentWidth(visibleApplicationCapacity: nil) +
            zoneEdgeInsetsWidth(regularZoneEdgeInsets)
        let fullPreferredWidth = fixedZoneWidth + fullMeasurement.preferredWidth
        let usesAdaptiveTaskLayout = fullPreferredWidth > contentWidth + 0.5
        let usesCompactOuterInsets = Self.shouldUseCompactOuterInsets(
            contentWidth: contentWidth,
            usesAdaptiveTaskLayout: usesAdaptiveTaskLayout
        )
        let usesTaskZoneEdgeSpacers = Self.shouldShowTaskZoneEdgeSpacers(
            contentWidth: contentWidth,
            usesAdaptiveTaskLayout: usesAdaptiveTaskLayout
        )
        let layoutBudgetContentWidth = Self.layoutBudgetContentWidth(
            contentWidth: contentWidth,
            usesCompactOuterInsets: usesCompactOuterInsets
        )

        let measurement = taskZoneWidthMeasurement(
            usesAdaptiveTaskWidth: usesAdaptiveTaskLayout,
            includesEdgeSpacers: usesTaskZoneEdgeSpacers
        )
        let taskMinimumWidth = measurement.fixedWidth + measurement.taskButtonItems.reduce(0) {
            $0 + $1.minimumWidth
        }
        let trayVisibleApplicationCapacity: Int?
        let effectiveFixedZoneWidth: CGFloat

        if usesAdaptiveTaskLayout {
            let nonTrayFixedWidth =
                launcherZoneView.preferredContentWidth() +
                (sessionManagerWidgetView?.preferredContentWidth() ?? 0) +
                systemResourceWidgetView.preferredContentWidth() +
                zoneEdgeInsetsWidth(compactZoneEdgeInsets)
            let availableTrayWidth = layoutBudgetContentWidth - nonTrayFixedWidth - taskMinimumWidth
            trayVisibleApplicationCapacity = runningAppTrayView.visibleApplicationCapacity(
                fitting: availableTrayWidth
            )
            effectiveFixedZoneWidth =
                nonTrayFixedWidth +
                runningAppTrayView.plannedContentWidth(
                    visibleApplicationCapacity: trayVisibleApplicationCapacity
                )
        } else {
            trayVisibleApplicationCapacity = nil
            effectiveFixedZoneWidth =
                launcherZoneView.preferredContentWidth() +
                (sessionManagerWidgetView?.preferredContentWidth() ?? 0) +
                systemResourceWidgetView.preferredContentWidth() +
                runningAppTrayView.plannedContentWidth(visibleApplicationCapacity: nil) +
                zoneEdgeInsetsWidth(usesCompactOuterInsets ? compactZoneEdgeInsets : regularZoneEdgeInsets)
        }

        let widthCap = TaskbarWidthPlanner.uniformWidthCap(
            availableWidth: layoutBudgetContentWidth,
            fixedWidth: effectiveFixedZoneWidth + measurement.fixedWidth,
            items: measurement.taskButtonItems
        )
        let taskZoneContainerWidth = Self.taskZoneContainerWidth(
            contentWidth: contentWidth,
            effectiveFixedZoneWidth: effectiveFixedZoneWidth
        )

        let preferredWidthAffectingStateChanged =
            lastAppliedTrayVisibleApplicationCapacity != trayVisibleApplicationCapacity ||
            lastAppliedUsesCompactOuterInsets != usesCompactOuterInsets
        let layoutStateChanged =
            needsTaskWidthModeReapply ||
            lastAppliedUsesAdaptiveTaskLayout != usesAdaptiveTaskLayout ||
            !approximatelyEqual(lastAppliedTaskWidthCap, widthCap) ||
            !approximatelyEqual(lastAppliedTaskZoneContainerWidth, taskZoneContainerWidth) ||
            preferredWidthAffectingStateChanged

        guard layoutStateChanged else {
            return
        }

        needsTaskWidthModeReapply = false
        lastAppliedUsesAdaptiveTaskLayout = usesAdaptiveTaskLayout
        lastAppliedTaskWidthCap = widthCap
        lastAppliedTrayVisibleApplicationCapacity = trayVisibleApplicationCapacity
        lastAppliedUsesCompactOuterInsets = usesCompactOuterInsets
        lastAppliedTaskZoneContainerWidth = taskZoneContainerWidth

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            taskZoneContainerWidthConstraint?.constant = taskZoneContainerWidth
            zonesStackView.edgeInsets = zoneEdgeInsets(usesCompactOuterInsets: usesCompactOuterInsets)
            runningAppTrayView.setVisibleApplicationCapacity(
                trayVisibleApplicationCapacity,
                notifiesPreferredWidthChange: false
            )
            setTaskZoneEdgeSpacersVisible(usesTaskZoneEdgeSpacers)
            taskButtonViews().forEach {
                $0.setWidthMode(usesAdaptiveWidth: usesAdaptiveTaskLayout, widthCap: widthCap)
            }
        }

        if preferredWidthAffectingStateChanged {
            schedulePreferredWidthNotification()
        }
    }

    private func zoneEdgeInsetsWidth(_ edgeInsets: NSEdgeInsets) -> CGFloat {
        edgeInsets.left + edgeInsets.right
    }

    private func zoneEdgeInsets(usesCompactOuterInsets: Bool) -> NSEdgeInsets {
        let verticalInset = max(0, floor((settings.taskbarHeight - minimumZoneContentHeight) / 2))
        let horizontalInset: CGFloat = usesCompactOuterInsets ? 0 : 10
        return NSEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
    }

    static func shouldUseCompactOuterInsets(
        contentWidth: CGFloat,
        usesAdaptiveTaskLayout: Bool
    ) -> Bool {
        usesAdaptiveTaskLayout || contentWidth <= compactOuterInsetContentWidthThreshold
    }

    static func shouldShowTaskZoneEdgeSpacers(
        contentWidth: CGFloat,
        usesAdaptiveTaskLayout: Bool
    ) -> Bool {
        !shouldUseCompactOuterInsets(
            contentWidth: contentWidth,
            usesAdaptiveTaskLayout: usesAdaptiveTaskLayout
        )
    }

    static func taskZoneLayoutTrailingPriority(
        usesEdgeSpacers: Bool
    ) -> NSLayoutConstraint.Priority {
        usesEdgeSpacers ? .required : .defaultLow
    }

    static func layoutBudgetContentWidth(
        contentWidth: CGFloat,
        usesCompactOuterInsets: Bool
    ) -> CGFloat {
        max(0, contentWidth - (usesCompactOuterInsets ? compactTrailingOverflowGuardWidth : 0))
    }

    static func taskZoneContainerWidth(
        contentWidth: CGFloat,
        effectiveFixedZoneWidth: CGFloat
    ) -> CGFloat {
        max(0, contentWidth - effectiveFixedZoneWidth)
    }

    static func hasMeasuredResponsiveContentWidth(_ contentWidth: CGFloat) -> Bool {
        contentWidth >= minimumResponsiveContentWidth
    }

    private func scheduleResponsiveWidthUpdate() {
        guard !responsiveWidthUpdateScheduled else {
            return
        }

        responsiveWidthUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            guard self.responsiveWidthUpdateScheduled else {
                return
            }

            self.responsiveWidthUpdateScheduled = false
            self.applyResponsiveWidthCaps()
        }
    }

    private func applyResponsiveWidthCapsNowOrSchedule() {
        guard Self.hasMeasuredResponsiveContentWidth(availableContentWidth) else {
            scheduleResponsiveWidthUpdate()
            return
        }

        responsiveWidthUpdateScheduled = false
        applyResponsiveWidthCaps()
    }

    private var availableContentWidth: CGFloat {
        let contentWidth = bounds.width > 0 ? bounds.width : zonesStackView.bounds.width
        return max(0, contentWidth)
    }

    private func taskZoneWidthMeasurement(
        usesAdaptiveTaskWidth: Bool,
        includesEdgeSpacers: Bool
    ) -> TaskZoneWidthMeasurement {
        let leftMeasurement = taskZoneStackMeasurement(
            for: leftTaskZoneStackView,
            usesAdaptiveTaskWidth: usesAdaptiveTaskWidth
        )
        let neutralMeasurement = taskZoneStackMeasurement(
            for: neutralTaskZoneStackView,
            usesAdaptiveTaskWidth: usesAdaptiveTaskWidth
        )
        let rightMeasurement = taskZoneStackMeasurement(
            for: rightTaskZoneStackView,
            usesAdaptiveTaskWidth: usesAdaptiveTaskWidth
        )
        let hasLeftContent = !leftTaskZoneStackView.isHidden && leftMeasurement.hasContent
        let hasNeutralContent = !neutralTaskZoneStackView.isHidden && neutralMeasurement.hasContent
        let hasRightContent = !rightTaskZoneStackView.isHidden && rightMeasurement.hasContent
        let hasTaskContent = hasLeftContent || hasNeutralContent || hasRightContent

        guard hasTaskContent else {
            return TaskZoneWidthMeasurement()
        }

        var measurement = TaskZoneWidthMeasurement()
        var componentCount = 0

        if includesEdgeSpacers {
            measurement.fixedWidth += compactTaskZoneSpacerWidth
            componentCount += 1
        }

        if hasLeftContent {
            measurement.append(leftMeasurement)
            componentCount += 1
        }

        if !leftTaskZoneSeparatorView.isHidden {
            measurement.fixedWidth += preferredWidth(for: leftTaskZoneSeparatorView)
            componentCount += 1
        }

        if hasNeutralContent {
            measurement.append(neutralMeasurement)
            componentCount += 1
        }

        if !rightTaskZoneSeparatorView.isHidden {
            measurement.fixedWidth += preferredWidth(for: rightTaskZoneSeparatorView)
            componentCount += 1
        }

        if hasRightContent {
            measurement.append(rightMeasurement)
            componentCount += 1
        }

        if includesEdgeSpacers {
            measurement.fixedWidth += compactTaskZoneSpacerWidth
            componentCount += 1
        }
        measurement.fixedWidth += CGFloat(max(componentCount - 1, 0)) * taskZoneGroupSpacing
        return measurement
    }

    private func taskZoneStackMeasurement(
        for stackView: NSStackView,
        usesAdaptiveTaskWidth: Bool
    ) -> TaskZoneWidthMeasurement {
        let visibleSubviews = stackView.arrangedSubviews.filter { !$0.isHidden }
        guard !visibleSubviews.isEmpty else {
            return TaskZoneWidthMeasurement()
        }

        var measurement = TaskZoneWidthMeasurement()
        visibleSubviews.forEach {
            measurement.append(
                taskZoneItemMeasurement(for: $0, usesAdaptiveTaskWidth: usesAdaptiveTaskWidth)
            )
        }
        measurement.fixedWidth += CGFloat(visibleSubviews.count - 1) * stackView.spacing
        return measurement
    }

    private func taskZoneItemMeasurement(
        for view: NSView,
        usesAdaptiveTaskWidth: Bool
    ) -> TaskZoneWidthMeasurement {
        if let taskButtonView = view as? TaskButtonView {
            return TaskZoneWidthMeasurement(taskButtonItems: [
                taskButtonView.widthPlanItem(usesAdaptiveWidth: usesAdaptiveTaskWidth)
            ])
        }

        if let groupContainerView = view as? TaskZoneGroupContainerView {
            return groupContainerView.widthMeasurement(usesAdaptiveTaskWidth: usesAdaptiveTaskWidth)
        }

        return TaskZoneWidthMeasurement(fixedWidth: preferredWidth(for: view))
    }

    private func setTaskZoneEdgeSpacersVisible(_ isVisible: Bool) {
        clusterLeadingSpacerView.isHidden = !isVisible
        clusterTrailingSpacerView.isHidden = !isVisible
        taskZoneLayoutTrailingConstraint?.priority = Self.taskZoneLayoutTrailingPriority(
            usesEdgeSpacers: isVisible
        )
    }

    private func taskButtonViews() -> [TaskButtonView] {
        [leftTaskZoneStackView, neutralTaskZoneStackView, rightTaskZoneStackView].flatMap { stackView in
            stackView.arrangedSubviews.flatMap(taskButtonViews(in:))
        }
    }

    private func taskButtonViews(in view: NSView) -> [TaskButtonView] {
        guard !view.isHidden else {
            return []
        }

        if let taskButtonView = view as? TaskButtonView {
            return [taskButtonView]
        }

        if let groupContainerView = view as? TaskZoneGroupContainerView {
            return groupContainerView.taskButtonViews()
        }

        return []
    }

    private func estimatedUngroupedWidth(for windows: [WindowInfo]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: settings.titleFontSize)

        return windows.reduce(0) { partialResult, window in
            let resolvedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? window.appName : window.title
            let showsPluginActionButton = smPluginMenuConfiguration(for: window)?.showsActionButton == true
            // Compact icon-only buttons are as wide as their icon.
            let textWidth = settings.compactIconOnlyButtons && !settings.showTitles && !showsPluginActionButton
                ? IconMetrics.iconOnlyTaskWidth
                : TaskButtonView.preferredWidth(
                    title: resolvedTitle,
                    font: font,
                    maxWidth: settings.maxTaskWidth,
                    showsTitles: settings.showTitles,
                    showsPluginActionButton: showsPluginActionButton,
                    isAgentWindow: smAnnotation(for: window) != nil
                )

            return partialResult + textWidth + taskZoneItemSpacing
        }
    }

    private func toggleGroupExpansion(for groupID: String) {
        expandedGroupID = expandedGroupID == groupID ? nil : groupID
        rebuildTaskZone()
    }

    private func collapseExpandedGroup() {
        guard expandedGroupID != nil else {
            return
        }

        expandedGroupID = nil
        rebuildTaskZone()
    }

    private func observePinRequests() {
        NotificationCenter.default.publisher(for: Notification.Name("DeskBar.pinToLauncher"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let bundleID = notification.userInfo?["bundleIdentifier"] as? String,
                      let appName = notification.userInfo?["appName"] as? String else { return }
                self?.pinnedAppManager.pin(bundleIdentifier: bundleID, name: appName)
            }
            .store(in: &cancellables)
    }

    private func handleBadgeUpdates(_ badges: [String: Bool]) {
        let badgedBundleIdentifiers = Set(badges.compactMap { key, value in value ? key : nil })
        let newlyBadgedBundleIdentifiers = badgedBundleIdentifiers.subtracting(previousBadgedBundleIdentifiers)
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        for bundleIdentifier in newlyBadgedBundleIdentifiers {
            guard
                let application = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleIdentifier }),
                application.processIdentifier != frontmostPID
            else {
                continue
            }

            appStateMonitor.requestAttention(for: application.processIdentifier)
        }

        previousBadgedBundleIdentifiers = badgedBundleIdentifiers
    }

    private func installCollapseMonitors() {
        let eventMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .leftMouseUp,
            .rightMouseUp,
            .otherMouseUp
        ]

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: eventMask) { [weak self] event in
            if event.isMouseDown {
                self?.handleLocalClick(event)
            }
            self?.windowManager.notifyFocusMayHaveChanged()
            return event
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
            DispatchQueue.main.async {
                if event.isMouseDown {
                    self?.collapseExpandedGroup()
                }
                self?.windowManager.notifyFocusMayHaveChanged()
            }
        }
    }

    private func installModifierMonitors() {
        let eventMask: NSEvent.EventTypeMask = [.flagsChanged]

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: eventMask) { [weak self] event in
            self?.handleModifierFlags(event.modifierFlags)
            return event
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleModifierFlags(event.modifierFlags)
            }
        }
    }

    private func handleModifierFlags(_ modifierFlags: NSEvent.ModifierFlags) {
        let nextIsActive = settings.enableActivityMode && modifierFlags.contains(.control)
        guard nextIsActive != isActivityModeActive else {
            return
        }

        isActivityModeActive = nextIsActive
        appStateMonitor.setActivitySamplingEnabled(nextIsActive)
        rebuildTaskZone()
    }

    private func handleLocalClick(_ event: NSEvent) {
        guard expandedGroupID != nil else {
            return
        }

        guard event.window === window else {
            collapseExpandedGroup()
            return
        }

        let pointInView = convert(event.locationInWindow, from: nil)
        guard let expandedGroupView else {
            collapseExpandedGroup()
            return
        }

        let expandedFrame = expandedGroupView.convert(expandedGroupView.bounds, to: self)
        let hitView = zonesStackView.hitTest(convert(pointInView, to: zonesStackView.superview))
        if !expandedFrame.contains(pointInView),
           !(hitView?.isDescendant(of: expandedGroupView) ?? false) {
            collapseExpandedGroup()
        }
    }

    private func activate(windowInfo: WindowInfo) {
        if let annotation = smAnnotation(for: windowInfo) {
            smPluginService?.activate(annotation: annotation)
            return
        }

        guard let application = NSWorkspace.shared.runningApplications.first(
            where: { $0.processIdentifier == windowInfo.pid }
        ) else {
            activateOrphanWindowApplication(windowInfo)
            return
        }

        if windowInfo.isHidden {
            application.unhide()
        }

        if windowInfo.isMinimized {
            unminimize(windowInfo: windowInfo, application: application)
            return
        }

        if let windowElement = matchingWindowElement(for: windowInfo, application: application) {
            accessibilityService.raiseAndActivate(element: windowElement, app: application)
        } else {
            // Fallback: no AX element found, activate all windows
            application.activate(options: .activateAllWindows)
        }
    }

    private func activateOrphanWindowApplication(_ windowInfo: WindowInfo) {
        let applicationURL = windowInfo.applicationURL ?? windowInfo.bundleIdentifier.flatMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
        guard let applicationURL else {
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration)
    }

    private func unminimize(windowInfo: WindowInfo, application: NSRunningApplication) {
        guard let windowElement = matchingWindowElement(for: windowInfo, application: application) else {
            application.activate(options: .activateAllWindows)
            return
        }

        _ = AXUIElementSetAttributeValue(
            windowElement,
            kAXMinimizedAttribute as CFString,
            kCFBooleanFalse
        )
        accessibilityService.raiseAndActivate(element: windowElement, app: application)
    }

    private func matchingWindowElement(
        for windowInfo: WindowInfo,
        application: NSRunningApplication
    ) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        var value: CFTypeRef?

        guard
            AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
            let values = value as? [Any]
        else {
            return nil
        }

        let windows = values.compactMap { value -> AXUIElement? in
            let cfValue = value as CFTypeRef
            guard CFGetTypeID(cfValue) == AXUIElementGetTypeID() else {
                return nil
            }

            return unsafeBitCast(cfValue, to: AXUIElement.self)
        }

        if let cgWindowID = windowInfo.cgWindowID,
           let matchedByID = windows.first(where: { axWindowID(for: $0) == cgWindowID }) {
            return matchedByID
        }

        let trimmedTitle = windowInfo.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty,
           let matchedByTitle = windows.first(where: { axTitle(for: $0) == trimmedTitle }) {
            return matchedByTitle
        }

        return windows.first(where: { axIsMinimized($0) == windowInfo.isMinimized })
    }

    private func axWindowID(for element: AXUIElement) -> CGWindowID? {
        guard let axGetWindow else {
            return nil
        }

        var windowID: CGWindowID = 0
        let error = axGetWindow(element, &windowID)

        guard error == .success, windowID != 0 else {
            return nil
        }

        return windowID
    }

    private func axTitle(for element: AXUIElement) -> String? {
        var value: CFTypeRef?

        guard
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success,
            let title = value as? String
        else {
            return nil
        }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? nil : trimmedTitle
    }

    private func axIsMinimized(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?

        guard
            AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value) == .success,
            let isMinimized = value as? Bool
        else {
            return false
        }

        return isMinimized
    }

    @objc
    private func openAccessibilitySettings() {
        permissionsManager.requestAccessibilityPermission()
    }
}

private enum TaskZoneItem {
    case window(WindowInfo)
    case group(AppGroup)
}

private struct TaskZonePlacedView {
    let view: NSView
    let zone: TaskbarWindowZone
}

struct TaskZoneOrderingState {
    /// How long an item keeps its slot after it stops being reported. Items vanish for a pass for
    /// reasons that have nothing to do with the user closing a window — an AX enumeration timeout,
    /// a Session Manager fetch failure, a terminal-window match that misses by a few points. Before
    /// this grace period existed, any such blip deleted the item's position and it came back at the
    /// far right of the taskbar.
    static let itemRetentionInterval: TimeInterval = 45
    static let maximumRetainedAbsentItems = 128

    /// Every item we have seen and not yet expired, in display order. Includes items that are
    /// currently absent; `arrangedIDs(for:)` filters those out when rendering.
    private(set) var orderedItemIDs: [String] = []
    /// Items the user has explicitly dragged. Recorded so a future MRU pass can reorder around
    /// them; position itself lives in `orderedItemIDs`, never in an absolute index.
    private(set) var userPositionedItemIDs: Set<String> = []
    private var absentSinceByItemID: [String: Date] = [:]

    /// - Parameters:
    ///   - currentIDs: items being rendered right now, in the order the caller produced them.
    ///   - knownIDs: items that still exist but are deliberately not rendered — a minimized or
    ///     hidden window parked in the tray. These hold their slot for as long as they exist, so
    ///     restoring one puts it back where it was rather than at the end. Only items in neither
    ///     set are on the clock.
    mutating func reconcile(
        currentIDs: [String],
        knownIDs: Set<String> = [],
        now: Date = Date()
    ) {
        let currentIDSet = Set(currentIDs)
        let liveIDs = currentIDSet.union(knownIDs)

        for itemID in orderedItemIDs {
            if liveIDs.contains(itemID) {
                absentSinceByItemID.removeValue(forKey: itemID)
            } else if absentSinceByItemID[itemID] == nil {
                absentSinceByItemID[itemID] = now
            }
        }

        var expiredItemIDs = Set(
            absentSinceByItemID
                .filter { now.timeIntervalSince($0.value) > Self.itemRetentionInterval }
                .keys
        )

        // Bound the retained set so long sessions cannot accumulate placeholders without limit.
        let survivingAbsentCount = absentSinceByItemID.count - expiredItemIDs.count
        if survivingAbsentCount > Self.maximumRetainedAbsentItems {
            let overflowItemIDs = absentSinceByItemID
                .filter { !expiredItemIDs.contains($0.key) }
                .sorted { $0.value < $1.value }
                .prefix(survivingAbsentCount - Self.maximumRetainedAbsentItems)
                .map(\.key)
            expiredItemIDs.formUnion(overflowItemIDs)
        }

        if !expiredItemIDs.isEmpty {
            orderedItemIDs.removeAll { expiredItemIDs.contains($0) }
            userPositionedItemIDs.subtract(expiredItemIDs)
            expiredItemIDs.forEach { absentSinceByItemID.removeValue(forKey: $0) }
        }

        var knownItemIDs = Set(orderedItemIDs)
        for itemID in currentIDs where knownItemIDs.insert(itemID).inserted {
            orderedItemIDs.append(itemID)
        }
    }

    mutating func applyManualOrder(_ orderedIDs: [String], userPositionedItemID: String) {
        userPositionedItemIDs.insert(userPositionedItemID)

        // `orderedIDs` covers only the items on screen. Absent items keep their slot by staying
        // attached to whichever visible item preceded them before the drag.
        let reorderedItemIDs = Set(orderedIDs)
        var absentItemIDsByPredecessor: [String: [String]] = [:]
        var leadingAbsentItemIDs: [String] = []
        var previousVisibleItemID: String?

        for itemID in orderedItemIDs {
            if reorderedItemIDs.contains(itemID) {
                previousVisibleItemID = itemID
            } else if let previousVisibleItemID {
                absentItemIDsByPredecessor[previousVisibleItemID, default: []].append(itemID)
            } else {
                leadingAbsentItemIDs.append(itemID)
            }
        }

        var rebuiltItemIDs = leadingAbsentItemIDs
        var seenItemIDs = Set(leadingAbsentItemIDs)
        for itemID in orderedIDs where seenItemIDs.insert(itemID).inserted {
            rebuiltItemIDs.append(itemID)
            for absentItemID in absentItemIDsByPredecessor[itemID] ?? []
            where seenItemIDs.insert(absentItemID).inserted {
                rebuiltItemIDs.append(absentItemID)
            }
        }

        self.orderedItemIDs = rebuiltItemIDs
    }

    func arrangedIDs(for currentIDs: [String]) -> [String] {
        guard !currentIDs.isEmpty else {
            return []
        }

        let currentIDSet = Set(currentIDs)
        var seenItemIDs = Set<String>()
        var arrangedIDs = orderedItemIDs.filter {
            currentIDSet.contains($0) && seenItemIDs.insert($0).inserted
        }

        // Anything present but not yet reconciled goes to the end rather than being dropped.
        arrangedIDs.append(contentsOf: currentIDs.filter { seenItemIDs.insert($0).inserted })
        return arrangedIDs
    }
}

/// Keeps the visual padding around task buttons separate from their screen-edge hit area.
final class TaskbarZonesStackView: NSStackView {
    weak var taskZoneView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard !isHiddenOrHasHiddenAncestor,
              bounds.contains(localPoint),
              let taskZoneView,
              !taskZoneView.isHiddenOrHasHiddenAncestor else {
            return super.hitTest(point)
        }

        let taskBounds = taskZoneView.convert(taskZoneView.bounds, to: self)
        guard localPoint.y < taskBounds.minY,
              localPoint.x >= taskBounds.minX,
              localPoint.x < taskBounds.maxX else {
            return super.hitTest(point)
        }

        // Project only the bottom padding onto the task row. Keep horizontal gaps and clipped
        // overflow unclaimed, and return the task itself so clicks use its normal event handlers.
        let taskPoint = NSPoint(x: localPoint.x, y: taskBounds.midY)
        var target = taskZoneView.hitTest(convert(taskPoint, to: taskZoneView.superview))
        while let view = target, view !== taskZoneView {
            if view is TaskButtonView || view is TaskZoneGroupButtonView {
                return view
            }
            target = view.superview
        }

        return super.hitTest(point)
    }
}

private final class TaskZoneGroupButtonView: NSView, NSDraggingSource {
    private var appGroup: AppGroup
    private var hasBadge: Bool
    private var runtimeState: AppRuntimeState
    private var showsActivityOverlay: Bool
    private let settings: TaskbarSettings
    private let activationHandler: () -> Void
    private let dragConfiguration: TaskButtonDragConfiguration?
    private let iconView = NSImageView()
    private let statusIndicatorView = NSView()
    private let activityBadgeView = NSVisualEffectView()
    private let activityLabel = NSTextField(labelWithString: "")
    private let badgeView = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let progressTrackView = NSView()
    private let progressFillView = NSView()
    private let dropIndicatorView = NSView()
    private var trackingAreaRef: NSTrackingArea?
    private var progressWidthConstraint: NSLayoutConstraint?
    private var dropIndicatorLeadingConstraint: NSLayoutConstraint?
    private var dropIndicatorTrailingConstraint: NSLayoutConstraint?
    private var mouseDownLocation: NSPoint?
    private var didBeginDraggingSession = false
    private var isHovered = false {
        didSet {
            updateBackgroundColor()
        }
    }

    var isActive: Bool {
        didSet {
            updateBackgroundColor()
        }
    }

    init(
        appGroup: AppGroup,
        hasBadge: Bool,
        runtimeState: AppRuntimeState,
        showsActivityOverlay: Bool,
        isActive: Bool,
        settings: TaskbarSettings,
        dragConfiguration: TaskButtonDragConfiguration?,
        activationHandler: @escaping () -> Void
    ) {
        self.appGroup = appGroup
        self.hasBadge = hasBadge
        self.runtimeState = runtimeState
        self.showsActivityOverlay = showsActivityOverlay
        self.isActive = isActive
        self.settings = settings
        self.dragConfiguration = dragConfiguration
        self.activationHandler = activationHandler
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        configureSubviews()
        updateAppearance()

        if dragConfiguration != nil {
            registerForDraggedTypes([TaskButtonView.dragPasteboardType])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        if showsActivityOverlay, runtimeState.activitySummary != nil {
            return NSSize(width: 140, height: IconMetrics.rowHeight)
        }

        return NSSize(width: IconMetrics.groupHeaderWidth, height: IconMetrics.rowHeight)
    }

    override func layout() {
        super.layout()
        updateProgressWidth()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }

        let trackingAreaRef = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingAreaRef)
        self.trackingAreaRef = trackingAreaRef
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateDropIndicator(nil)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = convert(event.locationInWindow, from: nil)
        didBeginDraggingSession = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard settings.dragReorder, let dragConfiguration, let mouseDownLocation else {
            return
        }

        let currentLocation = convert(event.locationInWindow, from: nil)
        let distance = hypot(currentLocation.x - mouseDownLocation.x, currentLocation.y - mouseDownLocation.y)
        guard distance >= 3,
              let pasteboardItem = TaskButtonView.makePasteboardItem(for: dragConfiguration.payload) else {
            return
        }

        didBeginDraggingSession = true
        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        draggingItem.setDraggingFrame(bounds, contents: draggingPreviewImage())
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            mouseDownLocation = nil
            didBeginDraggingSession = false
        }

        guard !didBeginDraggingSession else {
            return
        }

        activationHandler()
    }

    private func configureSubviews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown

        statusIndicatorView.translatesAutoresizingMaskIntoConstraints = false
        statusIndicatorView.wantsLayer = true
        statusIndicatorView.layer?.cornerRadius = 1.5
        statusIndicatorView.isHidden = true

        activityBadgeView.translatesAutoresizingMaskIntoConstraints = false
        activityBadgeView.material = .toolTip
        activityBadgeView.blendingMode = .withinWindow
        activityBadgeView.state = .active
        activityBadgeView.wantsLayer = true
        activityBadgeView.layer?.cornerRadius = 5
        activityBadgeView.layer?.masksToBounds = true
        activityBadgeView.isHidden = true

        activityLabel.translatesAutoresizingMaskIntoConstraints = false
        activityLabel.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        activityLabel.textColor = .secondaryLabelColor

        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeView.wantsLayer = true
        badgeView.layer?.backgroundColor = NSColor.systemRed.cgColor
        badgeView.layer?.cornerRadius = 8

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center

        progressTrackView.translatesAutoresizingMaskIntoConstraints = false
        progressTrackView.wantsLayer = true
        progressTrackView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        progressTrackView.layer?.cornerRadius = 1
        progressTrackView.isHidden = true

        progressFillView.translatesAutoresizingMaskIntoConstraints = false
        progressFillView.wantsLayer = true
        progressFillView.layer?.backgroundColor = NSColor.systemGreen.cgColor
        progressFillView.layer?.cornerRadius = 1

        dropIndicatorView.translatesAutoresizingMaskIntoConstraints = false
        dropIndicatorView.wantsLayer = true
        dropIndicatorView.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dropIndicatorView.layer?.cornerRadius = 1
        dropIndicatorView.isHidden = true

        addSubview(statusIndicatorView)
        addSubview(iconView)
        addSubview(activityBadgeView)
        activityBadgeView.addSubview(activityLabel)
        addSubview(badgeView)
        badgeView.addSubview(badgeLabel)
        addSubview(progressTrackView)
        progressTrackView.addSubview(progressFillView)
        addSubview(dropIndicatorView)

        let progressWidthConstraint = progressFillView.widthAnchor.constraint(equalToConstant: 0)
        self.progressWidthConstraint = progressWidthConstraint
        let dropIndicatorLeadingConstraint = dropIndicatorView.leadingAnchor.constraint(equalTo: leadingAnchor)
        let dropIndicatorTrailingConstraint = dropIndicatorView.trailingAnchor.constraint(equalTo: trailingAnchor)
        self.dropIndicatorLeadingConstraint = dropIndicatorLeadingConstraint
        self.dropIndicatorTrailingConstraint = dropIndicatorTrailingConstraint

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: IconMetrics.groupHeaderWidth),
            heightAnchor.constraint(equalToConstant: IconMetrics.rowHeight),

            statusIndicatorView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            statusIndicatorView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            statusIndicatorView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            statusIndicatorView.widthAnchor.constraint(equalToConstant: 3),

            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: IconMetrics.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: IconMetrics.iconSize),

            activityBadgeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            activityBadgeView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            activityBadgeView.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            activityLabel.leadingAnchor.constraint(equalTo: activityBadgeView.leadingAnchor, constant: 5),
            activityLabel.trailingAnchor.constraint(equalTo: activityBadgeView.trailingAnchor, constant: -5),
            activityLabel.topAnchor.constraint(equalTo: activityBadgeView.topAnchor, constant: 2),
            activityLabel.bottomAnchor.constraint(equalTo: activityBadgeView.bottomAnchor, constant: -2),

            badgeView.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            badgeView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            badgeView.heightAnchor.constraint(equalToConstant: 16),
            badgeView.widthAnchor.constraint(greaterThanOrEqualToConstant: 16),

            badgeLabel.leadingAnchor.constraint(equalTo: badgeView.leadingAnchor, constant: 4),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: -4),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor),

            progressTrackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            progressTrackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            progressTrackView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            progressTrackView.heightAnchor.constraint(equalToConstant: 2),

            progressFillView.leadingAnchor.constraint(equalTo: progressTrackView.leadingAnchor),
            progressFillView.topAnchor.constraint(equalTo: progressTrackView.topAnchor),
            progressFillView.bottomAnchor.constraint(equalTo: progressTrackView.bottomAnchor),
            progressWidthConstraint,

            dropIndicatorView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            dropIndicatorView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            dropIndicatorView.widthAnchor.constraint(equalToConstant: 3)
        ])
    }

    private func updateAppearance() {
        if let icon = appGroup.icon {
            iconView.image = hasBadge ? icon.withUnreadBadge(
                for: appGroup.windows.first?.bundleIdentifier ?? appGroup.id,
                atLeadingCorner: true
            ) : icon
        } else {
            iconView.image = nil
        }
        badgeLabel.stringValue = "\(appGroup.windowCount)"
        toolTip = resolvedToolTip()
        updateStatusIndicator()
        updateActivityBadge()
        updateProgressIndicator()
        updateBackgroundColor()
    }

    func update(
        appGroup: AppGroup,
        hasBadge: Bool,
        runtimeState: AppRuntimeState,
        showsActivityOverlay: Bool,
        isActive: Bool
    ) {
        self.appGroup = appGroup
        self.hasBadge = hasBadge
        self.runtimeState = runtimeState
        self.showsActivityOverlay = showsActivityOverlay
        self.isActive = isActive
        updateAppearance()
        invalidateIntrinsicContentSize()
    }

    private func updateBackgroundColor() {
        if isActive {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.3).cgColor
        } else if runtimeState.needsAttention {
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    private func draggingPreviewImage() -> NSImage {
        let fallback = NSImage(size: bounds.size)

        guard
            bounds.width > 0,
            bounds.height > 0,
            let bitmap = bitmapImageRepForCachingDisplay(in: bounds)
        else {
            return fallback
        }

        cacheDisplay(in: bounds, to: bitmap)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    private func draggingEdge(for draggingInfo: NSDraggingInfo) -> DeskBarDropEdge {
        let location = convert(draggingInfo.draggingLocation, from: nil)
        return location.x < bounds.midX ? .leading : .trailing
    }

    private func updateDropIndicator(_ edge: DeskBarDropEdge?) {
        guard let edge else {
            dropIndicatorView.isHidden = true
            dropIndicatorLeadingConstraint?.isActive = false
            dropIndicatorTrailingConstraint?.isActive = false
            return
        }

        dropIndicatorLeadingConstraint?.isActive = edge == .leading
        dropIndicatorTrailingConstraint?.isActive = edge == .trailing
        dropIndicatorView.isHidden = false
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        settings.dragReorder && dragConfiguration != nil ? .move : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        mouseDownLocation = nil
        didBeginDraggingSession = false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard
            settings.dragReorder,
            let dragConfiguration,
            let payload = TaskButtonView.decodeDragPayload(from: sender.draggingPasteboard)
        else {
            updateDropIndicator(nil)
            return []
        }

        let edge = draggingEdge(for: sender)
        guard dragConfiguration.validateDrop(payload, edge) else {
            updateDropIndicator(nil)
            return []
        }

        updateDropIndicator(edge)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        updateDropIndicator(nil)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        settings.dragReorder && dragConfiguration != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer {
            updateDropIndicator(nil)
        }

        guard
            settings.dragReorder,
            let dragConfiguration,
            let payload = TaskButtonView.decodeDragPayload(from: sender.draggingPasteboard)
        else {
            return false
        }

        let edge = draggingEdge(for: sender)
        guard dragConfiguration.validateDrop(payload, edge) else {
            return false
        }

        return dragConfiguration.acceptDrop(payload, edge)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        updateDropIndicator(nil)
    }

    private func resolvedToolTip() -> String {
        var lines = ["\(appGroup.appName) (\(appGroup.windowCount) windows)"]

        if runtimeState.isLaunching {
            lines.append("Launching")
        }

        if let progressFraction = runtimeState.normalizedProgressFraction {
            lines.append("Progress: \(Int((progressFraction * 100).rounded()))%")
        }

        if let activitySummary = runtimeState.activitySummary {
            lines.append(activitySummary)
        }

        return lines.joined(separator: "\n")
    }

    private func updateStatusIndicator() {
        let isVisible = runtimeState.needsAttention || runtimeState.isLaunching
        statusIndicatorView.isHidden = !isVisible

        guard isVisible else {
            statusIndicatorView.layer?.removeAnimation(forKey: "deskbar.attention")
            return
        }

        let color = runtimeState.needsAttention ? NSColor.systemOrange : NSColor.systemBlue
        statusIndicatorView.layer?.backgroundColor = color.cgColor

        if runtimeState.needsAttention {
            if statusIndicatorView.layer?.animation(forKey: "deskbar.attention") == nil {
                let animation = CABasicAnimation(keyPath: "opacity")
                animation.fromValue = 1
                animation.toValue = 0.25
                animation.duration = 0.55
                animation.autoreverses = true
                animation.repeatCount = .infinity
                statusIndicatorView.layer?.add(animation, forKey: "deskbar.attention")
            }
        } else {
            statusIndicatorView.layer?.removeAnimation(forKey: "deskbar.attention")
        }
    }

    private func updateActivityBadge() {
        guard showsActivityOverlay, let activitySummary = runtimeState.activitySummary else {
            activityBadgeView.isHidden = true
            return
        }

        activityLabel.stringValue = activitySummary
        activityBadgeView.isHidden = false
    }

    private func updateProgressIndicator() {
        guard let progressFraction = runtimeState.normalizedProgressFraction else {
            progressTrackView.isHidden = true
            return
        }

        progressTrackView.isHidden = false
        progressFillView.layer?.backgroundColor = progressFraction >= 1 ? NSColor.systemBlue.cgColor : NSColor.systemGreen.cgColor
        updateProgressWidth()
    }

    private func updateProgressWidth() {
        guard let progressFraction = runtimeState.normalizedProgressFraction else {
            progressWidthConstraint?.constant = 0
            return
        }

        let trackWidth = max(progressTrackView.bounds.width, bounds.width - 12)
        progressWidthConstraint?.constant = max(2, trackWidth * progressFraction)
    }
}

private final class TaskZoneGroupContainerView: NSView {
    private let settings: TaskbarSettings
    private let blacklistManager: BlacklistManager
    private let badgeProvider: (String?) -> Bool
    private let agentAnnotationProvider: (WindowInfo) -> SMAgentWindowAnnotation?
    private let pluginMenuConfigurationProvider: (WindowInfo) -> TaskButtonPluginMenuConfiguration?
    private let windowActiveProvider: (WindowInfo, pid_t?, String?) -> Bool
    private let windowActivationHandler: (WindowInfo) -> Void
    private let stackView = NSStackView()
    private let headerView: TaskZoneGroupButtonView
    private var childViews: [String: TaskButtonView] = [:]

    init(
        group: AppGroup,
        frontmostPID: pid_t?,
        frontmostWindowID: String?,
        isActive: Bool,
        hasBadge: Bool,
        isAccessibilityAvailable: Bool,
        groupRuntimeState: AppRuntimeState,
        showsActivityOverlay: Bool,
        settings: TaskbarSettings,
        blacklistManager: BlacklistManager,
        dragConfiguration: TaskButtonDragConfiguration,
        badgeProvider: @escaping (String?) -> Bool,
        runtimeStateProvider: @escaping (pid_t) -> AppRuntimeState,
        agentAnnotationProvider: @escaping (WindowInfo) -> SMAgentWindowAnnotation?,
        pluginMenuConfigurationProvider: @escaping (WindowInfo) -> TaskButtonPluginMenuConfiguration?,
        windowActiveProvider: @escaping (WindowInfo, pid_t?, String?) -> Bool,
        activationHandler: @escaping () -> Void,
        windowActivationHandler: @escaping (WindowInfo) -> Void
    ) {
        self.settings = settings
        self.blacklistManager = blacklistManager
        self.badgeProvider = badgeProvider
        self.agentAnnotationProvider = agentAnnotationProvider
        self.pluginMenuConfigurationProvider = pluginMenuConfigurationProvider
        self.windowActiveProvider = windowActiveProvider
        self.windowActivationHandler = windowActivationHandler
        headerView = TaskZoneGroupButtonView(
            appGroup: group,
            hasBadge: hasBadge,
            runtimeState: groupRuntimeState,
            showsActivityOverlay: showsActivityOverlay,
            isActive: isActive,
            settings: settings,
            dragConfiguration: dragConfiguration,
            activationHandler: activationHandler
        )
        self.runtimeStateProvider = runtimeStateProvider
        self.showsActivityOverlay = showsActivityOverlay
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        // The Icon spacing setting, as between the task zone's own buttons.
        // A change rebuilds every group, so it is read once here.
        stackView.spacing = IconMetrics.itemSpacing
        stackView.edgeInsets = NSEdgeInsetsZero
        stackView.distribution = .fill
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        headerView.heightAnchor.constraint(equalToConstant: IconMetrics.rowHeight).isActive = true
        update(
            group: group,
            frontmostPID: frontmostPID,
            frontmostWindowID: frontmostWindowID,
            isActive: isActive,
            hasBadge: hasBadge,
            isAccessibilityAvailable: isAccessibilityAvailable,
            groupRuntimeState: groupRuntimeState,
            showsActivityOverlay: showsActivityOverlay
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private let runtimeStateProvider: (pid_t) -> AppRuntimeState
    private var showsActivityOverlay: Bool

    func taskButtonViews() -> [TaskButtonView] {
        stackView.arrangedSubviews.compactMap { $0 as? TaskButtonView }.filter { !$0.isHidden }
    }

    func widthMeasurement(usesAdaptiveTaskWidth: Bool) -> TaskZoneWidthMeasurement {
        let visibleSubviews = stackView.arrangedSubviews.filter { !$0.isHidden }
        guard !visibleSubviews.isEmpty else {
            return TaskZoneWidthMeasurement()
        }

        var measurement = TaskZoneWidthMeasurement()
        for view in visibleSubviews {
            if let taskButtonView = view as? TaskButtonView {
                measurement.taskButtonItems.append(
                    taskButtonView.widthPlanItem(usesAdaptiveWidth: usesAdaptiveTaskWidth)
                )
            } else {
                measurement.fixedWidth += Self.preferredWidth(for: view)
            }
        }
        measurement.fixedWidth += CGFloat(visibleSubviews.count - 1) * stackView.spacing
        return measurement
    }

    func update(
        group: AppGroup,
        frontmostPID: pid_t?,
        frontmostWindowID: String?,
        isActive: Bool,
        hasBadge: Bool,
        isAccessibilityAvailable: Bool,
        groupRuntimeState: AppRuntimeState,
        showsActivityOverlay: Bool
    ) {
        self.showsActivityOverlay = showsActivityOverlay
        headerView.update(
            appGroup: group,
            hasBadge: hasBadge,
            runtimeState: groupRuntimeState,
            showsActivityOverlay: showsActivityOverlay,
            isActive: isActive
        )

        var desiredViews: [NSView] = [headerView]
        var retainedChildIDs = Set<String>()

        if group.isExpanded {
            for window in group.windows {
                let windowID = window.id
                let buttonView: TaskButtonView

                if let existingView = childViews[windowID] {
                    existingView.update(
                        windowInfo: window,
                        isActive: windowActiveProvider(window, frontmostPID, frontmostWindowID),
                        hasBadge: badgeProvider(window.bundleIdentifier),
                        isAccessibilityAvailable: isAccessibilityAvailable,
                        runtimeState: runtimeStateProvider(window.pid),
                        showsActivityOverlay: showsActivityOverlay,
                        agentAnnotation: agentAnnotationProvider(window),
                        pluginMenuConfiguration: pluginMenuConfigurationProvider(window)
                    )
                    buttonView = existingView
                } else {
                    let newButtonView = TaskButtonView(
                        windowInfo: window,
                        isActive: windowActiveProvider(window, frontmostPID, frontmostWindowID),
                        hasBadge: badgeProvider(window.bundleIdentifier),
                        isAccessibilityAvailable: isAccessibilityAvailable,
                        runtimeState: runtimeStateProvider(window.pid),
                        showsActivityOverlay: showsActivityOverlay,
                        agentAnnotation: agentAnnotationProvider(window),
                        settings: settings,
                        blacklistManager: blacklistManager,
                        pluginMenuConfiguration: pluginMenuConfigurationProvider(window)
                    ) { [windowActivationHandler] windowInfo in
                        windowActivationHandler(windowInfo)
                    }
                    newButtonView.heightAnchor.constraint(equalToConstant: IconMetrics.rowHeight).isActive = true
                    childViews[windowID] = newButtonView
                    buttonView = newButtonView
                }

                desiredViews.append(buttonView)
                retainedChildIDs.insert(windowID)
            }
        }

        let staleChildIDs = Set(childViews.keys).subtracting(retainedChildIDs)
        for childID in staleChildIDs {
            guard let view = childViews.removeValue(forKey: childID) else {
                continue
            }

            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        reconcileArrangedSubviews(desiredViews, in: stackView)
    }

    private static func preferredWidth(for view: NSView) -> CGFloat {
        let intrinsicWidth = view.intrinsicContentSize.width
        if intrinsicWidth != NSView.noIntrinsicMetric, intrinsicWidth > 0 {
            return intrinsicWidth
        }

        return max(0, view.fittingSize.width)
    }
}

private struct TaskZoneWidthMeasurement {
    var fixedWidth: CGFloat = 0
    var taskButtonItems: [TaskbarWidthPlanItem] = []

    var preferredWidth: CGFloat {
        fixedWidth + taskButtonItems.reduce(0) { $0 + $1.preferredWidth }
    }

    var hasContent: Bool {
        fixedWidth > 0 || !taskButtonItems.isEmpty
    }

    mutating func append(_ other: TaskZoneWidthMeasurement) {
        fixedWidth += other.fixedWidth
        taskButtonItems.append(contentsOf: other.taskButtonItems)
    }
}

private final class TaskZoneSeparatorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 1, height: 22)
    }
}

private final class TaskZoneFlexibleSpacerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        widthAnchor.constraint(greaterThanOrEqualToConstant: 8).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 8, height: 1)
    }
}

private func reconcileArrangedSubviews(_ desiredViews: [NSView], in stackView: NSStackView) {
    let desiredIdentifiers = Set(desiredViews.map(ObjectIdentifier.init))

    NSAnimationContext.runAnimationGroup { context in
        context.duration = 0
        context.allowsImplicitAnimation = false

        for view in stackView.arrangedSubviews where !desiredIdentifiers.contains(ObjectIdentifier(view)) {
            view.layer?.removeAllAnimations()
            view.alphaValue = 1
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        for (index, view) in desiredViews.enumerated() {
            let currentSubviews = stackView.arrangedSubviews

            if currentSubviews.indices.contains(index), currentSubviews[index] === view {
                continue
            }

            if currentSubviews.contains(where: { $0 === view }) {
                stackView.removeArrangedSubview(view)
            }

            view.layer?.removeAllAnimations()
            view.alphaValue = 1
            stackView.insertArrangedSubview(view, at: index)
        }
    }
}

private extension NSEvent {
    var isMouseDown: Bool {
        type == .leftMouseDown ||
            type == .rightMouseDown ||
            type == .otherMouseDown
    }
}
