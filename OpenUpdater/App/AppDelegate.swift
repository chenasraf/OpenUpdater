//
//  AppDelegate.swift
//  OpenUpdater
//
//  Created by Chen Asraf on 20/06/2026.
//

import AppKit
import Combine
import OSLog
import SwiftUI

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
  private static let log = Logger(subsystem: "dev.casraf.OpenUpdater", category: "windows")

  var statusItem: NSStatusItem!
  var popover: NSPopover!

  /// Draws and animates the menubar glyph (spins while working, badges the corner at
  /// rest). Created once the status button exists.
  private var iconController: MenuBarIconController?

  /// The app's real scene windows (main + Preferences), retained *strongly* and kept
  /// by id. A menubar app spends most of its life with these closed; SwiftUI/AppKit
  /// will otherwise deallocate a closed scene window after long idle or under memory
  /// pressure, and once it's gone `NSApp.windows` no longer finds it and re-opening
  /// silently no-ops. Holding our own reference guarantees the menubar can always
  /// bring the window back.
  private var appWindows: [String: NSWindow] = [:]

  /// Keeps the menubar badge in sync with the model's update count.
  private var cancellables: Set<AnyCancellable> = []

  /// Single shared model layer, owned here so both the AppKit popover and the
  /// SwiftUI scene can read from the same instance.
  let updateManager = UpdateManager()

  /// Sparkle-backed self-updater. Owned here (not as an App `@StateObject`) so it's
  /// created eagerly at launch — a menubar app opens no window, so a lazy
  /// `@StateObject` would never start Sparkle.
  let updater = Updater()

  /// SwiftUI's `openWindow`, captured from the scene at launch so AppKit code (the
  /// menubar popover) can open scene-managed windows like Preferences by id.
  var openWindowByID: ((String) -> Void)?

  func applicationDidFinishLaunching(_ notification: Notification) {
    // Start menubar-only (no Dock icon). The Dock icon appears only while a real
    // window is open — see syncActivationPolicy().
    NSApp.setActivationPolicy(.accessory)

    // Create the popover. It sizes to the SwiftUI content's preferred size, so the
    // in-popover resize handle (which persists width/height) drives it.
    popover = NSPopover()
    // Dismissal is handled by our own click monitors (see startPopoverMonitors()).
    // `.transient` closes on the mouse-down that lands on the status button, so the
    // button's mouse-up then reopens it; and for an accessory app that isn't active it
    // often misses clicks in other apps entirely.
    popover.behavior = .applicationDefined
    popover.delegate = self
    popover.animates = false  // immediate, so live-resize doesn't jitter
    let savedWidth = UserDefaults.standard.double(forKey: "popoverWidth")
    let savedHeight = UserDefaults.standard.double(forKey: "popoverHeight")
    popover.contentSize = NSSize(
      width: savedWidth > 0 ? savedWidth : 460, height: savedHeight > 0 ? savedHeight : 560)
    let hosting = NSHostingController(
      rootView: ContentView(
        openMainWindow: openMainWindow, openPreferences: openPreferences,
        openCheckLog: openCheckLog
      )
      .environmentObject(updateManager))
    hosting.sizingOptions = [.preferredContentSize]
    popover.contentViewController = hosting

    // Create the status bar item
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = statusItem.button {
      // The app's own glyph as a template image, so it tints for light/dark menubars.
      // Fall back to an SF Symbol if the asset can't be loaded — otherwise the button
      // would have no image and (at zero updates) no title, collapsing to a zero-width,
      // effectively invisible status item.
      let icon =
        NSImage(named: "MenuBarIcon")
        ?? NSImage(
          systemSymbolName: "arrow.down.app", accessibilityDescription: AppBranding.title)
      icon?.isTemplate = true
      icon?.size = NSSize(width: 18, height: 18)
      if let icon {
        iconController = MenuBarIconController(button: button, baseImage: icon)
      }
      button.action = #selector(statusItemClicked)
      button.target = self
      // Left-click toggles the popover; right- or control-click opens the menu.
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    // Force the item visible. `isVisible` is persisted across launches, so an item
    // that was ⌘-dragged off the menu bar (or dropped when the bar was full) stays
    // hidden forever otherwise — and the status item is this menubar app's primary
    // entry point, so a stuck-hidden state would lock the user out.
    statusItem.isVisible = true

    // Show the number of available updates next to the menubar glyph, kept in sync
    // with the model. `objectWillChange` fires before the value updates, so receive
    // on the main run loop to read the settled count.
    updateManager.objectWillChange
      .receive(on: RunLoop.main)
      .sink { [weak self] in self?.updateMenuBarBadge() }
      .store(in: &cancellables)
    updateMenuBarBadge()

    // Track window lifecycle: the Dock icon follows window visibility, and a
    // closed main window can be reopened from the menubar.
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(windowDidBecomeMain(_:)),
      name: NSWindow.didBecomeMainNotification, object: nil)
    center.addObserver(
      self, selector: #selector(windowWillClose(_:)),
      name: NSWindow.willCloseNotification, object: nil)
    center.addObserver(
      self, selector: #selector(appDidResignActive(_:)),
      name: NSApplication.didResignActiveNotification, object: nil)
    // Another app coming to the front (⌘-Tab, Dock) dismisses the popover even when
    // this app never became active, so no resign-active arrives.
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(otherAppDidActivate(_:)),
      name: NSWorkspace.didActivateApplicationNotification, object: nil)

    // Kick off the initial check at launch so the popover, main window, and
    // (later) the menubar badge all reflect available updates immediately.
    Task { await updateManager.checkForUpdatesIfNeeded() }

    // "Open main window on launch" (default on). SwiftUI always presents the single
    // `Window` at launch (and macOS may restore it), and `.defaultLaunchBehavior` is
    // overridden by sticky per-scene state — so when the preference is off we close the
    // window as it appears. Polling briefly catches both the auto-open and a restore.
    let openOnLaunch =
      UserDefaults.standard.object(forKey: "openMainWindowOnLaunch") as? Bool ?? true
    if !openOnLaunch {
      suppressLaunchWindow = true
      closeLaunchWindowIfNeeded(retries: 30)
    }
  }

  /// While set, the main window is kept closed at launch (the "open on launch" pref is
  /// off). Cleared the moment the user opens the window from the menubar/⌘.
  private var suppressLaunchWindow = false

  /// Close the launch/restored main window while `suppressLaunchWindow` holds, polling
  /// for ~3s so it catches the window whenever SwiftUI or state restoration presents it.
  private func closeLaunchWindowIfNeeded(retries: Int) {
    guard suppressLaunchWindow, retries > 0 else { return }
    if let window = NSApp.windows.first(where: { isAppWindow($0) && $0.title == AppBranding.title }
    ),
      window.isVisible
    {
      window.close()
      syncActivationPolicy()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      self?.closeLaunchWindowIfNeeded(retries: retries - 1)
    }
  }

  // MARK: - Dock icon follows window visibility

  /// True for the app's real windows (the SwiftUI `Window` / Settings), as opposed
  /// to the status-bar popover panel or the status item itself.
  private func isAppWindow(_ window: NSWindow) -> Bool {
    window.styleMask.contains(.titled) && !(window is NSPanel)
  }

  @objc private func windowDidBecomeMain(_ note: Notification) {
    guard let window = note.object as? NSWindow, isAppWindow(window),
      let id = sceneID(for: window)
    else { return }
    // Keep it alive across Cmd-W and long idle so the menubar can reopen the same
    // window instead of finding it deallocated and silently no-opping.
    window.isReleasedWhenClosed = false
    appWindows[id] = window
    syncActivationPolicy()
  }

  /// Which scene a window belongs to. SwiftUI usually stamps the scene id onto the
  /// `NSWindow.identifier`, but the main `Window` doesn't always carry it, so fall
  /// back to matching its title.
  private func sceneID(for window: NSWindow) -> String? {
    if let id = window.identifier?.rawValue,
      id == MainWindow.id || id == PreferencesWindow.id || id == CheckLogWindow.id
    {
      return id
    }
    if window.title == AppBranding.title { return MainWindow.id }
    return nil
  }

  @objc private func windowWillClose(_ note: Notification) {
    guard let window = note.object as? NSWindow, isAppWindow(window) else { return }
    // Re-evaluate once the window has actually gone away.
    DispatchQueue.main.async { [weak self] in self?.syncActivationPolicy() }
  }

  /// Show the Dock icon while any real window is on screen; drop back to
  /// menubar-only when none are.
  private func syncActivationPolicy() {
    let hasWindow = NSApp.windows.contains { $0.isVisible && isAppWindow($0) }
    NSApp.setActivationPolicy(hasWindow ? .regular : .accessory)
  }

  // MARK: - Quit behavior

  /// Closing the last window leaves the app running in the menubar; it only quits
  /// via Cmd-Q / the Quit button (which go through applicationShouldTerminate).
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  /// Confirm before quitting — quitting stops background update checks entirely.
  /// The confirmation can be turned off in Preferences ("Confirm before quitting").
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Sparkle relaunches the app to install a self-update by terminating it — never
    // block that with the confirmation, regardless of the setting.
    if Updater.isRelaunchingForUpdate { return .terminateNow }
    let confirmBeforeQuit =
      UserDefaults.standard.object(forKey: "confirmBeforeQuit") as? Bool ?? true
    guard confirmBeforeQuit else { return .terminateNow }
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Quit \(AppBranding.title)?"
    alert.informativeText =
      "\(AppBranding.title) will stop checking for app updates in the background."
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Quit")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
  }

  // MARK: - Status item / window

  /// Sync the menubar glyph with the engine: spin while working, badge the corner at
  /// rest, and append the available-update count (hidden when zero).
  private func updateMenuBarBadge() {
    guard let button = statusItem?.button else { return }
    let count = updateManager.updates.count

    let iconState: MenuBarIconController.State
    if updateManager.isChecking {
      iconState = .checking
    } else if updateManager.isInstalling {
      iconState = .installing
    } else if count > 0 {
      iconState = .updatesAvailable
    } else {
      iconState = .upToDate
    }
    iconController?.update(iconState)

    if count > 0 {
      button.title = " \(count)"
      button.imagePosition = .imageLeft
    } else {
      button.title = ""
      button.imagePosition = .imageOnly
    }
  }

  /// Single action for both mouse buttons: left-click toggles the popover, while a
  /// right- or control-click opens the context menu.
  @objc private func statusItemClicked() {
    let event = NSApp.currentEvent
    let isSecondary =
      event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
    if isSecondary {
      showContextMenu()
    } else {
      togglePopover()
    }
  }

  @objc func togglePopover() {
    if popover.isShown {
      popover.performClose(nil)
    } else {
      showPopover()
    }
  }

  /// Click monitors that dismiss the popover while it's shown; removed when it closes.
  private var popoverMonitors: [Any] = []

  /// Screen rect of the status item while the popover is shown. Clicks inside it are
  /// left to the button's toggle action instead of dismissing the popover.
  private var statusItemScreenRect: NSRect?

  private func showPopover() {
    guard let button = statusItem.button else { return }
    statusItemScreenRect = currentStatusItemScreenRect(button)
    // Activate so the popover takes keyboard focus and the app gets a resign-active
    // when the user switches away.
    NSApp.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
    startPopoverMonitors()
  }

  /// Where the status item sits on screen. On macOS 26+ the menu bar draws status
  /// items in a separate process (MenuBarAgent): the button's window is a zero-size
  /// placeholder, and a click on the icon reaches this app as a click in another app.
  /// The popover only opens from a click on the icon, so the mouse is over it right
  /// now; the rect is the menu bar strip around that point.
  private func currentStatusItemScreenRect(_ button: NSStatusBarButton) -> NSRect? {
    if let window = button.window, window.frame.width > 1, window.frame.height > 1 {
      return window.convertToScreen(button.convert(button.bounds, to: nil))
    }
    let mouse = NSEvent.mouseLocation
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else {
      return nil
    }
    let barHeight = max(
      NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY)
    let width = max(button.bounds.width, 24)
    return NSRect(
      x: mouse.x - width, y: screen.frame.maxY - barHeight, width: width * 2, height: barHeight)
  }

  /// True when the mouse is on the status item, whose own action handles the click.
  private func isMouseOnStatusItem() -> Bool {
    statusItemScreenRect?.contains(NSEvent.mouseLocation) == true
  }

  /// True while a mouse button is held on the status item. Focus changes carry no
  /// event, so this tells a click on the icon apart from the pointer merely resting
  /// there while the user ⌘-Tabs away.
  private func isClickingStatusItem() -> Bool {
    NSEvent.pressedMouseButtons != 0 && isMouseOnStatusItem()
  }

  private func dismissPopoverOnFocusLoss() {
    if popover.isShown, !isClickingStatusItem() { popover.performClose(nil) }
  }

  private func startPopoverMonitors() {
    stopPopoverMonitors()
    let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    // Clicks delivered to other apps (desktop, other windows, other menubar items).
    if let global = NSEvent.addGlobalMonitorForEvents(
      matching: clicks,
      handler: { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, !self.isMouseOnStatusItem() else { return }
          self.popover.performClose(nil)
        }
      })
    {
      popoverMonitors.append(global)
    }
    // Clicks in this app's own titled windows. Clicks on the status button are left to
    // its action (toggle), and clicks in the popover or its menus pass through.
    if let local = NSEvent.addLocalMonitorForEvents(
      matching: clicks,
      handler: { [weak self] event in
        MainActor.assumeIsolated {
          if let self, let window = event.window, self.isAppWindow(window) {
            self.popover.performClose(nil)
          }
        }
        return event
      })
    {
      popoverMonitors.append(local)
    }
  }

  private func stopPopoverMonitors() {
    popoverMonitors.forEach(NSEvent.removeMonitor)
    popoverMonitors.removeAll()
  }

  @objc private func appDidResignActive(_ note: Notification) {
    dismissPopoverOnFocusLoss()
  }

  @objc private func otherAppDidActivate(_ note: Notification) {
    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
    dismissPopoverOnFocusLoss()
  }

  // MARK: - Right-click menu

  /// Pop the context menu under the status item. Assign the menu just for this click
  /// and clear it immediately after, so a plain left-click keeps toggling the popover
  /// (a permanently-assigned `statusItem.menu` would hijack the left button too).
  private func showContextMenu() {
    if popover.isShown { popover.performClose(nil) }
    statusItem.menu = buildStatusMenu()
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  private func buildStatusMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false

    // Non-actionable status line: a glance at the update state without the popover.
    let status: String
    if updateManager.isChecking {
      status = "Checking for app updates…"
    } else {
      let count = updateManager.updates.count
      status =
        count > 0 ? "\(count) update\(count == 1 ? "" : "s") available" : "No updates available"
    }
    let header = NSMenuItem(title: status, action: nil, keyEquivalent: "")
    header.isEnabled = false
    menu.addItem(header)
    menu.addItem(.separator())

    addItem(
      to: menu, title: "Open \(AppBranding.title)", action: #selector(menuOpenMainWindow),
      systemImage: "macwindow")
    addItem(
      to: menu, title: "Rescan for Updates", action: #selector(menuRescan),
      systemImage: "arrow.clockwise", enabled: !updateManager.isChecking)
    addItem(
      to: menu, title: "Settings…", action: #selector(menuOpenPreferences), keyEquivalent: ",",
      systemImage: "gearshape")

    menu.addItem(.separator())
    addItem(
      to: menu, title: "Check for \(AppBranding.title) Updates…",
      action: #selector(menuCheckSelfUpdate), systemImage: "arrow.down.circle")

    menu.addItem(.separator())
    addItem(
      to: menu, title: "Quit \(AppBranding.title)", action: #selector(menuQuit), keyEquivalent: "q",
      systemImage: "power")
    return menu
  }

  @discardableResult
  private func addItem(
    to menu: NSMenu, title: String, action: Selector, keyEquivalent: String = "",
    systemImage: String? = nil, enabled: Bool = true
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
    item.target = self
    item.isEnabled = enabled
    if let systemImage {
      item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
    }
    menu.addItem(item)
    return item
  }

  @objc private func menuOpenMainWindow() { openMainWindow() }
  @objc private func menuOpenPreferences() { openPreferences() }
  @objc private func menuRescan() { Task { await updateManager.checkForUpdates() } }
  @objc private func menuQuit() { NSApp.terminate(nil) }
  @objc private func menuCheckSelfUpdate() {
    NSApp.activate(ignoringOtherApps: true)
    updater.checkForUpdates()
  }

  func openMainWindow() {
    // Re-enable opening the launch window if it was suppressed earlier.
    suppressLaunchWindow = false
    showAppWindow(id: MainWindow.id)
  }

  /// Open the SwiftUI Preferences window from the menubar popover.
  func openPreferences() {
    showAppWindow(id: PreferencesWindow.id)
  }

  /// Open the Check Log window (per-app detail behind the last check's failures).
  func openCheckLog() {
    showAppWindow(id: CheckLogWindow.id)
  }

  /// Bring one of the app's scene windows to the front, reopening it if its `NSWindow`
  /// was released after long idle. Prefer a window we already hold (or one still in
  /// `NSApp.windows`); only recreate via SwiftUI's `openWindow` as a last resort —
  /// that path is unreliable once a singleton `Window` scene's window has been torn down.
  private func showAppWindow(id: String) {
    popover.performClose(nil)
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    if let window = appWindows[id]
      ?? NSApp.windows.first(where: { isAppWindow($0) && sceneID(for: $0) == id })
    {
      appWindows[id] = window
      bringToFront(window)
    } else if let openWindowByID {
      Self.log.notice("Scene window \(id, privacy: .public) gone; recreating via openWindow")
      openWindowByID(id)
    } else {
      Self.log.error(
        "Cannot open window \(id, privacy: .public): no window and openWindow unavailable")
    }
  }

  /// Order a window to the front, first nudging it back on-screen if it was restored
  /// onto a display that's no longer connected — otherwise it "opens" out of sight.
  private func bringToFront(_ window: NSWindow) {
    if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
      window.center()
    }
    window.makeKeyAndOrderFront(nil)
  }
}

extension AppDelegate: NSPopoverDelegate {
  func popoverDidClose(_ notification: Notification) {
    stopPopoverMonitors()
    statusItemScreenRect = nil
  }
}
