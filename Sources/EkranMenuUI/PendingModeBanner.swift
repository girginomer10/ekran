import SwiftUI
import EkranCore

/// Inline "Keep this resolution?" prompt in a display card while a risky mode (hidden, or not usable for the
/// desktop) is applied tentatively.
///
/// The display service owns the tentative change: it shows its own floating Keep / Revert panel and reverts on
/// its own at `change.deadline`. This banner only offers the same choice inside the popover, with a live
/// countdown, and disappears as soon as the service clears the entry from AppState.pendingModeChanges.
struct PendingModeBanner: View {
    let change: PendingModeChange

    var body: some View {
        TimelineView(.explicit(Self.countdownTicks(until: change.deadline))) { context in
            content(remaining: Self.remainingSeconds(until: change.deadline, at: context.date))
        }
    }

    private func content(remaining: Int) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "timer")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Keep this resolution?")
                    .font(.callout.weight(.semibold))
                Text(detail(remaining: remaining))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            HStack(spacing: 6) {
                Button("Revert") {
                    MenuActions.revertPendingMode(change)
                }
                .buttonStyle(PillButtonStyle())
                .help(change.previous.map { "Go back to \($0.label) now" } ?? "Go back to the previous resolution now")
                Button("Keep") {
                    MenuActions.confirmPendingMode(change)
                }
                .buttonStyle(PillButtonStyle(prominent: true))
                .help("Keep \(change.applied.label)")
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.3), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keep this resolution?")
    }

    private func detail(remaining: Int) -> String {
        guard remaining > 0 else { return "Reverting…" }
        let target = change.previous.map { " to \(Self.shortLabel($0, comparedTo: change.applied))" } ?? ""
        return "Reverting\(target) in \(remaining) s"
    }

    /// "2560 × 1440 HiDPI"; the refresh rate is added only when it is the only difference.
    private static func shortLabel(_ spec: DisplayModeSpec, comparedTo other: DisplayModeSpec) -> String {
        if spec.width == other.width && spec.height == other.height && spec.hiDPI == other.hiDPI { return spec.label }
        return "\(spec.width) × \(spec.height)" + (spec.hiDPI ? " HiDPI" : "")
    }

    // MARK: Countdown

    /// Whole seconds left at `date` (rounded up, so the last second reads "1 s" rather than "0 s").
    static func remainingSeconds(until deadline: Date, at date: Date) -> Int {
        // The tolerance absorbs floating-point noise at the exact tick instants below.
        max(0, Int((deadline.timeIntervalSince(date) - 0.001).rounded(.up)))
    }

    /// `now` (the first render), then the instants at which the remaining whole seconds change (deadline − n s),
    /// so the countdown ticks exactly once per second without a periodic timer. Strictly increasing.
    static func countdownTicks(until deadline: Date, from now: Date = Date()) -> [Date] {
        let count = remainingSeconds(until: deadline, at: now)
        return [now] + (0..<count).reversed().map { deadline.addingTimeInterval(-Double($0)) }
    }
}
