import AppKit
import Foundation

@main
enum OpenCodeBillingWidgetMain {
  static let usage = """
  OpenCode Billing Widget — today's ArvanCloud AIaaS spend in the macOS menu bar.

  Usage:
    OpenCodeBillingWidget            run the menu bar app
    OpenCodeBillingWidget --snapshot print one billing snapshot and exit
    OpenCodeBillingWidget --preview  open the dropdown after the first refresh
    OpenCodeBillingWidget --help     show this help

  Options (with --snapshot or --render-preview):
    --from YYYY-MM-DD  first day of the spend range (default: today)
    --to YYYY-MM-DD    last day of the spend range (default: today)
  """

  /// Parses `--from` / `--to` (Tehran calendar days) for CLI diagnostics.
  private static func rangeArgument(_ arguments: [String]) -> SpendRange? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = Billing.defaultTimeZone
    formatter.dateFormat = "yyyy-MM-dd"
    func day(_ flag: String) -> Date? {
      guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count,
            let date = formatter.date(from: arguments[index + 1]) else { return nil }
      return date
    }
    let from = day("--from")
    let to = day("--to")
    guard from != nil || to != nil else { return nil }
    let calendar = Billing.calendar()
    let start = from ?? to!
    let end = to ?? from!
    return SpendRange(fromDay: calendar.startOfDay(for: start), toDay: calendar.startOfDay(for: end))
  }

  static func main() {
    let arguments = CommandLine.arguments
    if arguments.contains("--help") || arguments.contains("-h") {
      print(usage)
      exit(0)
    }
    if arguments.contains("--snapshot") {
      exit(runSnapshot())
    }
    if let index = arguments.firstIndex(of: "--render-preview") {
      let path = index + 1 < arguments.count ? arguments[index + 1] : "/tmp/ocbw-preview.png"
      exit(runRenderPreview(path: path))
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
  }

  /// Developer aid: render the dropdown offscreen to a PNG (no screen capture needed).
  @MainActor
  private static func runRenderPreview(path: String) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let semaphore = DispatchSemaphore(value: 0)
    var outcome: RefreshOutcome?
    Task.detached {
      do {
        let config = try Config.load()
        let service = BillingService(config: config)
        outcome = await service.refresh(range: rangeArgument(CommandLine.arguments), now: Date())
      } catch {
        outcome = RefreshOutcome(snapshot: nil, error: error.localizedDescription, nextDelay: 60, failureCount: 1)
      }
      semaphore.signal()
    }
    semaphore.wait()
    guard let outcome else { return 1 }

    let config = try? Config.load()
    let controller = BillingContentViewController()
    controller.configure(domainName: config?.domainName ?? "personal", accessUserName: config?.accessUserName ?? "opencode")
    controller.apply(snapshot: outcome.snapshot, error: outcome.error, nextRefresh: outcome.nextDelay)
    _ = controller.view

    let size = controller.preferredContentSize
    let container = PreviewBackgroundView(frame: NSRect(origin: .zero, size: size))
    controller.view.frame = container.bounds
    controller.view.autoresizingMask = [.width, .height]
    container.addSubview(controller.view)

    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = .windowBackgroundColor
    window.contentView = container
    window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
    window.orderFrontRegardless()
    container.layoutSubtreeIfNeeded()
    container.displayIfNeeded()

    let scale: CGFloat = 2
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: Int(size.width * scale),
      pixelsHigh: Int(size.height * scale),
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ) else { return 1 }
    rep.size = size
    container.cacheDisplay(in: container.bounds, to: rep)
    window.orderOut(nil)
    guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
    do {
      try png.write(to: URL(fileURLWithPath: path))
    } catch {
      return 1
    }
    print("rendered \(Int(size.width))x\(Int(size.height)) preview to \(path)")
    return 0
  }

  /// Runs one refresh synchronously for diagnostics and prints a readable dump.
  private static func runSnapshot() -> Int32 {
    let semaphore = DispatchSemaphore(value: 0)
    var output = ""
    var exitCode: Int32 = 1
    Task {
      do {
        let config = try Config.load()
        let service = BillingService(config: config)
        let outcome = await service.refresh(range: rangeArgument(CommandLine.arguments), now: Date())
        output = BillingService.diagnosticText(for: outcome)
        exitCode = outcome.error == nil ? 0 : 1
      } catch {
        output = "error: \(error.localizedDescription)"
        exitCode = 1
      }
      semaphore.signal()
    }
    semaphore.wait()
    print(output)
    return exitCode
  }
}

