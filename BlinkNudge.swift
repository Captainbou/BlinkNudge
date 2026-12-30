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

    private static let lookAwayIntervals: [(String, Double)] = [
        ("Off", 0), ("20 minutes", 1200), ("25 minutes", 1500),
        ("30 minutes", 1800), ("1 hour", 3600),
    ]

    var body: some View {
        Text(reminder.statusText)

        Button("Blink Now") { reminder.blinkNow() }
        if reminder.isLookingAway {
            Button("Skip This Break") { reminder.skipLookAway() }
        } else {
            Button("Look Away Now") { reminder.lookAwayNow() }
        }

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

        Picker("Blink Every", selection: $reminder.interval) {
            ForEach(Self.intervals, id: \.1) { item in
                Text(item.0).tag(item.1)
            }
        }
        Picker("Look Away Every", selection: $reminder.lookAwayInterval) {
            ForEach(Self.lookAwayIntervals, id: \.1) { item in
                Text(item.0).tag(item.1)
            }
        }
        Picker("Blink Style", selection: $reminder.style) {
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
    private let lookAwayOverlay = LookAwayOverlay()
    private var timer: Timer?
    private var lookAwayTimer: Timer?
    private var screenAsleep = false
    private var screenLocked = false

    @Published var interval: Double {
        didSet {
            defaults.set(interval, forKey: "interval")
            schedule()
        }
    }
    /// Seconds between look-away breaks. Zero turns them off.
    @Published var lookAwayInterval: Double {
        didSet {
            defaults.set(lookAwayInterval, forKey: "lookAwayInterval")
            scheduleLookAway()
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
    @Published private(set) var isLookingAway = false
    @Published private(set) var isPaused = false
    @Published private(set) var pausedUntil: Date?
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    override init() {
        defaults.register(defaults: [
            "interval": 120.0, "style": BlinkStyle.eye.rawValue,
            "playSound": false, "skipWhenIdle": true, "lookAwayInterval": 0.0,
        ])
        interval = max(5, defaults.double(forKey: "interval"))
        lookAwayInterval = max(0, defaults.double(forKey: "lookAwayInterval"))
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
        scheduleAll()
    }

    var statusText: String {
        if let pausedUntil {
            return "Paused until \(pausedUntil.formatted(date: .omitted, time: .shortened))"
        }
        return isPaused ? "Paused" : "Reminding you to blink"
    }

    func blinkNow() {
        if isLookingAway { skipLookAway() }
        overlay.show(style)
        play("Tink")
        schedule()
    }

    func lookAwayNow() {
        overlay.dismiss()
        isLookingAway = lookAwayOverlay.show { [weak self] in self?.lookAwayFinished() }
        if isLookingAway { play("Tink") }
        scheduleLookAway()
    }

    func skipLookAway() {
        lookAwayOverlay.dismiss()
        isLookingAway = false
        scheduleLookAway()
    }

    private func lookAwayFinished() {
        isLookingAway = false
        play("Glass")  // so you know the break is over without watching the screen
        scheduleAll()
    }

    private func play(_ name: String) {
        guard playSound, let sound = NSSound(named: name) else { return }
        sound.volume = 0.4
        sound.play()
    }

    func pause(for duration: TimeInterval?) {
        isPaused = true
        pausedUntil = duration.map { Date().addingTimeInterval($0) }
        skipLookAway()
        schedule()
    }

    func resume() {
        isPaused = false
        pausedUntil = nil
        scheduleAll()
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

    private func scheduleAll() {
        schedule()
        scheduleLookAway()
    }

    /// Restarts the countdown to the next blink, or to the end of a timed pause.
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
        timer = startTimer(after: delay, action: #selector(timerFired))
    }

    /// Restarts the countdown to the next look-away break, if breaks are on.
    private func scheduleLookAway() {
        lookAwayTimer?.invalidate()
        lookAwayTimer = nil
        guard lookAwayInterval > 0, !isPaused, !screenAsleep, !screenLocked else { return }
        lookAwayTimer = startTimer(after: lookAwayInterval, action: #selector(lookAwayTimerFired))
    }

    private func startTimer(after delay: TimeInterval, action: Selector) -> Timer {
        let next = Timer(timeInterval: delay, target: self,
                         selector: action, userInfo: nil, repeats: false)
        next.tolerance = min(delay * 0.05, 5)
        // .common keeps the timer running while a menu is open.
        RunLoop.main.add(next, forMode: .common)
        return next
    }

    @objc private func timerFired() {
        if isPaused {
            resume()
        } else if isLookingAway || isAway {
            schedule()
        } else {
            blinkNow()
        }
    }

    @objc private func lookAwayTimerFired() {
        if isLookingAway || isAway {
            scheduleLookAway()
        } else {
            lookAwayNow()
        }
    }

    private var isAway: Bool {
        skipWhenIdle && secondsSinceInput() > Self.awayAfter
    }

    private func secondsSinceInput() -> TimeInterval {
        // ~0 is kCGAnyInputEventType, which has no Swift name.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    @objc private func didSleep() { screenAsleep = true; screenChanged() }
    @objc private func didWake() { screenAsleep = false; screenChanged() }
    @objc private func didLock() { screenLocked = true; screenChanged() }
    @objc private func didUnlock() { screenLocked = false; screenChanged() }

    /// Time with the screen off already rests your eyes, so both countdowns start over.
    private func screenChanged() {
        if isLookingAway { skipLookAway() }
        scheduleAll()
    }
}

// MARK: - Overlay window

@MainActor
final class BlinkState: ObservableObject {
    @Published var openness: CGFloat = 1
    @Published var opacity: Double = 0
}

private extension NSScreen {
    /// The screen the pointer is on.
    @MainActor static var current: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? main
    }
}

/// A clear panel above everything else. It ignores clicks and never takes focus.
@MainActor
private func showOverlayPanel(frame: NSRect, content: AnyView) -> NSPanel {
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
    return panel
}

/// Shows the blink animation.
@MainActor
final class BlinkOverlay {
    private var panel: NSPanel?
    private var animation: Task<Void, Never>?

    func dismiss() {
        animation?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    func show(_ requested: BlinkStyle) {
        dismiss()
        guard let screen = NSScreen.current else { return }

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

        let panel = showOverlayPanel(frame: frame, content: content)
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

// MARK: - Look-away break

@MainActor
final class LookAwayState: ObservableObject {
    @Published var isVisible = false
}

/// Shows a sunset card for the length of a break.
@MainActor
final class LookAwayOverlay {
    private static let duration: TimeInterval = 20

    private var panel: NSPanel?
    private var animation: Task<Void, Never>?

    /// Returns false if there is no screen to show the break on.
    /// `onFinish` runs when the countdown ends, but not if the break is dismissed.
    func show(onFinish: @escaping @MainActor () -> Void) -> Bool {
        dismiss()
        guard let screen = NSScreen.current else { return false }

        let size = NSSize(width: 440, height: 264)
        let area = screen.visibleFrame
        let frame = NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height,
                           width: size.width, height: size.height)
        let state = LookAwayState()
        let view = LookAwayView(
            state: state, start: Date(), duration: Self.duration,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let panel = showOverlayPanel(frame: frame, content: AnyView(view))
        self.panel = panel

        animation = Task { [weak self] in
            do {
                try await Self.pause(0.05)
                withAnimation(.easeOut(duration: 0.5)) { state.isVisible = true }
                try await Self.pause(Self.duration)
                onFinish()
                withAnimation(.easeIn(duration: 0.5)) { state.isVisible = false }
                try await Self.pause(0.55)
                panel.orderOut(nil)
                if self?.panel === panel { self?.panel = nil }
            } catch {
                // Cancelled: the break was dismissed or replaced.
            }
        }
        return true
    }

    func dismiss() {
        animation?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    private static func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

struct LookAwayView: View {
    @ObservedObject var state: LookAwayState
    let start: Date
    let duration: TimeInterval
    let reduceMotion: Bool

    var body: some View {
        // With Reduce Motion on, the scene only changes once a second.
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 : 1.0 / 30.0)) { timeline in
            card(elapsed: min(max(0, timeline.date.timeIntervalSince(start)), duration))
        }
        .scaleEffect(state.isVisible || reduceMotion ? 1 : 0.92)
        .opacity(state.isVisible ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func card(elapsed: TimeInterval) -> some View {
        let progress = elapsed / duration
        let scene = SunsetScene(progress: progress, time: reduceMotion ? 0 : elapsed,
                                showsMovement: !reduceMotion)
        return VStack(spacing: 0) {
            Canvas { context, _ in scene.draw(in: context) }
                .frame(width: SunsetScene.width, height: SunsetScene.height)

            HStack(spacing: 14) {
                GazingEye(time: reduceMotion ? nil : elapsed)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Look into the distance")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Find something at least 20 feet (6 m) away")
                        .font(.system(size: 12))
                        .foregroundColor(Color.white.opacity(0.75))
                }
                Spacer(minLength: 0)
                countdown(progress: progress, secondsLeft: Int((duration - elapsed).rounded(.up)))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 18)
            .frame(width: SunsetScene.width, height: 64)
            .background(Color(red: 0.07, green: 0.09, blue: 0.14))
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func countdown(progress: Double, secondsLeft: Int) -> some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 3)
            Circle()
                .trim(from: 0, to: 1 - progress)
                .stroke(Color(red: 0.98, green: 0.66, blue: 0.40),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(secondsLeft)")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
        }
        .frame(width: 36, height: 36)
    }
}

/// The app's eye, glancing from side to side. A nil time keeps it still.
struct GazingEye: View {
    let time: Double?

    var body: some View {
        let shape = EyeShape(openness: openness)
        ZStack {
            shape.fill(Color.white)
            ZStack {
                Circle().fill(Color(red: 0.16, green: 0.55, blue: 0.62)).frame(width: 17, height: 17)
                Circle().fill(Color.black).frame(width: 8, height: 8)
                Circle().fill(Color.white).frame(width: 3, height: 3).offset(x: 3, y: -3)
            }
            .offset(x: gaze)
            .frame(width: 46, height: 25)
            .mask(shape)
            shape.stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 46, height: 25)
    }

    /// tanh makes the eye dart across and then rest at each side.
    private var gaze: CGFloat {
        guard let time else { return 0 }
        return CGFloat(9 * tanh(3 * sin(time * 1.3)))
    }

    /// A quick blink every four seconds.
    private var openness: CGFloat {
        guard let time else { return 1 }
        let phase = time.truncatingRemainder(dividingBy: 4) - 3.6
        guard phase > 0 else { return 1 }
        return CGFloat(min(1, abs(phase - 0.2) / 0.2))
    }
}

/// A landscape that goes from day through sunset to a starry night as the break runs.
struct SunsetScene {
    static let width: Double = 400
    static let height: Double = 160

    let progress: Double
    let time: Double
    let showsMovement: Bool

    private var w: Double { Self.width }
    private var h: Double { Self.height }

    private struct RGB {
        var r, g, b: Double
        init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }
        func mixed(with other: RGB, _ t: Double) -> RGB {
            RGB(r + (other.r - r) * t, g + (other.g - g) * t, b + (other.b - b) * t)
        }
        var color: Color { Color(red: r, green: g, blue: b) }
    }

    /// The color for this moment, given its day, sunset and night versions.
    private func shade(_ day: RGB, _ sunset: RGB, _ night: RGB) -> Color {
        let turn = 0.55
        if progress < turn { return day.mixed(with: sunset, progress / turn).color }
        return sunset.mixed(with: night, (progress - turn) / (1 - turn)).color
    }

    /// 0 until `from`, 1 after `to`, and a straight line in between.
    private func ramp(_ from: Double, _ to: Double) -> Double {
        min(1, max(0, (progress - from) / (to - from)))
    }

    func draw(in context: GraphicsContext) {
        drawSky(context)
        drawStars(context)
        drawSun(context)
        drawClouds(context)
        if showsMovement {
            drawShootingStar(context)
            drawBirds(context)
        }
        drawHills(context)
    }

    private func drawSky(_ context: GraphicsContext) {
        let top = shade(RGB(0.36, 0.66, 0.90), RGB(0.36, 0.25, 0.50), RGB(0.04, 0.06, 0.17))
        let bottom = shade(RGB(0.80, 0.92, 0.97), RGB(0.99, 0.62, 0.38), RGB(0.17, 0.22, 0.42))
        context.fill(
            Path(CGRect(x: 0, y: 0, width: w, height: h)),
            with: .linearGradient(Gradient(colors: [top, bottom]),
                                  startPoint: .zero, endPoint: CGPoint(x: 0, y: h * 0.8)))
    }

    private func drawStars(_ context: GraphicsContext) {
        let brightness = ramp(0.65, 0.9)
        guard brightness > 0 else { return }
        for index in 0..<40 {
            let i = Double(index)
            // Multiples of irrational numbers scatter the stars the same way every time.
            let x = (i * 0.618034).truncatingRemainder(dividingBy: 1) * w
            let y = (i * 0.414214).truncatingRemainder(dividingBy: 1) * h * 0.6
            let radius = index % 5 == 0 ? 1.3 : 0.8
            let twinkle = 0.7 + 0.3 * sin(time * 3 + i)
            context.fill(circle(x, y, radius), with: .color(Color.white.opacity(brightness * twinkle)))
        }
    }

    private func drawSun(_ context: GraphicsContext) {
        let x = w * (0.28 + 0.4 * progress)
        let y = h * (0.2 + 0.85 * progress)
        let color = RGB(1.0, 0.90, 0.55).mixed(with: RGB(1.0, 0.50, 0.30), ramp(0.1, 0.6)).color
        let glow = Gradient(colors: [color.opacity(0.55 * (1 - ramp(0.6, 0.9))), color.opacity(0)])
        context.fill(circle(x, y, 75),
                     with: .radialGradient(glow, center: CGPoint(x: x, y: y),
                                           startRadius: 12, endRadius: 75))
        context.fill(circle(x, y, 18), with: .color(color))
    }

    private func drawClouds(_ context: GraphicsContext) {
        drawCloud(context, startX: 0.55, y: 0.20, scale: 1.0)
        drawCloud(context, startX: 0.08, y: 0.40, scale: 0.7)
        drawCloud(context, startX: 0.80, y: 0.42, scale: 0.6)
    }

    private func drawCloud(_ context: GraphicsContext, startX: Double, y: Double, scale: Double) {
        let x = w * startX + time * 3 * scale
        let top = h * y
        // One path, so the overlapping puffs don't show through each other.
        var cloud = Path()
        cloud.addRoundedRect(in: CGRect(x: x, y: top, width: 64 * scale, height: 14 * scale),
                             cornerSize: CGSize(width: 7 * scale, height: 7 * scale))
        cloud.addEllipse(in: CGRect(x: x + 10 * scale, y: top - 9 * scale,
                                    width: 24 * scale, height: 22 * scale))
        cloud.addEllipse(in: CGRect(x: x + 27 * scale, y: top - 14 * scale,
                                    width: 28 * scale, height: 27 * scale))
        context.fill(cloud, with: .color(Color.white.opacity(0.7 * (1 - ramp(0.3, 0.75)))))
    }

    private func drawShootingStar(_ context: GraphicsContext) {
        let travel = ramp(0.86, 0.91)
        guard travel > 0, travel < 1 else { return }
        let x = w * (0.30 + 0.35 * travel)
        let y = h * (0.10 + 0.22 * travel)
        let head = CGPoint(x: x, y: y)
        let tail = CGPoint(x: x - 42, y: y - 10.5)
        var streak = Path()
        streak.move(to: tail)
        streak.addLine(to: head)
        let fade = Gradient(colors: [Color.white.opacity(0), Color.white.opacity(sin(travel * Double.pi))])
        context.stroke(streak, with: .linearGradient(fade, startPoint: tail, endPoint: head),
                       style: StrokeStyle(lineWidth: 2, lineCap: .round))
    }

    private func drawBirds(_ context: GraphicsContext) {
        drawBird(context, lag: 0, y: 0.34, span: 9)
        drawBird(context, lag: 22, y: 0.42, span: 7.5)
        drawBird(context, lag: 30, y: 0.28, span: 7)
    }

    private func drawBird(_ context: GraphicsContext, lag: Double, y: Double, span: Double) {
        let x = time * 32 - 10 - lag
        let bodyY = h * y + 4 * sin(time * 0.9 + lag)
        let wingY = bodyY - span * 0.55 * sin(time * 8 + lag)
        let bendY = (wingY + bodyY) / 2 - 4
        var bird = Path()
        bird.move(to: CGPoint(x: x - span, y: wingY))
        bird.addQuadCurve(to: CGPoint(x: x, y: bodyY), control: CGPoint(x: x - span * 0.45, y: bendY))
        bird.addQuadCurve(to: CGPoint(x: x + span, y: wingY), control: CGPoint(x: x + span * 0.45, y: bendY))
        let color = Color(red: 0.12, green: 0.12, blue: 0.22).opacity(0.85 * (1 - ramp(0.6, 0.75)))
        context.stroke(bird, with: .color(color),
                       style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
    }

    private func drawHills(_ context: GraphicsContext) {
        // Nearer hills drift faster, which gives the scene its depth.
        fillHill(context, base: 0.68, height: 13, length: 62, phase: 0.4, speed: 2,
                 color: shade(RGB(0.55, 0.74, 0.76), RGB(0.62, 0.38, 0.48), RGB(0.13, 0.17, 0.33)))
        fillHill(context, base: 0.79, height: 11, length: 48, phase: 2.1, speed: 5,
                 color: shade(RGB(0.35, 0.60, 0.55), RGB(0.40, 0.24, 0.38), RGB(0.08, 0.11, 0.23)))
        fillHill(context, base: 0.91, height: 8, length: 38, phase: 4.0, speed: 10,
                 color: shade(RGB(0.18, 0.42, 0.38), RGB(0.20, 0.13, 0.25), RGB(0.04, 0.05, 0.12)))
    }

    private func fillHill(_ context: GraphicsContext, base: Double, height: Double, length: Double,
                          phase: Double, speed: Double, color: Color) {
        var hill = Path()
        hill.move(to: CGPoint(x: 0, y: h))
        for step in 0...100 {
            let x = w * Double(step) / 100
            let u = (x + time * speed) / length + phase
            let wave = 0.65 * sin(u) + 0.35 * sin(u * 2.3 + phase)
            hill.addLine(to: CGPoint(x: x, y: h * base - height * wave))
        }
        hill.addLine(to: CGPoint(x: w, y: h))
        hill.closeSubpath()
        context.fill(hill, with: .color(color))
    }

    private func circle(_ x: Double, _ y: Double, _ radius: Double) -> Path {
        Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
    }
}
