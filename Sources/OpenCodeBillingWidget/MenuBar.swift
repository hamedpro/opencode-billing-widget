import AppKit

@MainActor
final class MenuBar: NSObject {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  var onClick: (() -> Void)?

  var button: NSStatusBarButton? { item.button }

  override init() {
    super.init()
    if let button = item.button {
      button.target = self
      button.action = #selector(clicked)
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      button.imagePosition = .noImage
      button.title = "…"
    }
  }

  @objc private func clicked() {
    onClick?()
  }

  func set(title: String, tooltip: String) {
    let attributed = NSAttributedString(
      string: title,
      attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium),
        .foregroundColor: NSColor.labelColor,
      ]
    )
    item.button?.attributedTitle = attributed
    item.button?.toolTip = tooltip
  }
}
