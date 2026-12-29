import SwiftUI
import AppKit
import ServiceManagement

// MARK: - App

@main
@MainActor
struct BlinkNudgeApp: App {
    @StateObject private var reminder = Reminder()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(reminder: reminder)
        } label: {
            Image(systemName: reminder.isPaused ? "eye.slash" : "eye")
                .accessibilityLabel("BlinkNudge")
        }
    }
}

// MARK: - Menu

@MainActor
struct MenuContent: View {
    @ObservedObject var reminder: Reminder

    private static let intervals: [(String, Double)] = [
        ("20 seconds", 20), ("1 minute", 60), ("2 minutes", 120),
        ("5 minutes", 300), ("10 minutes", 600), ("20 minutes", 1200),
    ]

    var body: some View {
        Text(reminder.statusText)

        Button("Blink Now") { reminder.blinkNow() }

        if reminder.isPaused {
            Button("Resume") { reminder.resume() }
        } else {
            Menu("Pause") {
                Button("For 30 Minutes") { reminder.pause(for: 30 * 60) }
                Button("For 1 Hour") { reminder.pause(for: 60 * 60) }
                Button("Until I Resume") { reminder.pause(for: nil) }
            }
        }

        Divider()

        Picker("Remind Me Every", selection: $reminder.interval) {
            ForEach(Self.intervals, id: \.1) { item in
                Text(item.0).tag(item.1)
            }
        }
        Picker("Style", selection: $reminder.style) {
            ForEach(BlinkStyle.allCases) { style in
                Text(style.title).tag(style)
            }
        }
        Toggle("Play Sound", isOn: $reminder.playSound)
        Toggle("Skip When I'm Away", isOn: $reminder.skipWhenIdle)
        Toggle("Open at Login", isOn: Binding(
            get: { reminder.opensAtLogin },
            set: { reminder.setOpensAtLogin($0) }
        ))

        Divider()

        Button("Quit BlinkNudge") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

enum BlinkStyle: String, CaseIterable, Identifiable {
    case eye, eyelids
    var id: String { rawValue }
    var title: String {
        switch self {
        case .eye: return "Small Eye"
        case .eyelids: return "Full-Screen Eyelids"
        }
    }
}

// MARK: - Scheduling

@MainActor
final class Reminder: NSObject, ObservableObject {
    /// No mouse or keyboard input for this long counts as "away".
    /// Kept generous because people blink least while reading or watching,
    /// which is also when they don't touch the mouse.
    private static let awayAfter: TimeInterval = 5 * 60

    private let defaults = UserDefaults.standard
    private let overlay = BlinkOverlay()
    private var timer: Timer?
    private var screenAsleep = false
    private var screenLocked = false

    @Published var interval: Double {
        didSet {
            defaults.set(interval, forKey: "interval")
            schedule()
        }
    }
    @Published var style: BlinkStyle {
        didSet {
            defaults.set(style.rawValue, forKey: "style")
            blinkNow()  // preview the new style
        }
    }
    @Published var playSound: Bool {
        didSet { defaults.set(playSound, forKey: "playSound") }
    }
    @Published var skipWhenIdle: Bool {
        didSet { defaults.set(skipWhenIdle, forKey: "skipWhenIdle") }
    }
    @Published private(set) var isPaused = false
    @Published private(set) var pausedUntil: Date?
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    override init() {
        defaults.register(defaults: [
            "interval": 120.0, "style": BlinkStyle.eye.rawValue,
            "playSound": false, "skipWhenIdle": true,
        ])
        interval = max(5, defaults.double(forKey: "interval"))
        style = BlinkStyle(rawValue: defaults.string(forKey: "style") ?? "") ?? .eye
        playSound = defaults.bool(forKey: "playSound")
        skipWhenIdle = defaults.bool(forKey: "skipWhenIdle")
        super.init()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(didSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        let system = DistributedNotificationCenter.default()
        system.addObserver(self, selector: #selector(didLock),
                           name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        system.addObserver(self, selector: #selector(didUnlock),
                           name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        schedule()
    }

    var statusText: String {
        if let pausedUntil {
            return "Paused until \(pausedUntil.formatted(date: .omitted, time: .shortened))"
        }
        return isPaused ? "Paused" : "Reminding you to blink"
    }

    func blinkNow() {
        overlay.show(style)
        if playSound, let sound = NSSound(named: "Tink") {
            sound.volume = 0.4
            sound.play()
        }
        schedule()
    }

    func pause(for duration: TimeInterval?) {
        isPaused = true
        pausedUntil = duration.map { Date().addingTimeInterval($0) }
        schedule()
    }

    func resume() {
        isPaused = false
        pausedUntil = nil
        schedule()
    }

    func setOpensAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn't change the login setting"
            alert.informativeText = error.localizedDescription
                + "\n\nMake sure BlinkNudge is in your Applications folder, then try again."
            alert.runModal()
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Restarts the countdown to the next reminder, or to the end of a timed pause.
    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard !screenAsleep, !screenLocked else { return }

        let delay: TimeInterval
        if isPaused {
            guard let pausedUntil else { return }
            delay = max(0.1, pausedUntil.timeIntervalSinceNow)
        } else {
            delay = interval
        }
        let next = Timer(timeInterval: delay, target: self,
                         selector: #selector(timerFired), userInfo: nil, repeats: false)
        next.tolerance = min(delay * 0.05, 5)
        // .common keeps the timer running while a menu is open.
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    @objc private func timerFired() {
        if isPaused {
            resume()
        } else if skipWhenIdle && secondsSinceInput() > Self.awayAfter {
            schedule()
        } else {
            blinkNow()
        }
    }

    private func secondsSinceInput() -> TimeInterval {
        // ~0 is kCGAnyInputEventType, which has no Swift name.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    @objc private func didSleep() { screenAsleep = true; schedule() }
    @objc private func didWake() { screenAsleep = false; schedule() }
    @objc private func didLock() { screenLocked = true; schedule() }
    @objc private func didUnlock() { screenLocked = false; schedule() }
}

// MARK: - Overlay window

@MainActor
final class BlinkState: ObservableObject {
    @Published var openness: CGFloat = 1
    @Published var opacity: Double = 0
}

/// Shows the blink above everything else. It ignores clicks and never takes focus.
@MainActor
final class BlinkOverlay {
    private var panel: NSPanel?
    private var animation: Task<Void, Never>?

    func show(_ requested: BlinkStyle) {
        animation?.cancel()
        panel?.orderOut(nil)

        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
                ?? NSScreen.main else { return }

        // With Reduce Motion on, always use the small eye and only fade it.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let style: BlinkStyle = reduceMotion ? .eye : requested

        let state = BlinkState()
        let content: AnyView
        let frame: NSRect
        switch style {
        case .eye:
            let size = NSSize(width: 180, height: 110)
            let area = screen.visibleFrame
            frame = NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - 20,
                           width: size.width, height: size.height)
            content = AnyView(EyeView(state: state))
        case .eyelids:
            frame = screen.frame
            content = AnyView(EyelidsView(state: state))
        }

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel

        animation = Task { [weak self] in
            do {
                switch (style, reduceMotion) {
                case (.eye, true): try await Self.fadeOnly(state)
                case (.eye, false): try await Self.blinkEye(state)
                case (.eyelids, _): try await Self.blinkEyelids(state)
                }
                panel.orderOut(nil)
                if self?.panel === panel { self?.panel = nil }
            } catch {
                // Cancelled: a newer blink has already replaced this one.
            }
        }
    }

    private static func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func blinkEye(_ state: BlinkState) async throws {
        try await pause(0.05)
        withAnimation(.easeOut(duration: 0.3)) { state.opacity = 1 }
        try await pause(0.6)
        for _ in 0..<2 {
            withAnimation(.easeIn(duration: 0.16)) { state.openness = 0 }
            try await pause(0.3)
            withAnimation(.easeOut(duration: 0.24)) { state.openness = 1 }
            try await pause(0.5)
        }
        withAnimation(.easeIn(duration: 0.35)) { state.opacity = 0 }
        try await pause(0.4)
    }

    private static func fadeOnly(_ state: BlinkState) async throws {
        state.openness = 0
        try await pause(0.05)
        withAnimation(.easeOut(duration: 0.4)) { state.opacity = 1 }
        try await pause(1.8)
        withAnimation(.easeIn(duration: 0.4)) { state.opacity = 0 }
        try await pause(0.45)
    }

    private static func blinkEyelids(_ state: BlinkState) async throws {
        state.opacity = 1
        try await pause(0.05)
        withAnimation(.easeInOut(duration: 0.3)) { state.openness = 0 }
        try await pause(0.4)
        withAnimation(.easeInOut(duration: 0.4)) { state.openness = 1 }
        try await pause(0.45)
    }
}

// MARK: - Drawing

struct EyeView: View {
    @ObservedObject var state: BlinkState

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color.black.opacity(0.78))
            ZStack {
                EyeShape(openness: state.openness).fill(Color.white)
                ZStack {
                    Circle().fill(Color(red: 0.16, green: 0.55, blue: 0.62)).frame(width: 42, height: 42)
                    Circle().fill(Color.black).frame(width: 20, height: 20)
                    Circle().fill(Color.white).frame(width: 8, height: 8).offset(x: 7, y: -7)
                }
                .clipShapeOfEye(openness: state.openness)
                EyeShape(openness: state.openness)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 110, height: 60)
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(state.opacity)
    }
}

private extension View {
    /// Hides whatever part of the iris the lids are covering.
    func clipShapeOfEye(openness: CGFloat) -> some View {
        frame(width: 110, height: 60).mask(EyeShape(openness: openness))
    }
}

/// An almond eye. The lower lid stays put while the upper lid comes down to meet it.
struct EyeShape: Shape {
    var openness: CGFloat
    var animatableData: CGFloat {
        get { openness }
        set { openness = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let left = CGPoint(x: rect.minX, y: rect.midY)
        let right = CGPoint(x: rect.maxX, y: rect.midY)
        let lower = rect.midY + rect.height * 0.8
        let upperOpen = rect.midY - rect.height
        let upper = lower + (upperOpen - lower) * openness
        var path = Path()
        path.move(to: left)
        path.addQuadCurve(to: right, control: CGPoint(x: rect.midX, y: upper))
        path.addQuadCurve(to: left, control: CGPoint(x: rect.midX, y: lower))
        path.closeSubpath()
        return path
    }
}

struct EyelidsView: View {
    @ObservedObject var state: BlinkState

    var body: some View {
        // Even-odd fill darkens everything outside the opening between the lids.
        EyelidsShape(openness: state.openness)
            .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
            .opacity(state.opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
    }
}

/// The full screen with an oval opening that shrinks to nothing as the lids close.
struct EyelidsShape: Shape {
    var openness: CGFloat
    var animatableData: CGFloat {
        get { openness }
        set { openness = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        // At 1.5x the screen size, the oval clears every corner when fully open.
        let width = rect.width * 1.5
        let height = rect.height * 1.5 * max(0, openness)
        // Any part of the oval past the screen edge is cut off by the window.
        let opening = Path(ellipseIn: CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2,
                                             width: width, height: height))
        path.addPath(opening)
        return path
    }
}
