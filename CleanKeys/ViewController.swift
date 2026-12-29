//
//  ViewController.swift
//  CleanKeys
//

import Cocoa
import ApplicationServices
import IOKit.hidsystem
import OSLog

class ViewController: NSViewController {
    private let session = LockSession()
    var isKeyboardDisabled: Bool { session.state.deadline != nil }
    private var isStartingLock = false
    var onStatusTitleChange: ((String) -> Void)?
    private static let durationRange = LockState.cleaningRange
    static let cleaningDurations = LockState.cleaningDurations
    private static let logger = Logger(subsystem: "Devstrand.CleanKeys", category: "KeyboardLock")

    @IBOutlet weak var countdownLabel: NSTextField!
    @IBOutlet weak var disableButton: NSButton!
    @IBOutlet weak var durationSlider: NSSlider!
    @IBOutlet weak var durationLabel: NSTextField!
    @IBOutlet private weak var headingLabel: NSTextField!
    @IBOutlet private weak var supportingLabel: NSTextField!
    @IBOutlet private weak var footerLabel: NSTextField!
    @IBOutlet private weak var keyboardIcon: NSImageView!
    @IBOutlet private weak var countdownProgress: NSProgressIndicator!

    private var originalFooterText = ""
    private let defaultDisableDurationKey = "defaultDisableDuration"
    private let smartCountdownKey = "smartCountdown"
    var smartCountdownEnabled: Bool { UserDefaults.standard.bool(forKey: smartCountdownKey) }

    override func viewDidLoad() {
        super.viewDidLoad()
        originalFooterText = footerLabel.stringValue
        let savedDuration = UserDefaults.standard.integer(forKey: defaultDisableDurationKey)
        durationSlider.minValue = Double(Self.durationRange.lowerBound)
        durationSlider.maxValue = Double(Self.durationRange.upperBound)
        durationSlider.integerValue = LockState.restoredDuration(savedDuration)
        countdownLabel.font = .monospacedDigitSystemFont(ofSize: 28, weight: .semibold)
        countdownLabel.setAccessibilityLabel("Time remaining")
        durationSlider.setAccessibilityLabel("Lock duration in seconds")
        keyboardIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 48, weight: .regular)
        keyboardIcon.contentTintColor = .secondaryLabelColor
        keyboardIcon.setAccessibilityElement(false)
        disableButton.controlSize = .large
        disableButton.bezelStyle = .rounded
        disableButton.bezelColor = .controlAccentColor
        disableButton.font = .systemFont(ofSize: 15, weight: .semibold)
        countdownProgress.isIndeterminate = false
        countdownProgress.style = .bar
        countdownProgress.controlSize = .small
        countdownProgress.minValue = 0
        countdownProgress.setAccessibilityLabel("Lock time remaining")
        updatePresentation()

