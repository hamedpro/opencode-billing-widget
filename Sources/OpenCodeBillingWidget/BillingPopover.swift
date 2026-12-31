import AppKit

/// Owns the popover attached to the menu bar item.
@MainActor
final class BillingPopover: NSObject, NSPopoverDelegate {
  private let popover = NSPopover()
  private let content = BillingContentViewController()
  var onRefresh: (() -> Void)?
  var onQuit: (() -> Void)?
  /// Called when the user picks a range; `nil` means "follow today".
  var onRangeChange: ((SpendRange?) -> Void)?

  override init() {
    super.init()
    popover.contentViewController = content
    popover.behavior = .transient
    popover.animates = true
    popover.delegate = self
    content.onRefresh = { [weak self] in self?.onRefresh?() }
    content.onQuit = { [weak self] in self?.onQuit?() }
    content.onRangeChange = { [weak self] range in self?.onRangeChange?(range) }
  }

  func configure(domainName: String, accessUserName: String) {
    content.configure(domainName: domainName, accessUserName: accessUserName)
  }

  func toggle(relativeTo button: NSStatusBarButton?) {
    guard let button else { return }
    if popover.isShown {
      popover.performClose(nil)
    } else {
      content.refreshLayout()
      popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  func close() {
    if popover.isShown { popover.performClose(nil) }
  }

  func update(snapshot: Snapshot?, error: String?, nextRefresh: TimeInterval) {
    content.apply(snapshot: snapshot, error: error, nextRefresh: nextRefresh)
  }
}

// MARK: - Visual helpers

private final class CardView: NSView {
  override var isOpaque: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    let rect = bounds.insetBy(dx: 0.25, dy: 0.25)
    let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
    NSColor.labelColor.withAlphaComponent(0.055).setFill()
    path.fill()
    NSColor.labelColor.withAlphaComponent(0.08).setStroke()
    path.lineWidth = 0.5
    path.stroke()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}

private final class ProgressBar: NSView {
  var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
  var tint: NSColor = .controlAccentColor { didSet { needsDisplay = true } }

  override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 5) }

  override func draw(_ dirtyRect: NSRect) {
    let radius = bounds.height / 2
    NSColor.labelColor.withAlphaComponent(0.1).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    let clamped = min(max(fraction, 0), 1)
    guard clamped > 0 else { return }
    let width = max(bounds.width * clamped, bounds.height)
    tint.setFill()
    NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: radius, yRadius: radius).fill()
  }
}

// MARK: - Content

@MainActor
final class BillingContentViewController: NSViewController {
  private static let width: CGFloat = 360
  /// Longest range the pickers allow, so a stray date cannot trigger hundreds
  /// of monthly requests.
  private static let maxRangeMonths = 60

  var onRefresh: (() -> Void)?
  var onQuit: (() -> Void)?
  /// Called when the user picks a range; `nil` means "follow today".
  var onRangeChange: ((SpendRange?) -> Void)?

  private var snapshot: Snapshot?
  private var errorText: String?
  private var nextRefresh: TimeInterval = BillingService.refreshInterval
  private var domainName = "personal"
  private var accessUserName = "opencode"

  private var headerSubtitle: NSTextField!
  private var fromPicker: NSDatePicker!
  private var toPicker: NSDatePicker!
  private var rangeValue: NSTextField!
  private var rangeTokens: NSTextField!
  private var rangeNote: NSTextField!
  private var budgetLabel: NSTextField!
  private var budgetBar: ProgressBar!
  private var balanceValue: NSTextField!
  private var balanceNote: NSTextField!
  private var breakdownRangeLabel: NSTextField!
  private var breakdownRows: NSStackView!
  private var errorLabel: NSTextField!
  private var footnoteLabel: NSTextField!
  private var updatedLabel: NSTextField!

