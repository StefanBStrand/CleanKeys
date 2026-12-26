//
//  AppDelegate.swift
//  CleanKeys
//
//  Created by Stefan Boytchev on 21/05/2024.
//

import Cocoa

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    // Retain the storyboard window and its session owner even after the window closes.
    private var mainWindow: NSWindow?
    private var controller: ViewController? { mainWindow?.contentViewController as? ViewController }
    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()
    private let durationItem = NSMenuItem(title: "Cleaning Duration", action: nil, keyEquivalent: "")
    private let smartItem = NSMenuItem(title: "Smart Countdown", action: #selector(toggleSmartCountdown), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let window = NSApp.windows.first(where: { $0.contentViewController is ViewController }) {
            registerMainWindow(window)
        }
    }

    func registerMainWindow(_ window: NSWindow) {
        guard mainWindow == nil, let controller = window.contentViewController as? ViewController else { return }
        mainWindow = window

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        let image = NSImage.crumbMenu
        image.isTemplate = true
        item.button?.image = image
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        statusMenu.autoenablesItems = false
        statusMenu.addItem(withTitle: "Open CrumbMode", action: #selector(openWindow), keyEquivalent: "").target = self
        let durations = NSMenu()
        durations.autoenablesItems = false
        for seconds in ViewController.cleaningDurations {
            let option = durations.addItem(withTitle: "\(seconds) seconds", action: #selector(selectDuration(_:)), keyEquivalent: "")
            option.tag = seconds
            option.target = self
        }
        durationItem.submenu = durations
        statusMenu.addItem(durationItem)
        smartItem.target = self
        statusMenu.addItem(smartItem)
        statusMenu.addItem(.separator())
        statusMenu.addItem(withTitle: "Quit CrumbMode", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp

        controller.onStatusTitleChange = { [weak self] title in
            self?.updateStatus(title: title)
        }
        updateStatus(title: "")
    }

    private func updateStatus(title: String) {
        guard let button = statusItem?.button, let controller else { return }
        if controller.isKeyboardDisabled, button.title == title { return }
        button.title = title
        let action = controller.isKeyboardDisabled ? "Unlock Keyboard" : "Lock Keyboard"
        button.imagePosition = controller.isKeyboardDisabled ? .imageLeading : .imageOnly
        button.toolTip = action
        button.setAccessibilityLabel("CrumbMode, \(action)")
        durationItem.isEnabled = !controller.isKeyboardDisabled
        smartItem.isEnabled = !controller.isKeyboardDisabled
        smartItem.state = controller.smartCountdownEnabled ? .on : .off
    }

    @objc private func statusClicked(_ button: NSStatusBarButton) {
        guard let controller else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            for option in durationItem.submenu?.items ?? [] {
                option.state = option.tag == controller.selectedDuration ? .on : .off
            }
            let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            statusMenu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
        } else {
            controller.toggleKeyboardLock(confirm: false)
        }
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        controller?.selectDuration(sender.tag)
    }

    @objc private func toggleSmartCountdown() {
        guard let controller else { return }
        controller.toggleSmartCountdown()
        smartItem.state = controller.smartCountdownEnabled ? .on : .off
    }

    @objc private func openWindow() {
        NSApp.unhide(nil)
        NSApp.activate()
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard mainWindow != nil else { return true }
        openWindow()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }
}

