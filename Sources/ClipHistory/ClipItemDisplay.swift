import AppKit
import ClipboardCore

/// Payload accessors shared by the explorer detail pane and the Ctrl+V preview.
extension ClipItem {
    var plainTextContent: String {
        payloads["public.utf8-plain-text"].flatMap { String(data: $0, encoding: .utf8) } ?? preview
    }

    var richTextContent: NSAttributedString? {
        payloads["public.rtf"].flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) }
    }

    var imageContent: NSImage? {
        (payloads["public.png"] ?? payloads["public.tiff"]).flatMap(NSImage.init(data:))
    }

    var fileURLs: [URL] {
        payloads["public.file-url"]
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { $0.split(separator: "\n").compactMap { URL(string: String($0)) } } ?? []
    }
}

extension NSTextView {
    /// A read-only, selectable text view inside a scroll view.
    static func readOnlyScrollView() -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let textView = scroll.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = .systemFont(ofSize: 13)
            textView.textContainerInset = NSSize(width: 6, height: 6)
        }
        return scroll
    }

    /// Shows `attributed` when given (on white, since rich text usually carries dark colors), else `text`.
    func display(_ text: String, attributed: NSAttributedString? = nil) {
        if let attributed {
            backgroundColor = .white
            textStorage?.setAttributedString(attributed)
        } else {
            backgroundColor = .textBackgroundColor
            string = text
            textColor = .textColor
        }
        scrollToBeginningOfDocument(nil)
    }
}