/// Opaque backdrop for the offscreen preview renderer in `--render-preview`.
@MainActor
private final class PreviewBackgroundView: NSView {
  override func draw(_ dirtyRect: NSRect) {
    NSColor.windowBackgroundColor.setFill()
    dirtyRect.fill()
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private let menuBar = MenuBar()
  private let popover = BillingPopover()
  private let previewMode = CommandLine.arguments.contains("--preview")
  private var service: BillingService?
  private var configError: String?
  private var refreshTask: Task<Void, Never>?
  private var snapshot: Snapshot?
  private var previewOpened = false
  /// Range picked in the dropdown; nil means "today", re-evaluated on every
  /// refresh so the widget follows the calendar day.
  private var selectedRange: SpendRange?

  func applicationDidFinishLaunching(_ notification: Notification) {
    menuBar.onClick = { [weak self] in self?.togglePopover() }
    popover.onRefresh = { [weak self] in self?.refreshNow() }
    popover.onQuit = { NSApp.terminate(nil) }
    popover.onRangeChange = { [weak self] range in
      self?.selectedRange = range
      self?.refreshNow()
    }

    do {
      let config = try Config.load()
      service = BillingService(config: config)
      popover.configure(domainName: config.domainName, accessUserName: config.accessUserName)
    } catch {
      configError = error.localizedDescription
    }

    menuBar.set(title: "…", tooltip: "OpenCode Billing — loading")
    startLoop()
  }

  func applicationWillTerminate(_ notification: Notification) {
    refreshTask?.cancel()
  }

  private func togglePopover() {
    popover.toggle(relativeTo: menuBar.button)
  }

  private func refreshNow() {
    refreshTask?.cancel()
    startLoop()
  }

  /// Refreshes immediately, then sleeps for the delay returned by the service
  /// (20s normally, exponential backoff after failures).
  private func startLoop() {
    refreshTask?.cancel()
    refreshTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        // Re-read .env on every attempt while unconfigured, so fixing the key
        // does not require restarting the app.
        if self.service == nil {
          do {
            let config = try Config.load()
            self.service = BillingService(config: config)
            self.configError = nil
            self.popover.configure(domainName: config.domainName, accessUserName: config.accessUserName)
          } catch {
            self.configError = error.localizedDescription
          }
        }
        let outcome: RefreshOutcome
        if let service = self.service {
          let now = Date()
          let range = self.selectedRange ?? SpendRange.today(now: now)
          outcome = await service.refresh(range: range, now: now)
        } else {
          outcome = RefreshOutcome(
            snapshot: nil,
            error: self.configError ?? "Not configured.",
            nextDelay: 60,
            failureCount: 1
          )
        }
        if Task.isCancelled { return }
        self.apply(outcome)
        do {
          try await Task.sleep(nanoseconds: UInt64(outcome.nextDelay * 1_000_000_000))
        } catch {
          return
        }
      }
    }
  }

  private func apply(_ outcome: RefreshOutcome) {
    if let snapshot = outcome.snapshot {
      self.snapshot = snapshot
      menuBar.set(title: snapshot.menuBarTitle, tooltip: snapshot.tooltip)
      popover.update(snapshot: snapshot, error: nil, nextRefresh: outcome.nextDelay)
      if previewMode, !previewOpened {
        previewOpened = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
          self?.togglePopover()
        }
      }
    } else {
      let message = outcome.error ?? "Arvan is unavailable."
      if let snapshot {
        menuBar.set(title: snapshot.menuBarTitle, tooltip: snapshot.tooltip + " · update failed: \(message)")
      } else {
        menuBar.set(title: "—", tooltip: "OpenCode Billing — \(message)")
      }
      popover.update(snapshot: snapshot, error: message, nextRefresh: outcome.nextDelay)
    }
  }
}
