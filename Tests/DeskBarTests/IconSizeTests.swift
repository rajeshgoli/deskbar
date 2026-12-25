import AppKit
import Testing
@testable import DeskBar

@MainActor
struct IconSizeTests {
    private func withSettings(_ test: (TaskbarSettings, UserDefaults) throws -> Void) rethrows {
        let suite = "IconSizeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try test(TaskbarSettings(defaults: defaults), defaults)
    }

    @Test
    func requestedSizeIsBoundedAndSurvivesShorterBarsAndReloads() {
        withSettings { settings, defaults in
            #expect(settings.iconSize == 24)
            settings.taskbarHeight = 60
            settings.setIconSize(80)
            #expect(settings.iconSize == 48)
            settings.setIconSize(12)
            #expect(settings.iconSize == 24)
            settings.setIconSize(43.7)
            #expect(settings.effectiveIconSize == 44)
            settings.taskbarHeight = 32
            #expect(settings.effectiveIconSize == 24)
            let restored = TaskbarSettings(defaults: defaults)
            #expect(restored.iconSize == 44)
            #expect(restored.buttonHeight == 32)
            restored.taskbarHeight = 60
            #expect(restored.effectiveIconSize == 44)
            restored.resetAppearanceSlidersToDefaults()
            #expect(TaskbarSettings(defaults: defaults).iconSize == TaskbarSettings.defaultIconSize)
        }
    }

    @Test
    func appearanceSliderChangesStoredSize() throws {
        try withSettings { settings, defaults in
            let view = SettingsView(settings: settings, pinnedAppManager: PinnedAppManager(defaults: defaults),
                                    blacklistManager: BlacklistManager())
            let tabs = try #require(view.subviews.compactMap { $0 as? NSTabView }.first)
            let tab = try #require(tabs.tabViewItems.first { $0.label == "Appearance" })
            let pane = try #require(tab.view)
            @MainActor
            func slider(in root: NSView) -> NSSlider? {
                if root.identifier?.rawValue == "DeskBar.iconSize" { return root as? NSSlider }
                for child in root.subviews {
                    if let match = slider(in: child) { return match }
                }
                return nil
            }
            let control = try #require(slider(in: pane))
            #expect(control.minValue == 24)
            #expect(control.maxValue == 48)
            control.doubleValue = 44
            let action = try #require(control.action)
            _ = control.target?.perform(action, with: control)
            #expect(TaskbarSettings(defaults: defaults).iconSize == 44)
        }
    }

    @Test(arguments: [24, 44, 48])
    func iconsFitButtonsAndResponsiveWidthCaps(size: Int) throws {
        try withSettings { settings, defaults in
            settings.taskbarHeight = 60
            settings.setIconSize(CGFloat(size))
            settings.showTitles = false
            let window = WindowInfo(pid: 123, cgWindowID: 456, appName: "Example", title: "Test",
                                    icon: nil, bundleIdentifier: "com.example.test")
            let button = TaskButtonView(
                windowInfo: window, isActive: false, hasBadge: false, isAccessibilityAvailable: false,
                runtimeState: AppRuntimeState(), showsActivityOverlay: false, settings: settings,
                blacklistManager: BlacklistManager(), activationHandler: { _ in }
            )
            button.setWidthMode(usesAdaptiveWidth: true, widthCap: 1)
            let minimized = MinimizedWindowTrayIconView(windowInfo: window, iconSize: settings.effectiveIconSize) { _ in }
            let apps = AppsLauncherButtonView(settings: settings)
            let application = TrayApplicationInfo(
                pid: 123, bundleIdentifier: "com.example.test", name: "Example", icon: nil,
                bundleURL: nil, runningApplication: nil
            )
            let tray = TrayIconView(
                application: application, iconSize: settings.effectiveIconSize,
                pinnedAppManager: PinnedAppManager(defaults: defaults)
            )
            for view in [button, minimized, apps, tray] as [NSView] {
                view.frame.size = view.intrinsicContentSize
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
                #expect(image.frame.size == NSSize(width: size, height: size))
                #expect(view.bounds.contains(image.frame))
            }
        }
    }
}
