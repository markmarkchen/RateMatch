import AppKit
import SwiftUI

/// The recent events as one read-only text view, so a drag selects across lines and Command-C copies them:
/// the time, the kind's symbol, then the text, with wrapped lines indented under the text.
struct EventLogView: NSViewRepresentable {
    let events: [EventLine]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let text = EventTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.setAccessibilityLabel("Recent events")
        let coordinator = context.coordinator
        text.onAppearanceChange = { [weak text] in
            guard let text else { return }
            coordinator.rebuild(text)
        }

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? EventTextView else { return }
        let c = context.coordinator
        c.events = events
        c.update(text, in: scroll)
    }

    @MainActor
    final class Coordinator {
        var events: [EventLine] = []
        /// The events shown, in order, with the length of each one's text (its leading line break included).
        private var shown: [(id: UUID, length: Int)] = []

        /// Edits the text in place when events only came at the end and left at the start, so a selection
        /// stays; follows the newest line unless you scrolled up.
        func update(_ text: EventTextView, in scroll: NSScrollView) {
            let ids = events.map(\.id)
            guard ids != shown.map(\.id) else { return }
            guard let storage = text.textStorage else { return }
            let atBottom = isAtBottom(scroll)

            // The longest run of shown events that the new list starts with, after dropping some from the front.
            let old = shown.map(\.id)
            var dropped = old.count
            for k in 0..<old.count where ids.starts(with: old[k...]) {
                dropped = k
                break
            }
            if dropped == old.count {
                rebuild(text)
            } else {
                let kept = old.count - dropped
                var selection = text.selectedRanges.map(\.rangeValue)
                storage.beginEditing()
                if dropped > 0 {
                    // The first kept line loses its leading line break.
                    let cut = shown[..<dropped].reduce(0) { $0 + $1.length } + 1
                    storage.deleteCharacters(in: NSRange(location: 0, length: cut))
                    shown.removeFirst(dropped)
                    shown[0].length -= 1
                    selection = selection.map { r in
                        let start = max(0, r.location - cut)
                        let end = max(0, r.location + r.length - cut)
                        return NSRange(location: start, length: end - start)
                    }
                }
                for e in events[kept...] {
                    let line = Self.line(for: e, first: shown.isEmpty)
                    storage.append(line)
                    shown.append((e.id, line.length))
                }
                storage.endEditing()
                text.setSelectedRanges(selection.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
            }
            if atBottom || dropped == old.count { scrollToBottom(text) }
        }

        /// Builds the whole text again (the colors of the symbols follow light and dark mode).
        func rebuild(_ text: EventTextView) {
            let all = NSMutableAttributedString()
            shown = []
            for e in events {
                let line = Self.line(for: e, first: shown.isEmpty)
                all.append(line)
                shown.append((e.id, line.length))
            }
            text.textStorage?.setAttributedString(all)
        }

        private func isAtBottom(_ scroll: NSScrollView) -> Bool {
            guard let doc = scroll.documentView else { return true }
            return scroll.contentView.bounds.maxY >= doc.frame.height - 4
        }

        private func scrollToBottom(_ text: NSTextView) {
            text.layoutManager?.ensureLayout(for: text.textContainer!)
            text.scrollToEndOfDocument(nil)
        }

        // MARK: one line

        private static let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
        private static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
        private static let timeFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return f
        }()

        /// The panel's columns: the time, 6 pt, a 14 pt column for the symbol, 6 pt, the text.
        private static let paragraph: NSParagraphStyle = {
            let time = ceil(("00:00:00" as NSString).size(withAttributes: [.font: timeFont]).width)
            let symbol = time + 6
            let text = symbol + 14 + 6
            let p = NSMutableParagraphStyle()
            p.tabStops = [NSTextTab(textAlignment: .center, location: symbol + 7),
                          NSTextTab(textAlignment: .left, location: text)]
            p.headIndent = text
            p.paragraphSpacingBefore = 2
            p.lineBreakMode = .byWordWrapping
            return p
        }()

        static func line(for e: EventLine, first: Bool) -> NSAttributedString {
            let line = NSMutableAttributedString(string: (first ? "" : "\n") + timeFormatter.string(from: e.date) + "\t",
                                                 attributes: [.font: timeFont, .foregroundColor: NSColor.tertiaryLabelColor])
            let config = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [e.kind.nsColor]))
            if let image = NSImage(systemSymbolName: e.kind.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let attachment = NSTextAttachment()
                attachment.image = image
                // Centred on the capital letters, like the symbol in a line of text.
                attachment.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                           width: image.size.width, height: image.size.height)
                line.append(NSAttributedString(attachment: attachment))
            }
            line.append(NSAttributedString(string: "\t" + e.text,
                                           attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
            return line
        }
    }
}

/// Copies plain text (time, two spaces, text), and takes Command-C and Command-A itself: a menu-bar app
/// has no Edit menu to send them.
final class EventTextView: NSTextView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return super.writeSelection(to: pboard, type: type) }
        let all = string as NSString
        let text = selectedRanges.map { all.substring(with: $0.rangeValue) }.joined(separator: "\n")
        let plain = text.replacingOccurrences(of: "\t\u{FFFC}\t", with: "  ")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\t", with: "  ")
        return pboard.setString(plain, forType: .string)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers {
        case "c" where selectedRange().length > 0:
            copy(nil)
            return true
        case "a" where window?.firstResponder === self:
            selectAll(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }
}
