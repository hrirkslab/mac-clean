import AppKit
import Foundation
import MacCleanCore

/// The "Analysed 2 hours ago" line under a page's results. It follows the saved time of the
/// snapshot a page is showing, refreshes every minute while the page is on screen, and warns
/// when the snapshot is more than a day old.
@MainActor
final class AnalysisNote {
    nonisolated static let staleAfter: TimeInterval = 24 * 60 * 60

    let label = NSTextField(labelWithString: "")
    private(set) var savedAt: Date?
    private var timer: Timer?

    init() {
        SectionStyle.secondary(label)
        label.lineBreakMode = .byTruncatingTail
        label.isHidden = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Pages live as long as the app, so the timer is never stopped; it only touches visible labels.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.label.window != nil else { return }
                self.refresh()
            }
        }
    }

    /// Shows the note for a snapshot saved at `date`, or hides it for nil.
    func set(_ date: Date?) {
        savedAt = date
        refresh()
    }

    func refresh(now: Date = Date()) {
        guard let savedAt else {
            label.stringValue = ""
            label.isHidden = true
            return
        }
        label.stringValue = Self.text(savedAt: savedAt, now: now)
        label.toolTip = savedAt.formatted(date: .complete, time: .shortened)
        label.isHidden = false
    }

    nonisolated static func text(savedAt: Date, now: Date) -> String {
        let age = now.timeIntervalSince(savedAt)
        var text: String
        if age < 60 {
            text = "Analysed just now"
        } else {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            text = "Analysed " + formatter.localizedString(for: savedAt, relativeTo: now)
        }
        if age > staleAfter { text += " · may be out of date" }
        return text
    }
}