        NotificationCenter.default.addObserver(self, selector: #selector(unlockForNotification(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(unlockForNotification(_:)),
                                                          name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(unlockForNotification(_:)),
                                                          name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if let window = view.window {
            (NSApp.delegate as? AppDelegate)?.registerMainWindow(window)
            NotificationCenter.default.addObserver(self, selector: #selector(unlockForNotification(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }
    }

    @IBAction func durationSliderChanged(_ sender: NSSlider) {
        let duration = selectedDuration
        updatePresentation()
        UserDefaults.standard.set(duration, forKey: defaultDisableDurationKey)
    }

    var selectedDuration: Int {
        min(max(durationSlider.integerValue, Self.durationRange.lowerBound), Self.durationRange.upperBound)
    }

    func selectDuration(_ seconds: Int) {
        guard !isKeyboardDisabled, !isStartingLock, Self.cleaningDurations.contains(seconds) else { return }
        durationSlider.integerValue = seconds
        durationSliderChanged(durationSlider)
    }

    func toggleSmartCountdown() {
        guard !isKeyboardDisabled, !isStartingLock else { return }
        UserDefaults.standard.set(!smartCountdownEnabled, forKey: smartCountdownKey)
    }

    @IBAction func disableInput(_ sender: NSButton) {
        toggleKeyboardLock(confirm: true)
    }

    func toggleKeyboardLock(confirm: Bool) {
        if isKeyboardDisabled {
            enableKeyboard()
            return
        }
        guard !isStartingLock else { return }
        isStartingLock = true
        defer { isStartingLock = false }

        if confirm {
            let alert = NSAlert()
            alert.messageText = "Disable Input"
            alert.informativeText = smartCountdownEnabled
                ? "Your keyboard locks immediately. The first key press starts a \(selectedDuration)-second countdown. Without a press, it unlocks after \(LockState.waitLimit) seconds."
                : "This will disable your keyboard for \(selectedDuration) seconds. Do you want to proceed?"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Disable")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        disableKeyboard()
    }

    private func disableKeyboard() {
        do {
            try session.start(seconds: selectedDuration, smart: smartCountdownEnabled,
                              checkPermission: {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                return AXIsProcessTrustedWithOptions(options)
            }, createTap: createTap)
        } catch {
            switch error {
            case .alreadyActive:
                return
            case .permissionDenied:
                ViewController.logger.error("Accessibility permission unavailable; keyboard lock not started.")
                showAlert("Accessibility permission required",
                          "Allow CrumbMode in System Settings > Privacy & Security > Accessibility, then try again. If access is still unavailable, quit and reopen CrumbMode. The keyboard has not been disabled.")
            case .tapCreation:
                ViewController.logger.error("Could not create keyboard event tap.")
                showAlert("Could not disable keyboard",
                          "macOS could not create the keyboard event tap. Check CrumbMode in System Settings > Privacy & Security > Accessibility and reopen the app if needed. The keyboard has not been disabled.")
            case .sourceCreation:
                ViewController.logger.error("Could not create keyboard event-tap run-loop source.")
                updatePresentation()
                showAlert("Could not disable keyboard", "The keyboard event source could not be created. The keyboard has not been disabled.")
            case .tapDisabled:
                ViewController.logger.error("macOS did not enable the keyboard event tap.")
                updatePresentation()
                showAlert("Could not disable keyboard", "macOS did not enable the keyboard event tap. Check Accessibility permission and try again.")
            }
            return
        }

        let countdown = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateCountdown()
        }
        session.countdownTimer = countdown
        // Common modes include AppKit menu tracking, so the menu can stay open at expiry.
        RunLoop.main.add(countdown, forMode: .common)
        scheduleUnlockAndRefresh()
    }

    private func createTap() throws(LockSession.StartError) -> LockSession.Tap {
        // Core Graphics has no named systemDefined case; AppKit/NX_SYSDEFINED is type 14.
        let systemDefinedMask = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        let eventMask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(systemDefinedMask) {
            $0 | (CGEventMask(1) << $1.rawValue)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, context in
                guard let context = context else {
                    return Unmanaged.passUnretained(event)
                }
                let controller = Unmanaged<ViewController>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    // Fail open: never silently resume blocking after macOS disables the tap.
                    if type == .tapDisabledByTimeout {
                        ViewController.logger.error("Event tap disabled by timeout; ending keyboard lock.")
                    } else {
                        ViewController.logger.error("Event tap disabled by user input; ending keyboard lock.")
                    }

                    controller.enableKeyboard()
                    return Unmanaged.passUnretained(event)
                }
                let now = ContinuousClock.now
                guard controller.session.remainingOrUnlock(at: now) != nil else {
                    controller.updatePresentation()
                    return Unmanaged.passUnretained(event)
                }
                if type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue) {
                    // Preserve other subtypes (including auxiliary mouse buttons) and unknown controls.
                    guard let isPress = controller.auxiliaryControlPress(event) else {
                        return Unmanaged.passUnretained(event)
                    }
                    if isPress { controller.beginCleaningIfWaiting(at: now) }
                    return nil
                }
                if type == .keyDown || type == .keyUp || type == .flagsChanged {
                    if controller.session.state.isWaiting {
                        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                            controller.beginCleaningIfWaiting(at: now)
                        } else if type == .flagsChanged,
                                  let key = CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)),
                                  CGEventSource.keyState(.hidSystemState, key: key) {
                            controller.beginCleaningIfWaiting(at: now)
                        }
                    }
                    return nil
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            throw .tapCreation
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            throw .sourceCreation
        }
        return LockSession.Tap(enable: {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            return CGEvent.tapIsEnabled(tap: tap)
        }, invalidate: {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        })
    }

    private func beginCleaningIfWaiting(at now: ContinuousClock.Instant) {
        guard session.beginCleaning(at: now) else { return }
        scheduleUnlockAndRefresh()
    }

    private func scheduleUnlockAndRefresh() {
        // Replace the waiting timeout when cleaning starts. Keep the same countdown timer.
        session.disableTimer?.invalidate()
        guard let remaining = session.remainingOrUnlock(at: .now)?.components else {
            updatePresentation()
            return
        }
        let interval = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let unlock = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.enableKeyboard()
        }
        session.disableTimer = unlock
        RunLoop.main.add(unlock, forMode: .common)
        updatePresentation()
        updateCountdown()
    }

    // nil passes through, false blocks a release or repeat, true blocks a fresh press.
    private func auxiliaryControlPress(_ event: CGEvent) -> Bool? {
        guard let auxiliary = NSEvent(cgEvent: event), auxiliary.type == .systemDefined,
              auxiliary.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return nil }
        // NX auxiliary data1: high 16 bits are control type; bits 8–15 are down/up.
        // Match both transitions (and repeats), without logging or retaining the payload.
        let keyType = Int32((auxiliary.data1 >> 16) & 0xffff)
        let state = (auxiliary.data1 >> 8) & 0xff
        guard state == NX_KEYDOWN || state == NX_KEYUP else { return nil }
        switch keyType {
        case NX_KEYTYPE_PLAY, NX_KEYTYPE_NEXT, NX_KEYTYPE_PREVIOUS,
             NX_KEYTYPE_FAST, NX_KEYTYPE_REWIND,
             NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN, NX_KEYTYPE_MUTE,
             NX_KEYTYPE_BRIGHTNESS_UP, NX_KEYTYPE_BRIGHTNESS_DOWN,
             NX_KEYTYPE_ILLUMINATION_UP, NX_KEYTYPE_ILLUMINATION_DOWN, NX_KEYTYPE_ILLUMINATION_TOGGLE:
            return state == NX_KEYDOWN && (auxiliary.data1 & 1) == 0
        default:
            return nil
        }
    }

    private func updateCountdown() {
        guard isKeyboardDisabled else { return }
        guard let remaining = session.remainingOrUnlock(at: .now)?.components else {
            updatePresentation()
            return
        }
        let seconds = remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0)
        let timeText = "\(seconds) \(seconds == 1 ? "second" : "seconds")"
        if session.state.isWaiting {
            footerLabel.stringValue = "No keypress? Automatically unlocks in \(timeText)."
            return
        }
        let remainingSeconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        // Presentation only: reuse the existing deadline and 0.25-second countdown updates.
        countdownProgress.doubleValue = min(countdownProgress.maxValue, max(0, remainingSeconds))
        onStatusTitleChange?("\(seconds)s")
        countdownLabel.stringValue = "\(timeText) remaining"
        countdownLabel.setAccessibilityValue(countdownLabel.stringValue)
        countdownLabel.isHidden = false
    }

    @objc private func unlockForNotification(_: Notification) {
        enableKeyboard()
    }

    private func enableKeyboard() {
        session.unlock()
        updatePresentation()
    }

    // Presentation mirrors the existing lock state; it never starts or stops a session.
    private func updatePresentation() {
        guard isViewLoaded else { return }
        if !session.state.isWaiting { footerLabel.stringValue = originalFooterText }
        headingLabel.stringValue = isKeyboardDisabled ? "Keyboard Locked" : "CrumbMode"
        supportingLabel.stringValue = isKeyboardDisabled
            ? "Your keyboard is temporarily locked."
            : "Temporarily block keys while you clean."
        durationSlider.isEnabled = !isKeyboardDisabled
        durationSlider.isHidden = isKeyboardDisabled
        durationLabel.isHidden = isKeyboardDisabled
        countdownProgress.isHidden = !isKeyboardDisabled
        if isKeyboardDisabled {
            countdownProgress.maxValue = Double(selectedDuration)
            countdownProgress.doubleValue = countdownProgress.maxValue
        } else {
            countdownProgress.doubleValue = 0
        }
        durationLabel.stringValue = "Lock for \(selectedDuration) seconds"
        durationLabel.textColor = isKeyboardDisabled ? .secondaryLabelColor : .labelColor
        disableButton.title = isKeyboardDisabled ? "Unlock Keyboard" : "Lock Keyboard"
        disableButton.setAccessibilityHelp(isKeyboardDisabled
            ? "Click to restore keyboard input immediately."
            : "Temporarily block keyboard input for the selected duration.")
        // Keep the countdown's fixed-height slot in both states so Unlock never moves.
        countdownLabel.isHidden = false
        countdownLabel.setAccessibilityLabel(session.state.isWaiting ? "Keyboard status" : "Time remaining")
        if session.state.isWaiting {
            headingLabel.stringValue = "Ready to clean"
            supportingLabel.stringValue = "Start wiping your keyboard to begin the countdown."
            countdownLabel.stringValue = "Keyboard Locked"
            countdownLabel.setAccessibilityValue(countdownLabel.stringValue)
            onStatusTitleChange?("…")
        } else if !isKeyboardDisabled {
            onStatusTitleChange?("")
            countdownLabel.stringValue = ""
            countdownLabel.setAccessibilityValue(nil)
        }
    }

    private func showAlert(_ title: String, _ message: String) {
        // A menu bar lock can fail while another application is frontmost.
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    deinit {
        session.unlock()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}
