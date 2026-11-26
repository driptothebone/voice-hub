import AppKit
import SwiftUI
import TicToolsTheme

// Synthetic state; no engines, persistence, system clipboard or installed app.
enum STTState { case idle, recording, transcribing }
enum PlaybackState { case idle, generating, playing, paused }
enum TTSEngine: String { case kokoro, piper }
enum JobState { case queued, transcribing, ready, delivered, failed, cancelled
 var isActive: Bool { self == .queued || self == .transcribing }
}
struct DictationJob: Identifiable { let id = UUID(); var state: JobState; var displayTarget = "Fixture Editor"; var needsManualInsert = false; var error: String?; var transcript: String? }
struct TranscriptEntry: Identifiable {
 let id = UUID(); let date = Date(); var text = "Synthetic fixture transcript"; var preview: String { text }
 func caption(time: String) -> String { time }
}
final class VoiceAppState: ObservableObject {
 @Published var dashboardShowsSettings = false
 @Published var sttState: STTState = .idle
 @Published var dictationJobs: [DictationJob] = []
 @Published var recentTranscripts = [TranscriptEntry()]
 @Published var ttsText = ""
 @Published var whisperLoaded = true
 var whisperModelInstalled = true; var kokoroLoaded = true; var piperLoaded = true; var piperAvailable = true
 var whisperStatusSubtitle = "large-v3 · Ready"; @Published var sttNotice = ""; var ttsNotice = ""
 var readAloudBlock: FixtureReadAloudBlock? = nil
 var selectionCapturePermission: FixtureCapturePermission? = nil
 var transcriptionCopied = false; @Published var canCopyLastTranscription = true
 var ttsEngine: TTSEngine = .kokoro; var playbackState: PlaybackState = .idle; var micLevel: Float = 0
 var activeJobCount: Int { dictationJobs.count }
 var serverRoute: FixtureRoute = .notSelected
 var toggles = 0; var inserts = 0; var retries = 0; var lastCopies = 0; var copies: [String] = []
 func toggleDictation() { toggles += 1 }
 func cancelSTT() {}; func copyLastTranscription() { lastCopies += 1 }; func copyTranscript(_ entry: TranscriptEntry) { copies.append(entry.text) }
 func insertNow(_ id: UUID) { inserts += 1 }; func retryJob(_ id: UUID) { retries += 1 }; func cancelJob(_ id: UUID) {}; func canRetryJob(_ id: UUID) -> Bool { true }
 enum Page { case models }
 func openDashboard(settings: Bool = false, page: Page? = nil) {}
 func setRetroMeterVisible(_ visible: Bool, surface: String) {}
 func speakSelectedText() {}; func pauseResume() {}; func stopSpeech() {}
}
// Presentation only: never route or probe a server from this fixture.
enum FixtureRoute { case notSelected }
enum FixtureReadAloudBlock { case engineOff, serverUnavailable }
struct FixtureCapturePermission { let settingsURL: URL; let settingsButtonTitle: String }
enum ServerEntryGates {
 static func readAloudUnavailableNotice(engine: TTSEngine) -> String { "Unavailable (fixture)" }
}
enum ServerSpeechLine {
 case server, thisMacBackup, offline
 var title: String { "Speech (fixture)" }
}
final class ServerSpeechStatusModel: ObservableObject {
 static let shared = ServerSpeechStatusModel()
 let line: ServerSpeechLine? = nil
 let showsBackupUse = false
 let backupUse = (text: "", count: 0)
 func refresh(localAvailable: Bool, checkServer: Bool = true) {}
}
struct SettingsPaneModel { func prefetch() {} }
struct SettingsSection: View { var pane: SettingsPaneModel; var previewVersion: String?; var body: some View { EmptyView() } }
enum MacroAction { case toggleDictation, readSelection, pauseResume, stopSpeech }
enum ModelCatalog { static func kokoroAvailable() -> Bool { true } }
func L(_ value: String) -> String { value }
enum MenuBarIcon {
 static let height = 18
 enum Treatment { case coloured }
 static func headerSprite() -> Int { 0 }
 static func image(_ sprite: Int, treatment: Treatment) -> NSImage { NSImage(size: NSSize(width: 18, height: 18)) }
}
enum VoiceAppDelegate { static func drawLogo() -> NSImage { NSImage(size: NSSize(width: 18, height: 18)) } }
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
 let themeName: String
 init(_ theme: VisualTheme) { themeName = theme.rawValue; super.init(suiteName: nil)! }
 override func object(forKey key: String) -> Any? {
  if key == VisualTheme.defaultsKey { return themeName }
  if key == ThemePreferences.sweepDefaultsKey { return false }
  return nil
 }
 override func set(_ value: Any?, forKey key: String) { fatalError("Preference writes forbidden") }
}
// Mechanically injected noninteractive coordinate markers; never press actions.
final class MarkerView: NSView {
 let id: String
 init(_ id: String) { self.id = id; super.init(frame: .zero) }
 required init?(coder: NSCoder) { fatalError() }
 override func hitTest(_ point: NSPoint) -> NSView? { nil }
 override func viewDidMoveToWindow() {
  super.viewDidMoveToWindow()
  if let window {
   if Markers.hideFixtureWindows { window.alphaValue = 0 }
   Markers.views[id] = self
  }
 }
}
enum Markers {
 static var hideFixtureWindows = false
 static var views: [String: MarkerView] = [:]; static var recentActions = 0
 static var recentToggle: (() -> Void)?; static var recentOpen = false
 static func chevron(_ open: Bool, visible: Bool) -> String {
  // Observe the value already read by the production label, not parent state.
  if visible { recentOpen = open }
  return open ? "chevron.up" : "chevron.down"
 }
}
struct ProbeMarker: NSViewRepresentable {
 let id: String
 func makeNSView(context: Context) -> MarkerView { MarkerView(id) }
 func updateNSView(_ view: MarkerView, context: Context) {}
}
extension View {
 func probeTarget(_ id: String, enabled: Bool = true) -> some View {
  background { if enabled { ProbeMarker(id: id).allowsHitTesting(false).accessibilityHidden(true) } }
 }
}
func pump(_ duration: TimeInterval = 0.08) {
 let end = Date().addingTimeInterval(duration)
 repeat {
  while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
   NSApp.sendEvent(event)
  }
  RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.005)))
 } while Date() < end
}
func frame(_ id: String, _ window: NSWindow) -> NSRect? {
 guard let view = Markers.views[id], view.window === window else { return nil }
 return view.convert(view.bounds, to: nil)
}
func mouse(_ point: NSPoint, _ window: NSWindow) {
 if !CommandLine.arguments.contains("--process-events") {
  for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
   let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
   NSApp.postEvent(event, atStart: false)
   // Post one complete click before advancing SwiftUI's render loop. Native
   // menus use their separate eventTracking-mode driver below.
  }
  pump(0.45)
  return
 }
 let screenPoint = window.convertPoint(toScreen: point)
 let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
 let cgPoint = CGPoint(x: screenPoint.x, y: screenTop - screenPoint.y)
 // Route only to this fixture's PID/window. No global event tap, cursor warp,
 // activation, or input into a real browser/editor is used.
 for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
  guard let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: cgPoint, mouseButton: .left) else { return }
  event.setIntegerValueField(.mouseEventClickState, value: 1)
  event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
  event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
  event.postToPid(ProcessInfo.processInfo.processIdentifier)
  pump(0.08)
 }
 pump(0.45)
}
func key(_ code: UInt16, _ chars: String, _ window: NSWindow, post: Bool = false) {
 for kind in [NSEvent.EventType.keyDown, .keyUp] {
  let e = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
  if post { NSApp.postEvent(e, atStart: false) } else { NSApp.sendEvent(e) }
 }
}
// Native tracking runs a nested eventTracking loop. Timers must live in that
// mode; DispatchQueue callbacks alone cannot reliably release a tracking click.
// Never invoke menu actions directly: pointer/keyboard events must reach AppKit.
final class NativeRecentDriver {
 var began = false; var ended = false; var watchdog = false
 var detail = ""; var menu: NSMenu?
 private var observers: [NSObjectProtocol] = []; private var timers: [Timer] = []
 func later(_ delay: TimeInterval, _ action: @escaping () -> Void) {
  let timer = Timer(timeInterval: delay, repeats: false) { _ in action() }
  timers.append(timer)
  RunLoop.main.add(timer, forMode: .eventTracking)
  RunLoop.main.add(timer, forMode: .default)
 }
 func postMouse(_ type: NSEvent.EventType, _ point: NSPoint, _ window: NSWindow) {
  if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) { NSApp.postEvent(event, atStart: false) }
 }
 func run(_ action: String, anchor: NSRect, window: NSWindow) {
  let center = NSPoint(x: anchor.midX, y: anchor.midY)
  observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [self] note in
   guard let tracked = note.object as? NSMenu else { return }
   menu = tracked; began = true
   detail = "items=\(tracked.items.count), active=\(NSApp.isActive), key=\(window.isKeyWindow)"
   later(0.3) { [self] in
    switch action {
    case "pointer":
     let children = tracked.accessibilityChildren() ?? []
     let rows = children.compactMap { $0 as? NSAccessibilityProtocol }
     guard let rect = rows.first?.accessibilityFrame(), !rect.isEmpty,
           let menuWindow = NSApp.windows.first(where: { $0.isVisible && $0 !== window && $0.frame.intersects(rect) && String(describing: type(of: $0)).contains("Menu") }) else {
      detail += "; BLOCKED: native row geometry/window unavailable"
      tracked.cancelTracking(); return
     }
     detail += "; row=\(NSStringFromRect(rect)), window=\(String(describing: type(of: menuWindow)))"
     let point = menuWindow.convertPoint(fromScreen: NSPoint(x: rect.midX, y: rect.midY))
     postMouse(.mouseMoved, point, menuWindow)
     later(0.1) { self.postMouse(.leftMouseDown, point, menuWindow) }
     later(0.2) { self.postMouse(.leftMouseUp, point, menuWindow) }
    case "keyboard":
     key(125, "\u{f701}", window, post: true)
     later(0.15) { key(36, "\r", window, post: true) }
    case "outside":
     postMouse(.leftMouseDown, NSPoint(x: 20, y: 20), window)
     later(0.1) { self.postMouse(.leftMouseUp, NSPoint(x: 20, y: 20), window) }
    default: key(53, "\u{1b}", window, post: true)
    }
   }
  })
  observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [self] note in
   detail += "; endNotificationReceived=true"
   if let tracked = note.object as? NSMenu, tracked === menu { ended = true }
  })
  later(1.5) { [self] in
   if began && !ended { watchdog = true; detail += "; BLOCKED: tracking watchdog"; menu?.cancelTracking() }
  }
  // Queue the release before dispatching down: opening can synchronously track.
  later(0.12) { self.postMouse(.leftMouseUp, center, window) }
  postMouse(.leftMouseDown, center, window)
  pump(1.8)
  timers.forEach { $0.invalidate() }; observers.forEach { NotificationCenter.default.removeObserver($0) }
  timers.removeAll(); observers.removeAll()
 }
}
@main struct Probe {
 @MainActor static func main() {
  if CommandLine.arguments.contains("--process-events") && !CGPreflightPostEventAccess() {
   print("BLOCKED: process-targeted mouse permission unavailable; no input attempted")
   exit(4)
  }
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.accessory)
  let previous = NSWorkspace.shared.frontmostApplication
  DispatchQueue.main.async {
   runFixture()
   if CommandLine.arguments.contains("--foreground") {
    previous?.activate(options: []); pump(0.25)
    print("RESTORE previousFrontmost=\(NSWorkspace.shared.frontmostApplication?.processIdentifier == previous?.processIdentifier)")
   }
   // NSApp.stop alone does not wake an idle event loop after fixture completion.
   exit(0)
  }
  NSApp.run()
  print("EXIT normal pid=\(ProcessInfo.processInfo.processIdentifier)")
 }
 @MainActor static func runFixture() {
  pump(0.2)
  let out = URL(fileURLWithPath: CommandLine.arguments[1]); try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
  let language = CommandLine.arguments[2]
  _ = TicToolsPixelFont.register(at: URL(fileURLWithPath: CommandLine.arguments[3]))
  var records: [[String: Any]] = []; var checks: [[String: Any]] = []
  let recentOnly = CommandLine.arguments.contains("--recent-only")
  Markers.hideFixtureWindows = recentOnly && !CommandLine.arguments.contains("--foreground")
  for theme in (recentOnly ? [VisualTheme.retro] : [VisualTheme.standard, .retro]) {
   Markers.views = [:]
   let state = VoiceAppState()
   if recentOnly { state.recentTranscripts = (0..<7).map { _ in TranscriptEntry() } }
   let root = VoicePopover().environmentObject(state).defaultAppStorage(MemoryDefaults(theme)).environment(\.locale, Locale(identifier: language)).environment(\.consoleBlinkFrozen, true)
   let host = NSHostingController(rootView: root); host.sizingOptions = [.preferredContentSize]
   let owner = NSWindow(contentRect: NSRect(x: 100, y: 650, width: 740, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
   owner.title = "Inert Voice Hub fixture anchor"
   if Markers.hideFixtureWindows { owner.alphaValue = 0 }
   let anchor = NSView(frame: NSRect(x: 350, y: 15, width: 30, height: 30)); owner.contentView!.addSubview(anchor)
   let popover = NSPopover()
   let usesPopover = CommandLine.arguments.contains("--host-popover")
   let window: NSWindow
   if usesPopover {
    popover.contentSize = NSSize(width: 660, height: 420)
    popover.behavior = .transient; popover.animates = true; popover.contentViewController = host
    owner.makeKeyAndOrderFront(nil)
    popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    if CommandLine.arguments.contains("--foreground") { NSApp.activate(ignoringOtherApps: true) }
    DispatchQueue.main.async { popover.contentViewController?.view.window?.makeKey() }
    pump(0.4)
    guard let shownWindow = host.view.window else { fatalError("NSPopover did not present") }
    window = shownWindow
   } else {
    window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 660, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "Synthetic Voice Hub regression fixture"; window.contentViewController = host
    if Markers.hideFixtureWindows { window.alphaValue = 0 }
    window.makeKeyAndOrderFront(nil)
    if CommandLine.arguments.contains("--foreground") { NSApp.activate(ignoringOtherApps: true) }
    pump(0.3)
   }
   var idle: CGFloat = 0
   func check(_ name: String, _ ok: Bool, _ detail: String = "") { checks.append(["theme": theme.rawValue, "language": language, "check": name, "pass": ok, "detail": detail]) }
   func click(_ id: String, _ name: String, expect: () -> Bool) {
    guard let f = frame(id, window), !f.isEmpty else { check(name, false, "BLOCKED: coordinate marker unavailable: "+id); return }
    guard window.contentView!.frame.contains(f) else { check(name, false, "Control outside viewport: "+NSStringFromRect(f)); return }
    if id.contains("recent") { print("TRACE click \(name) frame=\(NSStringFromRect(f)) content=\(NSStringFromRect(window.contentView!.frame)) copies=\(state.copies.count)") }
    mouse(NSPoint(x: f.midX, y: f.midY), window)
    if id.contains("recent") {
     let panel = frame("recent-row", window).map(NSStringFromRect) ?? "none"
     print("TRACE after \(name) copies=\(state.copies.count) panel=\(panel)")
    }
    check(name, expect())
   }
   func screenshot(_ scenario: String) {
    if let bitmap = host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds) { host.view.cacheDisplay(in: host.view.bounds, to: bitmap); try! bitmap.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(theme.rawValue)-\(language)-\(scenario).png")) }
   }
   if recentOnly {
    if CommandLine.arguments.contains("--direct-recent-actions") {
     func bitmap() -> NSBitmapImageRep {
      host.view.layoutSubtreeIfNeeded()
      let image = host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds)!
      host.view.cacheDisplay(in: host.view.bounds, to: image)
      return image
     }
     func attachedRow() -> NSRect? {
      guard let row = Markers.views["recent-row"], row.window === window,
            !row.isHiddenOrHasHiddenAncestor, !row.visibleRect.isEmpty,
            row.isDescendant(of: host.view) else { return nil }
      return row.convert(row.bounds, to: host.view)
     }
     let closedSize = host.view.bounds.size
     for cycle in 0..<3 {
      let closed = bitmap()
      let before = Markers.recentActions
      Markers.recentToggle?(); pump(0.3)
      let opened = bitmap()
      let row = attachedRow()
      var changed = 0
      if let row {
       let sx = CGFloat(opened.pixelsWide) / host.view.bounds.width
       let sy = CGFloat(opened.pixelsHigh) / host.view.bounds.height
       // Bitmap rows run top-down; convert from the NSView's orientation.
       let top = host.view.isFlipped ? row.minY : host.view.bounds.height - row.maxY
       let x0 = max(0, Int(row.minX * sx)), x1 = min(opened.pixelsWide, Int(row.maxX * sx))
       let y0 = max(0, Int(top * sy)), y1 = min(opened.pixelsHigh, Int((top + row.height) * sy))
       if x1 > x0 && y1 > y0 {
        for y in y0..<y1 { for x in x0..<x1 {
         if opened.colorAt(x: x, y: y) != closed.colorAt(x: x, y: y) { changed += 1 }
        } }
       }
      }
      let detail = "open=\(Markers.recentOpen), attachedRow=\(row.map(NSStringFromRect) ?? "none"), changedRowPixels=\(changed), active=\(NSApp.isActive), key=\(window.isKeyWindow)"
      print("RENDER cycle=\(cycle) \(detail)")
      check("direct-toggle-once-\(cycle)", Markers.recentActions == before + 1)
      check("direct-open-chevron-\(cycle)", Markers.recentOpen, detail)
      check("direct-visible-row-\(cycle)", row != nil && changed > 100, detail)
      check("direct-compact-size-\(cycle)", host.view.bounds.size == closedSize,
            "closed=\(closedSize), open=\(host.view.bounds.size)")
      screenshot("direct-open-\(cycle)")
      Markers.recentToggle?(); pump(0.3)
      check("direct-close-\(cycle)", !Markers.recentOpen && attachedRow() == nil)
     }
     if usesPopover { popover.close(); pump(0.1); popover.contentViewController = nil }
     else { window.orderOut(nil); window.contentViewController = nil }
     owner.orderOut(nil)
     continue
    }
    for cycle in 0..<3 {
     let before = Markers.recentActions
     click("recent-retro", "recent-action-once-\(cycle)") { Markers.recentActions == before + 1 }
     let row = Markers.views["recent-row"]
     check("recent-first-click-visible-\(cycle)", Markers.recentOpen && row?.window === window && row?.isDescendant(of: host.view) == true && row?.isHiddenOrHasHiddenAncestor == false)
     screenshot("recent-first-click-\(cycle)")
     mouse(NSPoint(x: 20, y: 20), window)
     check("recent-outside-closes-\(cycle)", !Markers.recentOpen)
    }
    if usesPopover { popover.close(); pump(0.1); popover.contentViewController = nil }
    else { window.orderOut(nil); window.contentViewController = nil }
    owner.orderOut(nil)
    continue
   }
   check("presented-active-key", NSApp.isActive && window.isKeyWindow && (!usesPopover || popover.isShown))
   exerciseRecent() // Recent is the first interaction after presentation.
   for scenario in ["idle", "queued", "transcribing", "recording", "failed", "held-long-text", "idle-again"] {
    state.sttState = .idle
    state.sttNotice = ["failed", "held-long-text"].contains(scenario) ? "Synthetic recovery notice: the recording and transcript are kept, retry or insert when ready." : ""
    switch scenario {
    case "idle", "idle-again": state.dictationJobs = []
    case "recording": state.dictationJobs = []; state.sttState = .recording
    case "queued": state.dictationJobs = [DictationJob(state: .queued)]; state.sttState = .transcribing
    case "transcribing": state.dictationJobs = [DictationJob(state: .transcribing)]; state.sttState = .transcribing
    case "failed": state.dictationJobs = [DictationJob(state: .failed, error: "Synthetic failed job")]
    default: state.dictationJobs = [DictationJob(state: .ready, needsManualInsert: true, error: "Synthetic held transcript", transcript: String(repeating: "Synthetic text for bounded scrolling. ", count: 80))]
    }
    for _ in 0..<4 { pump(0.1); if !usesPopover { window.setContentSize(host.view.fittingSize) }; host.view.layoutSubtreeIfNeeded() }
    let size = host.view.bounds.size; if scenario == "idle" { idle = size.height }
    check("constant-size-"+scenario, abs(size.height-idle) < 1, "height=\(size.height), idle=\(idle)")
    let ids = ["primary", "copy", theme == .retro ? "recent-retro" : "recent-native"]
    var frames: [String: String] = [:]
    for id in ids {
     let f = frame(id, window); frames[id] = f.map(NSStringFromRect) ?? "missing"
     check("visible-"+id+"-"+scenario, f.map { !$0.isEmpty && window.contentView!.frame.contains($0) } ?? false, frames[id]!)
    }
    records.append(["theme": theme.rawValue, "language": language, "scenario": scenario, "width": size.width, "height": size.height, "frames": frames, "appActive": NSApp.isActive, "windowKey": window.isKeyWindow, "host": usesPopover ? "NSPopover" : "NSWindow", "popoverShown": popover.isShown])
    let n = state.toggles; click("primary", "primary-first-"+scenario) { state.toggles == n+1 }
    let c = state.lastCopies; click("copy", "copy-first-"+scenario) { state.lastCopies == c+1 }
    if scenario == "failed" { click("retry", "retry-once") { state.retries == 1 } }
    if scenario == "held-long-text" { click("insert", "insert-once") { state.inserts == 1 } }
    screenshot(scenario)
   }
   func exerciseRecent() {
   if theme == .retro {
    let recentBefore = Markers.recentActions
    click("recent-retro", "closed-recent-action-once") { Markers.recentActions == recentBefore+1 }
    check("closed-recent-first-click-panel", frame("recent-row", window) != nil,
          "Mouse action count delta=\(Markers.recentActions-recentBefore); panel marker absent if false")
    screenshot("recent-first-click")
    click("recent-row", "recent-select-copies-once") { state.copies.count == 1 }
    click("recent-retro", "recent-reopens") { frame("recent-row", window) != nil }
    mouse(NSPoint(x: 20, y: 20), window)
    check("outside-recent-dismiss", frame("recent-row", window) == nil)
    click("recent-retro", "recent-keyboard-open") { frame("recent-row", window) != nil }
    key(125, "\u{f701}", window); key(36, "\r", window); pump()
    check("recent-keyboard-select-once", state.copies.count == 2)
    click("recent-retro", "recent-escape-open") { frame("recent-row", window) != nil }
    key(53, "\u{1b}", window); pump(); check("recent-keyboard-escape", frame("recent-row", window) == nil)
   } else {
    for action in ["pointer", "outside", "keyboard", "escape"] {
     let before = state.copies.count
     let driver = NativeRecentDriver()
     if let rect = frame("recent-native", window) { driver.run(action, anchor: rect, window: window) }
     check("native-recent-"+action+"-opens", driver.began, driver.detail)
     check("native-recent-"+action+"-ends", driver.ended && !driver.watchdog, driver.detail)
     check("native-recent-"+action+"-selection", driver.began && driver.ended && !driver.watchdog && state.copies.count == before + (["pointer", "keyboard"].contains(action) ? 1 : 0), driver.detail + "; copiesBefore=\(before), copiesAfter=\(state.copies.count)")
    }
   }
   }
   state.whisperLoaded = false; pump()
   let n = state.toggles; click("primary", "disabled-primary") { state.toggles == n }
   state.sttState = .recording; pump()
   let stopCount = state.toggles; click("primary", "disabled-stop") { state.toggles == stopCount }
   state.canCopyLastTranscription = false; pump()
   let copyCount = state.lastCopies; click("copy", "disabled-copy") { state.lastCopies == copyCount }
   state.recentTranscripts = []; pump()
   if theme == .retro {
    let actions = Markers.recentActions
    click("recent-retro", "disabled-recent") { Markers.recentActions == actions && frame("recent-row", window) == nil }
   } else {
    let driver = NativeRecentDriver()
    let rect = frame("recent-native", window)
    if let rect { driver.run("escape", anchor: rect, window: window) }
    check("disabled-recent", rect != nil && !driver.began, driver.detail)
   }
   state.whisperLoaded = true; pump(); window.resignKey(); pump()
   let n2 = state.toggles; click("primary", "unkeyed-window-primary-first") { state.toggles == n2+1 }
   if usesPopover { popover.close(); pump(0.4); popover.contentViewController = nil }
   else { window.orderOut(nil); window.contentViewController = nil }
   owner.orderOut(nil)
  }
  try! JSONSerialization.data(withJSONObject: ["records": records, "checks": checks], options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("results-\(language).json"))
  print("\(checks.filter { $0["pass"] as? Bool == true }.count)/\(checks.count) checks passed")
 }
}