  private static let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss"
    return formatter
  }()

  // MARK: State updates

  func configure(domainName: String, accessUserName: String) {
    self.domainName = domainName
    self.accessUserName = accessUserName
    if isViewLoaded { render() }
  }

  func apply(snapshot: Snapshot?, error: String?, nextRefresh: TimeInterval) {
    self.snapshot = snapshot
    self.errorText = error
    self.nextRefresh = nextRefresh
    if isViewLoaded { render() }
  }

  func refreshLayout() {
    resize()
  }

  // MARK: View construction

  override func loadView() {
    let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 520))
    root.translatesAutoresizingMaskIntoConstraints = false
    self.view = root

    // Header
    let title = makeLabel("OpenCode · Arvan AIaaS", size: 13, weight: .semibold)
    headerSubtitle = makeLabel("", size: 11, color: .secondaryLabelColor)
    let titleBlock = makeVertical([title, headerSubtitle], spacing: 2)
    titleBlock.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let refreshButton = NSButton(
      image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh now")!,
      target: self,
      action: #selector(refreshTapped)
    )
    refreshButton.isBordered = false
    refreshButton.contentTintColor = .secondaryLabelColor
    refreshButton.toolTip = "Refresh now"
    refreshButton.translatesAutoresizingMaskIntoConstraints = false
    refreshButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
    refreshButton.heightAnchor.constraint(equalToConstant: 22).isActive = true
    let header = makeHorizontal([titleBlock, refreshButton], spacing: 8)

    // Range card
    let rangeHeading = makeLabel("Spend range", size: 12.5, weight: .medium)
    rangeHeading.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let todayButton = NSButton(title: "Today", target: self, action: #selector(todayTapped))
    todayButton.isBordered = false
    todayButton.font = .systemFont(ofSize: 11, weight: .medium)
    todayButton.contentTintColor = .controlAccentColor
    todayButton.toolTip = "Reset the range to today"
    todayButton.setContentHuggingPriority(.required, for: .horizontal)
    todayButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    let rangeHeader = makeHorizontal([rangeHeading, todayButton], spacing: 8)

    let fromLabel = makeLabel("From", size: 11, color: .secondaryLabelColor)
    let toLabel = makeLabel("To", size: 11, color: .secondaryLabelColor)
    fromPicker = makeDatePicker(action: #selector(fromPickerChanged(_:)), label: "From date")
    toPicker = makeDatePicker(action: #selector(toPickerChanged(_:)), label: "To date")
    let pickerRow = makeHorizontal([fromLabel, fromPicker, toLabel, toPicker], spacing: 6)

    rangeValue = makeValueLabel(size: 18)
    rangeValue.alignment = .left
    let rangeUnit = makeLabel("Toman", size: 10.5, color: .secondaryLabelColor)
    let valueRow = makeHorizontal([rangeValue, rangeUnit], spacing: 4)
    rangeTokens = makeLabel("", size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    rangeNote = makeLabel("", size: 10.5, color: .tertiaryLabelColor)

    budgetLabel = makeLabel("", size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    budgetBar = ProgressBar()
    budgetBar.translatesAutoresizingMaskIntoConstraints = false
    budgetBar.heightAnchor.constraint(equalToConstant: 5).isActive = true

    let rangeStack = makeVertical(
      [rangeHeader, pickerRow, valueRow, rangeTokens, rangeNote, budgetLabel, budgetBar],
      spacing: 7
    )
    let rangeCard = makeCard(rangeStack)

    // Balance card
    let balanceTitle = makeLabel("Money left", size: 13, weight: .medium)
    balanceNote = makeLabel("", size: 11, color: .secondaryLabelColor)
    balanceNote.maximumNumberOfLines = 2
    balanceNote.lineBreakMode = .byWordWrapping
    balanceNote.preferredMaxLayoutWidth = 200
    let balanceBlock = makeVertical([balanceTitle, balanceNote], spacing: 2)
    balanceBlock.setContentHuggingPriority(.defaultLow, for: .horizontal)
    balanceValue = makeValueLabel(size: 16)
    balanceValue.alignment = .right
    let balanceUnit = makeLabel("Toman", size: 10.5, color: .secondaryLabelColor)
    balanceUnit.alignment = .right
    // Plain stack (not makeVertical): number labels keep their intrinsic width.
    let balanceRight = NSStackView(views: [balanceValue, balanceUnit])
    balanceRight.orientation = .vertical
    balanceRight.alignment = .trailing
    balanceRight.spacing = 0
    balanceRight.translatesAutoresizingMaskIntoConstraints = false
    balanceRight.setContentHuggingPriority(.required, for: .horizontal)
    balanceRight.setContentCompressionResistancePriority(.required, for: .horizontal)
    let balanceStack = makeHorizontal([balanceBlock, balanceRight], spacing: 10)
    let balanceCard = makeCard(balanceStack)

    // Breakdown card
    let breakdownTitle = makeLabel("Tokens by model", size: 12.5, weight: .semibold)
    breakdownTitle.setContentHuggingPriority(.defaultLow, for: .horizontal)
    breakdownRangeLabel = makeLabel("", size: 10.5, color: .secondaryLabelColor)
    breakdownRangeLabel.alignment = .right
    breakdownRangeLabel.lineBreakMode = .byTruncatingMiddle
    breakdownRangeLabel.setContentHuggingPriority(.required, for: .horizontal)
    breakdownRangeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let breakdownHeader = makeHorizontal([breakdownTitle, breakdownRangeLabel], spacing: 8)
    breakdownRows = makeVertical([], spacing: 6)
    let breakdownStack = makeVertical([breakdownHeader, breakdownRows], spacing: 9)
    let breakdownCard = makeCard(breakdownStack)

    // Error + footnote
    errorLabel = makeLabel("", size: 11, color: .systemOrange)
    errorLabel.maximumNumberOfLines = 0
    errorLabel.lineBreakMode = .byWordWrapping
    errorLabel.preferredMaxLayoutWidth = Self.width - 28
    errorLabel.isHidden = true

    footnoteLabel = makeLabel("", size: 10.5, color: .tertiaryLabelColor)
    footnoteLabel.maximumNumberOfLines = 0
    footnoteLabel.lineBreakMode = .byWordWrapping
    footnoteLabel.preferredMaxLayoutWidth = Self.width - 28

    // Footer
    updatedLabel = makeLabel("", size: 10.5, color: .tertiaryLabelColor, monospacedDigits: true)
    updatedLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let quitButton = NSButton(title: "Quit", target: self, action: #selector(quitTapped))
    quitButton.isBordered = false
    quitButton.font = .systemFont(ofSize: 11, weight: .medium)
    quitButton.contentTintColor = .secondaryLabelColor
    quitButton.translatesAutoresizingMaskIntoConstraints = false
    let footer = makeHorizontal([updatedLabel, quitButton], spacing: 8)

    let rootStack = makeVertical([
      header,
      rangeCard,
      balanceCard,
      breakdownCard,
      errorLabel,
      footnoteLabel,
      footer,
    ], spacing: 11)
    root.addSubview(rootStack)
    NSLayoutConstraint.activate([
      rootStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
      rootStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
      rootStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
      rootStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
      root.widthAnchor.constraint(equalToConstant: Self.width),
    ])

    let calendar = Billing.calendar()
    let today = calendar.startOfDay(for: Date())
    fromPicker.dateValue = today
    toPicker.dateValue = today
    updatePickerBounds(now: Date())

    render()
  }

  private func makeDatePicker(action: Selector, label: String) -> NSDatePicker {
    let picker = NSDatePicker()
    picker.datePickerStyle = .textFieldAndStepper
    picker.datePickerElements = [.yearMonthDay]
    picker.datePickerMode = .single
    picker.calendar = Billing.calendar()
    picker.timeZone = Billing.defaultTimeZone
    picker.locale = Locale(identifier: "en_US_POSIX")
    picker.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    picker.controlSize = .small
    picker.target = self
    picker.action = action
    picker.setAccessibilityLabel(label)
    picker.translatesAutoresizingMaskIntoConstraints = false
    picker.widthAnchor.constraint(equalToConstant: 116).isActive = true
    return picker
  }

  // MARK: Rendering

  private func render() {
    let snap = snapshot
    headerSubtitle.stringValue = "access user “\(accessUserName)” · \(snap?.domainName ?? domainName) gateway"
    updatePickerBounds(now: Date())

    if let snap {
      let r = snap.range
      syncPickers(to: r.range)
      // Whole-month ranges are exact Arvan-reported spend; partial months are
      // allocated shares, hence the "≈".
      rangeValue.stringValue = "\(r.isExact ? "" : "≈ ")\(Billing.grouped(r.spendToman))"
      rangeTokens.stringValue = Billing.tokenLine(r.usage.total)
      rangeNote.stringValue = r.isExact
        ? "Arvan reported spend"
        : "Share of Arvan reported spend, weighted by token cost"
      breakdownRangeLabel.stringValue = Billing.rangeLabel(fromDay: r.range.fromDay, toDay: r.range.toDay)

      if let fraction = snap.budgetFraction, let budgetIRR = snap.monthBudgetIRR {
        let budgetToman = Billing.irrToToman(budgetIRR)
        budgetLabel.stringValue = "This month: \(Int((fraction * 100).rounded()))% of \(Billing.grouped(budgetToman)) Toman budget · \(snap.monthRequests) requests"
        budgetBar.fraction = CGFloat(fraction)
        budgetBar.tint = fraction >= 0.9 ? .systemRed : (fraction >= 0.75 ? .systemOrange : .controlAccentColor)
        budgetBar.isHidden = false
      } else {
        budgetLabel.stringValue = "This month: \(snap.monthRequests) requests reported by Arvan"
        budgetBar.isHidden = true
      }
      budgetLabel.isHidden = false
      rangeNote.isHidden = false

      balanceValue.stringValue = Billing.grouped(snap.walletToman)
      balanceNote.stringValue = "Wallet balance · menu bar shows \(Billing.compact(snap.walletToman)) Toman"
    } else {
      rangeValue.stringValue = "—"
      rangeTokens.stringValue = "Waiting for Arvan…"
      rangeNote.stringValue = ""
      rangeNote.isHidden = true
      budgetLabel.stringValue = ""
      budgetLabel.isHidden = true
      budgetBar.isHidden = true
      breakdownRangeLabel.stringValue = ""
      balanceValue.stringValue = "—"
      balanceNote.stringValue = "Wallet balance · menu bar shows it to the nearest thousand"
    }

    let sourceName = snap?.accessUserName ?? accessUserName
    var footnote = "Spend for the selected range comes from Arvan's reported monthly spend for access user “\(sourceName)”: whole months are exact, partial months are shares weighted by OpenCode token cost per model. The menu bar always shows today's share and the wallet balance rounded to the nearest thousand (e.g. 452K)."
    if let snap, !snap.pricesAvailable {
      footnote += " Model prices are unavailable right now, so partial months and today cannot be allocated."
    }
    footnoteLabel.stringValue = footnote

    if let errorText {
      errorLabel.stringValue = "⚠︎ \(errorText)"
      errorLabel.isHidden = false
    } else {
      errorLabel.isHidden = true
    }

    let timeText = snap.map { Self.timeFormatter.string(from: $0.updatedAt) } ?? "—"
    if errorText != nil {
      updatedLabel.stringValue = "Updated \(timeText) · retrying in \(Int(nextRefresh.rounded()))s"
      updatedLabel.textColor = .systemOrange
    } else {
      updatedLabel.stringValue = "Updated \(timeText) · refreshes every \(Int(BillingService.refreshInterval))s"
      updatedLabel.textColor = .tertiaryLabelColor
    }

    rebuildBreakdown()
    resize()
  }

  private func rebuildBreakdown() {
    for view in breakdownRows.arrangedSubviews {
      breakdownRows.removeArrangedSubview(view)
      view.removeFromSuperview()
    }

    guard let snap = snapshot else {
      addBreakdownRow(makeLabel("Waiting for the first refresh…", size: 11, color: .secondaryLabelColor))
      return
    }

    let usage = snap.range.usage
    addBreakdownRow(makeBreakdownRow(model: "Model", input: "In", output: "Out", cache: "Cache", isHeader: true))
    let models = usage.modelsSorted(prices: snap.prices)
    if models.isEmpty {
      addBreakdownRow(makeLabel("No token records in this range.", size: 11, color: .secondaryLabelColor))
      return
    }
    for model in models {
      let tokens = usage.byModel[model] ?? TokenTotals()
      let row = makeBreakdownRow(
        model: model,
        input: Billing.compact(Double(tokens.input)),
        output: Billing.compact(Double(tokens.output)),
        cache: Billing.compact(Double(tokens.cacheTotal)),
        isHeader: false
      )
      addBreakdownRow(row)
    }
  }

  private func addBreakdownRow(_ row: NSView) {
    row.translatesAutoresizingMaskIntoConstraints = false
    breakdownRows.addArrangedSubview(row)
    row.widthAnchor.constraint(equalTo: breakdownRows.widthAnchor).isActive = true
  }

  private func makeBreakdownRow(model: String, input: String, output: String, cache: String, isHeader: Bool) -> NSStackView {
    let size: CGFloat = isHeader ? 10 : 11.5
    let weight: NSFont.Weight = isHeader ? .semibold : .regular
    let nameColor: NSColor = isHeader ? .tertiaryLabelColor : .labelColor
    let numberColor: NSColor = isHeader ? .tertiaryLabelColor : .secondaryLabelColor

    let name = makeLabel(model, size: size, weight: isHeader ? .semibold : .medium, color: nameColor)
    name.lineBreakMode = .byTruncatingMiddle
    name.toolTip = model
    name.setContentHuggingPriority(.init(1), for: .horizontal)
    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    func number(_ text: String, width: CGFloat) -> NSTextField {
      let label = makeLabel(text, size: size, weight: weight, color: numberColor, monospacedDigits: true, alignment: .right)
      label.translatesAutoresizingMaskIntoConstraints = false
      label.widthAnchor.constraint(equalToConstant: width).isActive = true
      return label
    }

    return makeHorizontal([name, number(input, width: 44), number(output, width: 44), number(cache, width: 54)], spacing: 6)
  }

  private func resize() {
    view.layoutSubtreeIfNeeded()
    let height = ceil(view.fittingSize.height)
    let size = NSSize(width: Self.width, height: height)
    if preferredContentSize != size {
      preferredContentSize = size
    }
  }

  // MARK: Date range

  private func earliestSelectableDay(now: Date, calendar: Calendar) -> Date {
    let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now))!
    return calendar.date(byAdding: .month, value: -(Self.maxRangeMonths - 1), to: monthStart)!
  }

  private func updatePickerBounds(now: Date) {
    let calendar = Billing.calendar()
    let today = calendar.startOfDay(for: now)
    let maxDate = calendar.date(byAdding: .day, value: 1, to: today)!
    let minDate = earliestSelectableDay(now: now, calendar: calendar)
    for picker in [fromPicker!, toPicker!] where picker.minDate != minDate || picker.maxDate != maxDate {
      picker.minDate = minDate
      picker.maxDate = maxDate
    }
  }

  /// Mirrors a snapshot's (clamped) range into the pickers without firing actions.
  private func syncPickers(to range: SpendRange) {
    let calendar = Billing.calendar()
    if calendar.startOfDay(for: fromPicker.dateValue) != range.fromDay {
      fromPicker.dateValue = range.fromDay
    }
    if calendar.startOfDay(for: toPicker.dateValue) != range.toDay {
      toPicker.dateValue = range.toDay
    }
  }

  // MARK: Actions

  @objc private func refreshTapped() { onRefresh?() }
  @objc private func quitTapped() { onQuit?() }

  @objc private func fromPickerChanged(_ sender: NSDatePicker) {
    readPickerRange(changedFrom: true)
  }

  @objc private func toPickerChanged(_ sender: NSDatePicker) {
    readPickerRange(changedFrom: false)
  }

  /// Normalises the two pickers (no future days, from <= to, within the
  /// lookback limit) and asks the app to refresh for the new range.
  private func readPickerRange(changedFrom: Bool) {
    let calendar = Billing.calendar()
    let now = Date()
    let today = calendar.startOfDay(for: now)
    let minDay = earliestSelectableDay(now: now, calendar: calendar)

    var from = min(calendar.startOfDay(for: fromPicker.dateValue), today)
    var to = min(calendar.startOfDay(for: toPicker.dateValue), today)
    from = max(from, minDay)
    to = max(to, minDay)
    if from > to {
      if changedFrom { to = from } else { from = to }
    }

    fromPicker.dateValue = from
    toPicker.dateValue = to
    onRangeChange?(SpendRange(fromDay: from, toDay: to))
  }

  @objc private func todayTapped() {
    let calendar = Billing.calendar()
    let today = calendar.startOfDay(for: Date())
    fromPicker.dateValue = today
    toPicker.dateValue = today
    // nil = keep following today if the app stays open past midnight.
    onRangeChange?(nil)
  }

  // MARK: Factories

  private func makeLabel(
    _ text: String,
    size: CGFloat,
    weight: NSFont.Weight = .regular,
    color: NSColor = .labelColor,
    monospacedDigits: Bool = false,
    alignment: NSTextAlignment = .left
  ) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = monospacedDigits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.alignment = alignment
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.translatesAutoresizingMaskIntoConstraints = false
    return label
  }

  private func makeValueLabel(size: CGFloat) -> NSTextField {
    let label = makeLabel("—", size: size, weight: .semibold, monospacedDigits: true, alignment: .right)
    label.setContentHuggingPriority(.required, for: .horizontal)
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    return label
  }

  private func makeHorizontal(_ views: [NSView], spacing: CGFloat) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = spacing
    stack.distribution = .fill
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
  }

  /// Vertical stack whose arranged subviews all span its full width.
  private func makeVertical(_ views: [NSView], spacing: CGFloat) -> NSStackView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    for view in views {
      view.translatesAutoresizingMaskIntoConstraints = false
      stack.addArrangedSubview(view)
      view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    return stack
  }

  private func makeCard(_ content: NSStackView) -> CardView {
    let card = CardView()
    card.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(content)
    NSLayoutConstraint.activate([
      content.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
      content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
      content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11),
    ])
    return card
  }
}
