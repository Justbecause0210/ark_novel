import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var sidebarChannel: FlutterMethodChannel?
  private var readingMinWidth: CGFloat?
  private var addedWidth: CGFloat = 0

  private func resizeSidebar(_ open: Bool) -> CGFloat {
    if open {
      if addedWidth > 0 { return addedWidth }
      guard !styleMask.contains(.fullScreen), let area = screen?.visibleFrame else { return 0 }
      // Only use space to the left. The right edge anchors the text on screen.
      let width = min(340, floor(frame.minX - area.minX))
      guard width >= 220 else { return 0 }
      let previous = frame
      var next = previous
      next.origin.x -= width
      next.size.width += width
      setFrame(next, display: true)
      guard abs(frame.maxX - previous.maxX) < 0.5 else {
        setFrame(previous, display: true)
        return 0
      }
      addedWidth = frame.width - previous.width
      readingMinWidth = contentMinSize.width
      contentMinSize.width += addedWidth
    } else if addedWidth > 0 {
      var next = frame
      next.origin.x += addedWidth
      next.size.width -= addedWidth
      if let minimum = readingMinWidth { contentMinSize.width = minimum }
      addedWidth = 0
      readingMinWidth = nil
      setFrame(next, display: true)
    }
    return addedWidth
  }

  @objc private func restoreReadingWindow(_ notification: Notification) {
    guard addedWidth > 0 else { return }
    _ = resizeSidebar(false)
    sidebarChannel?.invokeMethod("closed", arguments: nil)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.isMovableByWindowBackground = true
    self.styleMask.insert(.fullSizeContentView)
    self.setFrame(windowFrame, display: true)
    self.contentMinSize = NSSize(width: 480, height: 600)
    self.setFrameAutosaveName("Main") // 记住窗口大小和位置

    let channel = FlutterMethodChannel(name: "ark/reader_sidebar", binaryMessenger: flutterViewController.engine.binaryMessenger)
    sidebarChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "resize", let args = call.arguments as? [String: Bool], let open = args["open"], let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(Double(self.resizeSidebar(open)))
    }
    for event in [NSWindow.willEnterFullScreenNotification, NSWindow.willCloseNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(restoreReadingWindow(_:)), name: event, object: self)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(restoreReadingWindow(_:)), name: NSApplication.willTerminateNotification, object: nil)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
