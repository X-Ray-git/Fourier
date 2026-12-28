import Cocoa
import FlutterMacOS

/// Mirror the screen capability used by FlutterViewController on macOS.
/// The app window can be hidden and reopened without recreating its engine.
final class DisplayGamutStream: NSObject, FlutterStreamHandler {
  private weak var window: NSWindow?
  private var sink: FlutterEventSink?

  init(window: NSWindow) {
    self.window = window
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    let center = NotificationCenter.default
    // FlutterEngine rechecks every Flutter view even for another window's
    // screen notification (e.g. an auxiliary window during text input).
    center.addObserver(self, selector: #selector(screenChanged),
                       name: NSWindow.didChangeScreenNotification, object: nil)
    center.addObserver(self, selector: #selector(recheck),
                       name: NSApplication.didChangeScreenParametersNotification, object: nil)
    center.addObserver(self, selector: #selector(recheck),
                       name: NSWindow.didBecomeKeyNotification, object: window)
    center.addObserver(self, selector: #selector(recheck),
                       name: NSWindow.didDeminiaturizeNotification, object: window)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(recheck), name: NSWorkspace.didWakeNotification, object: nil
    )
    // Subscribe before taking the initial reading. The window can still be
    // hidden at startup, before Flutter updates its surface for this screen.
    send(confirmed: false)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    return nil
  }

  @objc private func screenChanged(_ notification: Notification) {
    send(confirmed: true)
  }

  @objc private func recheck(_ notification: Notification) {
    // A topology or wake notification can precede the engine's screen update.
    DispatchQueue.main.async { [weak self] in self?.send(confirmed: false) }
  }

  private func send(confirmed: Bool) {
    // During hot-plug the window can temporarily have no screen. Do not
    // interpret that as a transition to an 8-bit surface.
    guard let sink, let screen = window?.screen else { return }
    sink(["p3": screen.canRepresent(.p3), "confirmed": confirmed])
  }
}
