//
//  ViewController.swift
//  CleanKeys
//

import Cocoa
import ApplicationServices
import IOKit.hidsystem
import OSLog

private enum LockState {
    static let cleaningRange = 5...25
    static let waitLimit = 10

    case idle
    case waiting(until: ContinuousClock.Instant, cleaningSeconds: Int)
    case cleaning(until: ContinuousClock.Instant)

    var deadline: ContinuousClock.Instant? {
        switch self {
        case .idle: return nil
        case .waiting(let until, _), .cleaning(let until): return until
        }
    }

    var isWaiting: Bool {
        if case .waiting = self { return true }
        return false
    }

    static func start(at now: ContinuousClock.Instant, seconds: Int, smart: Bool) -> Self {
        if smart {
            return .waiting(until: now.advanced(by: .seconds(waitLimit)), cleaningSeconds: seconds)
        }
        return .cleaning(until: now.advanced(by: .seconds(seconds)))
    }

    mutating func beginCleaning(at now: ContinuousClock.Instant) -> Bool {
        guard case .waiting(let timeout, let seconds) = self, now < timeout else { return false }
        // The waiting deadline is 10 seconds after activation. Never exceed 35 seconds total.
        let hardLimit = timeout.advanced(by: .seconds(Self.cleaningRange.upperBound))
        self = .cleaning(until: min(now.advanced(by: .seconds(seconds)), hardLimit))
        return true
    }
}

class ViewController: NSViewController {
    private var disableTimer: Timer?
    private var countdownTimer: Timer?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var lockState = LockState.idle
    var isKeyboardDisabled: Bool { lockState.deadline != nil }
    private var isStartingLock = false
    var onStatusTitleChange: ((String) -> Void)?
    private static let durationRange = LockState.cleaningRange
    static let cleaningDurations = stride(from: durationRange.lowerBound, through: durationRange.upperBound, by: 5)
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
    private let initialDefaultDuration = 10

    override func viewDidLoad() {
        super.viewDidLoad()
        originalFooterText = footerLabel.stringValue
        let savedDuration = UserDefaults.standard.integer(forKey: defaultDisableDurationKey)
        durationSlider.minValue = Double(Self.durationRange.lowerBound)
        durationSlider.maxValue = Double(Self.durationRange.upperBound)
        durationSlider.integerValue = Self.cleaningDurations.contains(savedDuration) ? savedDuration : initialDefaultDuration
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
        guard !isKeyboardDisabled, eventTap == nil else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let accessibilityTrusted = AXIsProcessTrustedWithOptions(options)

        guard accessibilityTrusted else {
            ViewController.logger.error("Accessibility permission unavailable; keyboard lock not started.")
            showAlert("Accessibility permission required",
                      "Allow CrumbMode in System Settings > Privacy & Security > Accessibility, then try again. If access is still unavailable, quit and reopen CrumbMode. The keyboard has not been disabled.")
            return
        }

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
                guard let deadline = controller.lockState.deadline, now < deadline else {
                    controller.enableKeyboard()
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
                    if controller.lockState.isWaiting {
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
            ViewController.logger.error("Could not create keyboard event tap.")
            showAlert("Could not disable keyboard",
                      "macOS could not create the keyboard event tap. Check CrumbMode in System Settings > Privacy & Security > Accessibility and reopen the app if needed. The keyboard has not been disabled.")
            return
        }
        eventTap = tap
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            ViewController.logger.error("Could not create keyboard event-tap run-loop source.")
            enableKeyboard()
            showAlert("Could not disable keyboard", "The keyboard event source could not be created. The keyboard has not been disabled.")
            return
        }
        runLoopSource = source
        let duration = selectedDuration
        lockState = .start(at: .now, seconds: duration, smart: smartCountdownEnabled)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        guard CGEvent.tapIsEnabled(tap: tap) else {
            ViewController.logger.error("macOS did not enable the keyboard event tap.")
            enableKeyboard()
            showAlert("Could not disable keyboard", "macOS did not enable the keyboard event tap. Check Accessibility permission and try again.")
            return
        }

        let countdown = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateCountdown()
        }
        countdownTimer = countdown
        // Common modes include AppKit menu tracking, so the menu can stay open at expiry.
        RunLoop.main.add(countdown, forMode: .common)
        scheduleUnlockAndRefresh()
    }

    private func beginCleaningIfWaiting(at now: ContinuousClock.Instant) {
        guard lockState.beginCleaning(at: now) else { return }
        scheduleUnlockAndRefresh()
    }

    private func scheduleUnlockAndRefresh() {
        // Replace the waiting timeout when cleaning starts. Keep the same countdown timer.
        disableTimer?.invalidate()
        let now = ContinuousClock.now
        guard let deadline = lockState.deadline, now < deadline else {
            enableKeyboard()
            return
        }
        let remaining = now.duration(to: deadline).components
        let interval = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let unlock = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.enableKeyboard()
        }
        disableTimer = unlock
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
        guard let deadline = lockState.deadline else { return }
        let now = ContinuousClock.now
        guard now < deadline else {
            enableKeyboard()
            return
        }
        let remaining = now.duration(to: deadline).components
        let seconds = remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0)
        let timeText = "\(seconds) \(seconds == 1 ? "second" : "seconds")"
        if lockState.isWaiting {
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
        cleanupLock()
        updatePresentation()
    }

    // Presentation mirrors the existing lock state; it never starts or stops a session.
    private func updatePresentation() {
        guard isViewLoaded else { return }
        if !lockState.isWaiting { footerLabel.stringValue = originalFooterText }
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
        countdownLabel.setAccessibilityLabel(lockState.isWaiting ? "Keyboard status" : "Time remaining")
        if lockState.isWaiting {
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

    private func cleanupLock() {
        lockState = .idle
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        runLoopSource = nil
        eventTap = nil
        disableTimer?.invalidate()
        disableTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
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
        cleanupLock()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}
