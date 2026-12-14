import AppKit

/// A menu row that runs its item's action without closing the menu, so a
/// mode can be switched and the tick moves while the menu stays open.
///
/// The row draws what its NSMenuItem says (title, image, tick, enabled,
/// shortcut, submenu arrow), so the rest of the app keeps setting those on the item and
/// only calls `refresh()` afterwards. The item keeps its action and key
/// equivalent, so ⌘1–⌘6 still work.
final class MenuRowView: NSView {
    private static let height: CGFloat = 22
    private static let checkX: CGFloat = 9
    private static let imageX: CGFloat = 25
    private static let imageSize: CGFloat = 16
    private static let font = NSFont.menuFont(ofSize: 0)

    /// Leaves room for an image column, so titles line up with rows that have one.
    private let reserveImage: Bool
    private var tracking: NSTrackingArea?

    /// Gives `item` a row view of its own.
    static func attach(to item: NSMenuItem, reserveImage: Bool) {
        let view = MenuRowView(reserveImage: reserveImage)
        view.frame = NSRect(x: 0, y: 0, width: view.preferredWidth(for: item), height: height)
        item.view = view
    }

    private init(reserveImage: Bool) {
        self.reserveImage = reserveImage
        super.init(frame: .zero)
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Redraws after the item's title, state or enabled flag changed.
    func refresh() {
        if let item = enclosingMenuItem {
            setAccessibilityLabel(item.title)
            // A longer title (the level number) widens the row and the menu.
            let width = preferredWidth(for: item)
            if width > frame.width { setFrameSize(NSSize(width: width, height: frame.height)) }
        }
        needsDisplay = true
    }

    private var titleX: CGFloat { reserveImage ? Self.imageX + Self.imageSize + 5 : Self.imageX }

    private func preferredWidth(for item: NSMenuItem) -> CGFloat {
        let title = (item.title as NSString).size(withAttributes: [.font: Self.font]).width
        let key = Self.shortcut(for: item).map { ($0 as NSString).size(withAttributes: [.font: Self.font]).width + 24 }
            ?? (item.hasSubmenu ? 36 : 0)
        return max(reserveImage ? 220 : 90, ceil(titleX + title + key + 20))
    }

    private static func shortcut(for item: NSMenuItem) -> String? {
        guard !item.keyEquivalent.isEmpty else { return nil }
        return "⌘" + item.keyEquivalent.uppercased()
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { needsDisplay = true }
    override func mouseExited(with event: NSEvent) { needsDisplay = true }

    override func mouseUp(with event: NSEvent) {
        guard let item = enclosingMenuItem, item.isEnabled, let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let item = enclosingMenuItem else { return }
        let highlighted = item.isHighlighted && item.isEnabled
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        let main: NSColor = !item.isEnabled ? .disabledControlTextColor
            : (highlighted ? .selectedMenuItemTextColor : .labelColor)
        let secondary: NSColor = !item.isEnabled ? .disabledControlTextColor
            : (highlighted ? .selectedMenuItemTextColor : .secondaryLabelColor)

        if item.state == .on,
           let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) {
            drawTemplate(check, in: NSRect(x: Self.checkX, y: 0, width: 12, height: bounds.height), color: main)
        }
        if reserveImage, let image = item.image {
            drawTemplate(image, in: NSRect(x: Self.imageX, y: (bounds.height - Self.imageSize) / 2,
                                           width: Self.imageSize, height: Self.imageSize), color: main)
        }

        drawText(item.title, x: titleX, color: main, alignRight: false)
        if let key = Self.shortcut(for: item) {
            drawText(key, x: bounds.maxX - 14, color: secondary, alignRight: true)
        }
        if item.hasSubmenu,
           let arrow = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) {
            drawTemplate(arrow, in: NSRect(x: bounds.maxX - 26, y: 0, width: 12, height: bounds.height), color: main)
        }
    }

    private func drawText(_ text: String, x: CGFloat, color: NSColor, alignRight: Bool) {
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: alignRight ? x - size.width : x, y: (bounds.height - size.height) / 2)
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }

    /// Draws a template image (an SF Symbol) in `color`, centred in `box`
    /// and scaled down to fit if needed.
    private func drawTemplate(_ image: NSImage, in box: NSRect, color: NSColor) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = min(1, box.width / size.width, box.height / size.height)
        let w = size.width * scale, h = size.height * scale
        let rect = NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
        let tinted = NSImage(size: rect.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect)
    }
}
