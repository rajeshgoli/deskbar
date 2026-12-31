# DeskBar

A native macOS taskbar replacement built with Swift and AppKit. Sits at the bottom of your screen and shows your running windows — click to switch, right-click for a Dock-style menu.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue) ![Swift](https://img.shields.io/badge/Swift-5.9-orange) ![License](https://img.shields.io/badge/license-MIT-green)

## Why

macOS doesn't have a Windows-style taskbar — the Dock shows apps, not windows. If you work with many windows across multiple apps, switching between them means Cmd+Tab, Mission Control, or clicking through stacks. DeskBar gives you a persistent bottom bar with one button per window, so you always know what's open and can switch with a single click.

Lightweight, native, no external dependencies. Does not modify any system settings or shortcuts.

## Features

- **Three-zone layout** — Launcher (pinned apps) | Task Zone (windows) | Running-App Tray
- **System resource widget** — collapsible MEM/CPU/GPU widget with per-metric toggles, Activity Monitor history shortcuts, and adjustable size and bar width
- **Per-window switching** — click a task button to raise that specific window, not all windows from the app
- **AltTab-style window switcher** — Option+Tab cycles individual windows with a bold glass thumbnail overlay
- **Dock-style right-click menus** — task and launcher menus expose windows plus Show All Windows, Hide, Quit, and launcher options
- **Real-time updates** — windows appear/disappear as you open/close them, no polling lag
- **Multi-monitor** — taskbar on every display, each showing only that display's windows
- **Hover thumbnails** — live window previews via ScreenCaptureKit (requires Screen Recording permission); can be turned off in Behavior settings
- **Window grouping** — optionally group windows by app with expandable groups
- **Screen-side groups** — windows filling the left or right half of the screen sit at that end of the task zone; can be turned off to keep one run of buttons
- **Drag reorder** — rearrange task buttons, pinned items hold position across activations
- **Stable ordering** — tasks stay where they are, no jarring MRU jumps
- **Fixed app order** — optionally keep every app in the slot you dragged it to, across restarts and while it is closed
- **Minimized windows stay visible** — dimmed in the taskbar (Windows-style), click to restore
- **Settings** — configurable full-width/compact layouts, shortcuts, appearance, Dock behavior, launchers, and blacklist
- **Icon size and spacing** — larger or smaller icons, packed as tightly as you like; the taskbar height and icon size adjust to each other
- **Dock coexistence** — three modes (independent, auto-hide, hidden) with crash-safe restore
- **Start at login** — LaunchAgent-based, no Developer ID required
- **Blacklist** — hide apps you don't want in the taskbar
- **Badge dots** — best-effort notification indicators, optionally with the unread count from the Dock badge
- **Smooth animations** — fade in/out on window appear/disappear
- **Custom background** — optionally replace the translucent material with a colour of your choice, from solid to fully transparent
- **Accessibility graceful degradation** — works in reduced mode without AX permission

## Install

```bash
# Clone and build
git clone https://github.com/rajeshgoli/deskbar.git
cd deskbar
swift build -c release

# Package into .app bundle
bash scripts/package.sh

# Install
ditto .build/release/DeskBar.app /Applications/DeskBar.app
```

Then open `/Applications/DeskBar.app`. Use `ditto` rather than `cp -r` so the
code signature survives the copy intact.

## First Launch

1. **Accessibility permission** — an amber banner will appear. Click it to open System Settings, then add DeskBar under Privacy & Security > Accessibility.
2. **Screen Recording permission** (optional, for hover and switcher thumbnails) — System Settings > Privacy & Security > Screen Recording > add DeskBar.
3. **Gear icon** in the menu bar — access Settings or Quit.

Rebuilding and reinstalling does *not* cost you those grants, as long as the
bundle is signed with a persistent certificate -- see [Code signing](#code-signing).
If you do need to start over:
```bash
tccutil reset Accessibility com.deskbar.app
tccutil reset ScreenCapture com.deskbar.app
```

## Code signing

macOS remembers an Accessibility or Screen Recording grant by the app's
*designated requirement*, not by its path. An ad-hoc signature (`codesign -s -`)
has no certificate to anchor that requirement to, so every rebuild looks like a
different app and macOS asks for permission all over again.

`scripts/package.sh` therefore signs the bundle with a persistent local
certificate, and verifies afterwards that the identifier and designated
requirement came out exactly as configured -- a mismatch fails the package
rather than handing you a bundle that will silently ask for approval again. The
identity lives in `config/signing.env` as the SHA-1 fingerprint from
`security find-identity -v -p codesigning`.

On a machine without that certificate, packaging warns loudly and falls back to
ad-hoc signing so a fresh clone still builds. Set `DESKBAR_REQUIRE_SIGNING=1` to
make that a hard failure instead.

To use your own certificate, create a self-signed code signing certificate in
Keychain Access (*Certificate Assistant > Create a Certificate*, type *Code
Signing*, self-signed), then point the config at it. The requirement has to be
read back off a bundle your certificate actually signed rather than assembled by
hand, so this is a two-step bootstrap:

```bash
# 1. Copy the 40-hex fingerprint of your certificate
security find-identity -v -p codesigning

# 2. In config/signing.env, set DESKBAR_SIGN_IDENTITY to that fingerprint and
#    leave DESKBAR_SIGN_DESIGNATED_REQUIREMENT empty. An empty requirement
#    skips the requirement check, which is what makes this first package
#    possible before the expected value is known.

# 3. Package, then read back the requirement your certificate produced
swift build -c release
bash scripts/package.sh
codesign -d -r- .build/release/DeskBar.app   # copy the exact 'designated =>' line

# 4. Paste that line into config/signing.env as
#    DESKBAR_SIGN_DESIGNATED_REQUIREMENT, and repackage to confirm it passes
bash scripts/package.sh
```

Leaving the requirement blank permanently is not the same thing: the check is
the only guard that a certificate swap has not quietly changed the identity your
existing grants are keyed to. Switching certificates does change the designated
requirement, so the permissions have to be granted once more after a switch.

## Usage

| Action | What happens |
|--------|-------------|
| **Click** a task button | Raises that specific window |
| **Right-click** a task button | Dock-style menu: window list, Show All Windows, Hide, Pin, Blacklist, Quit |
| **Click** the Apps button | Opens the macOS Apps launcher |
| **Click** a launcher icon | Activates the app (launches if not running) |
| **Right-click** a launcher icon | Dock-style menu: app-specific actions, window list, Options, Show All Windows, Hide, Quit |
| **Option+Tab** | Opens the window switcher and advances to the next window |
| **Shift+Option+Tab** | Moves backward in the window switcher |
| **Release Option** | Activates the highlighted window |
| **Escape** while switching | Cancels the switcher without changing windows |
| **Apps launcher shortcut** | Opens the macOS Apps launcher; defaults to Control-Option-Return and can be changed in Settings |
| **Hover** a task button | Shows live window thumbnail (if Screen Recording granted) |
| **Middle-click** a task button | Closes that window |
| **Click a tray icon** | Activates the app, or reopens it if it is running without windows |
| **Drag** task buttons | Reorder; dragged items hold position |
| **Gear icon** in menu bar | Open Settings or Quit |

## Settings

Accessible via the gear icon in the menu bar.

| Tab | Options |
|-----|---------|
| General | Start at login, Dock mode |
| Appearance | DeskBar layout, taskbar height, font size, max button width, show titles, thumbnail size, reset sliders |
| Behavior | Hover delay, group by app, drag reorder, middle-click closes, attention/progress indicators, activity mode, show over full-screen, multi-monitor, Alt-Tab / Option-Tab, Apps launcher shortcut |
| Widgets | System resource widget on/off, display pinning, memory/CPU/GPU metric toggles |
| Launcher | Manage pinned apps |
| Blacklist | Manage hidden apps |

## Requirements

- macOS 14.0+
- No external dependencies — system frameworks only
- No Xcode required — builds with Swift Package Manager

## Architecture

Pure AppKit, no SwiftUI. Key components:

- **TaskbarPanel** — `NSPanel` with `.nonactivatingPanel` at `.statusBar` level
- **WindowManager** — two-tier storage (authoritative + provisional), AXObserver + CGWindowList polling
- **AccessibilityService** — `_AXUIElementGetWindow` via dlsym with frame-matching fallback
- **ThumbnailService** — ScreenCaptureKit capture with 2s cache
- **WindowSwitcherService** — global Option+Tab event tap, glass overlay, and deferred per-window activation
- **DockManager** — three-mode Dock control with watchdog LaunchAgent for crash recovery

## License

MIT
