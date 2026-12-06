import AppKit

/// The quota pill and the live activity bubble shown on click.
final class UsageCapsule {
    private struct Values: Equatable {
        let fiveHours: Double?
        let weekly: Double?
        let details: PetDetails
    }

    private let panel: NSPanel
    private let view = UsageCapsuleView()
    private var values: Values?
    private var deadline = 0.0
    private var fadeToken = 0
    private(set) var isShown = false

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 32),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = view
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.staticText)
    }

    var isExpired: Bool { ProcessInfo.processInfo.systemUptime >= deadline }

    func show(fiveHours: Double?, weekly: Double?, details: PetDetails, duration: Double = 8) {
        update(fiveHours: fiveHours, weekly: weekly, details: details)
        deadline = ProcessInfo.processInfo.systemUptime + duration
        guard !isShown else { return }
        isShown = true
        fadeToken += 1
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    func update(fiveHours: Double?, weekly: Double?, details: PetDetails) {
        let next = Values(fiveHours: fiveHours.map { $0.rounded() }, weekly: weekly.map { $0.rounded() },
                          details: details)
        guard next != values else { return }
        values = next
        let text = Self.text(fiveHours: next.fiveHours, weekly: next.weekly)
        view.quota = text
        view.details = details
        view.setAccessibilityLabel([text.string, details.status, details.output].compactMap { $0 }.joined(separator: "\n"))
        panel.setContentSize(view.contentSize)
        view.needsDisplay = true
        panel.invalidateShadow()
    }

    func place(nextTo sprite: NSRect, within screen: NSRect) {
        let size = panel.frame.size
        let above = sprite.maxY + size.height + 6 <= screen.maxY || sprite.midY < screen.midY
        let y = above ? sprite.maxY + 3 : sprite.minY - size.height - 3
        let origin = NSPoint(x: min(max(sprite.midX - size.width / 2, screen.minX + 4), screen.maxX - size.width - 4),
                             y: min(max(y, screen.minY + 4), screen.maxY - size.height - 4))
        view.pointToward(sprite.midX - origin.x, fromTop: !above)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    func hide(animated: Bool = true) {
        guard isShown else { return }
        isShown = false
        fadeToken += 1
        let token = fadeToken
        guard animated else {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.fadeToken == token else { return }
            self.panel.orderOut(nil)
        })
    }

    private static func text(fiveHours: Double?, weekly: Double?) -> NSAttributedString {
        let label: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor(white: 1, alpha: 0.62)
        ]
        func value(_ remaining: Double?) -> NSAttributedString {
            let color: NSColor
            switch remaining {
            case nil: color = NSColor(white: 1, alpha: 0.7)
            case let value? where value >= 60: color = .systemGreen
            case let value? where value >= 25: color = .systemOrange
            default: color = .systemRed
            }
            return NSAttributedString(string: remaining.map { "\(Int($0))%" } ?? "--", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: color
            ])
        }
        let text = NSMutableAttributedString(string: "5h ", attributes: label)
        text.append(value(fiveHours))
        text.append(NSAttributedString(string: "  /  周 ", attributes: label))
        text.append(value(weekly))
        return text
    }
}

private final class UsageCapsuleView: NSView {
    static let pointer: CGFloat = 6
    private let padding: CGFloat = 12
    private let gap: CGFloat = 6
    var quota = NSAttributedString()
    var details = PetDetails(status: "", output: nil)
    private var pointerX: CGFloat = 0
    private var pointerAtTop = false

    private var title: NSAttributedString {
        NSAttributedString(string: details.status, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
    }

    private var output: NSAttributedString? {
        details.output.map {
            NSAttributedString(string: $0, attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor(white: 1, alpha: 0.82)
            ])
        }
    }

    private var quotaHeight: CGFloat { ceil(max(quota.size().height, 16)) + 10 }

    private func outputHeight(for width: CGFloat) -> CGFloat {
        guard let output else { return 0 }
        let rect = output.boundingRect(with: NSSize(width: width - padding * 2, height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading])
        return min(60, ceil(rect.height))
    }

    var contentSize: NSSize {
        let width = details.output == nil ? max(176, ceil(title.size().width) + 24, ceil(quota.size().width) + 24) : 300
        let outputHeight = outputHeight(for: width)
        let bodyHeight = 35 + (outputHeight == 0 ? 0 : outputHeight + 4)
        return NSSize(width: width, height: bodyHeight + quotaHeight + gap + Self.pointer)
    }

    func pointToward(_ x: CGFloat, fromTop: Bool) {
        let anchor = min(max(x, 17), bounds.width - 17)
        guard pointerX != anchor || pointerAtTop != fromTop else { return }
        pointerX = anchor
        pointerAtTop = fromTop
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bodyHeight = bounds.height - Self.pointer - gap - quotaHeight
        let body = NSRect(x: 0.5, y: pointerAtTop ? quotaHeight + gap : Self.pointer,
                          width: bounds.width - 1, height: bodyHeight)
        let pillWidth = ceil(quota.size().width) + 26
        let pillRect = NSRect(x: (bounds.width - pillWidth) / 2, y: pointerAtTop ? 0 : body.maxY + gap,
                              width: pillWidth, height: quotaHeight)
        fill(NSBezierPath(roundedRect: pillRect.insetBy(dx: 0.5, dy: 0.5),
                          xRadius: quotaHeight / 2, yRadius: quotaHeight / 2))
        fill(NSBezierPath(roundedRect: body, xRadius: 13, yRadius: 13))
        let base = pointerAtTop ? body.maxY - 1 : body.minY + 1
        let pointY = pointerAtTop ? bounds.maxY - 0.5 : 0.5
        let tip = NSBezierPath()
        tip.move(to: NSPoint(x: pointerX - 6, y: base))
        tip.line(to: NSPoint(x: pointerX, y: pointY))
        tip.line(to: NSPoint(x: pointerX + 6, y: base))
        tip.close()
        NSColor(calibratedWhite: 0.12, alpha: 0.98).setFill()
        tip.fill()
        let quotaSize = quota.size()
        quota.draw(at: NSPoint(x: pillRect.midX - quotaSize.width / 2, y: pillRect.midY - quotaSize.height / 2))
        let titleSize = title.size()
        title.draw(at: NSPoint(x: body.minX + padding, y: body.maxY - titleSize.height - 9))
        if let output {
            output.draw(with: NSRect(x: body.minX + padding, y: body.minY + 9, width: body.width - padding * 2,
                                     height: outputHeight(for: bounds.width)),
                        options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
        }
    }

    private func fill(_ path: NSBezierPath) {
        NSColor(calibratedWhite: 0.12, alpha: 0.98).setFill()
        path.fill()
        NSColor(white: 1, alpha: 0.16).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}
