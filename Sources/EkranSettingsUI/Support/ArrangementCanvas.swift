import SwiftUI
import CoreGraphics
import EkranCore

/// One display drawn in the arrangement canvas.
struct ArrangedDisplay: Identifiable, Equatable {
    /// Display that owns the position (the HiDPI helper while HiDPI mirroring is active).
    let id: DisplayID
    let key: DisplayKey
    let name: String
    let detail: String
    /// Global CoreGraphics bounds in points (origin = top-left of the main display, y grows downwards).
    let rect: CGRect
    let isMain: Bool
    let mirroredBy: [String]
}

/// Scaled drawing of the desktop arrangement. Displays can be dragged; on release the dragged display snaps
/// to the nearest edge of a neighbour (aligning edges/centres when close) and `onCommit` receives the new origins.
/// The main display always stays at (0, 0): dragging it moves every other display the opposite way.
struct ArrangementCanvas: View {
    let displays: [ArrangedDisplay]
    let selectedKey: DisplayKey?
    var height: CGFloat = 220
    let onSelect: (DisplayKey) -> Void
    let onCommit: ([DisplayID: CGPoint]) -> Void

    @State private var dragID: DisplayID?
    @State private var dragTranslation: CGSize = .zero
    /// Optimistic origins shown until the system reports the new arrangement.
    @State private var pending: [DisplayID: CGPoint] = [:]
    @State private var pendingResetTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let layout = CanvasLayout(rects: displays.map(currentRect), size: geometry.size)
            ZStack(alignment: .topLeading) {
                if displays.isEmpty {
                    Text("No displays")
                        .foregroundStyle(.secondary)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
                ForEach(displays) { display in
                    tile(for: display, layout: layout)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onChange(of: displays) {
            pending = [:]
            pendingResetTask?.cancel()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Display arrangement")
    }

    // MARK: Tiles

    private func tile(for display: ArrangedDisplay, layout: CanvasLayout) -> some View {
        let base = layout.viewRect(currentRect(display))
        let isDragging = dragID == display.id
        let frame = isDragging ? base.offsetBy(dx: dragTranslation.width, dy: dragTranslation.height) : base
        let isSelected = display.key == selectedKey
        return ArrangementTile(display: display, isSelected: isSelected, isDragging: isDragging)
            .frame(width: max(frame.width, 6), height: max(frame.height, 6))
            .offset(x: frame.minX, y: frame.minY)
            .zIndex(isDragging ? 10 : (isSelected ? 1 : 0))
            .onTapGesture { onSelect(display.key) }
            .gesture(dragGesture(for: display, layout: layout))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(display.name)
            .accessibilityValue(display.isMain ? "\(display.detail), main display" : display.detail)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func dragGesture(for display: ArrangedDisplay, layout: CanvasLayout) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard displays.count > 1 else { return }
                if dragID != display.id {
                    dragID = display.id
                    onSelect(display.key)
                }
                dragTranslation = value.translation
            }
            .onEnded { value in
                defer {
                    dragID = nil
                    dragTranslation = .zero
                }
                guard displays.count > 1 else { return }
                commitDrag(of: display, translation: value.translation, layout: layout)
            }
    }

    private func currentRect(_ display: ArrangedDisplay) -> CGRect {
        guard let origin = pending[display.id] else { return display.rect }
        return CGRect(origin: origin, size: display.rect.size)
    }

    // MARK: Commit

    private func commitDrag(of display: ArrangedDisplay, translation: CGSize, layout: CanvasLayout) {
        guard layout.scale > 0 else { return }
        let original = currentRect(display)
        let proposed = original.offsetBy(dx: translation.width / layout.scale, dy: translation.height / layout.scale)
        let others = displays.filter { $0.id != display.id }.map(currentRect)
        let snapped = ArrangementSnapper.snap(proposed, to: others, threshold: 14 / layout.scale)
        let delta = CGPoint(x: (snapped.minX - original.minX).rounded(), y: (snapped.minY - original.minY).rounded())
        guard abs(delta.x) >= 1 || abs(delta.y) >= 1 else { return }

        var origins: [DisplayID: CGPoint] = [:]
        if display.isMain {
            for other in displays where other.id != display.id {
                let rect = currentRect(other)
                origins[other.id] = CGPoint(x: rect.minX - delta.x, y: rect.minY - delta.y)
            }
        } else {
            origins[display.id] = CGPoint(x: snapped.minX.rounded(), y: snapped.minY.rounded())
        }
        guard !origins.isEmpty else { return }

        pending.merge(origins) { _, new in new }
        pendingResetTask?.cancel()
        pendingResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { pending = [:] }
        }
        onCommit(origins)
    }
}

/// Maps global display coordinates into the canvas.
struct CanvasLayout {
    let scale: CGFloat
    let offset: CGPoint

    init(rects: [CGRect], size: CGSize, padding: CGFloat = 14) {
        guard let first = rects.first, size.width > 1, size.height > 1 else {
            scale = 0
            offset = .zero
            return
        }
        var union = rects.dropFirst().reduce(first) { $0.union($1) }
        let margin = max(union.width, union.height) * 0.2
        union = union.insetBy(dx: -margin, dy: -margin)
        let availableWidth = max(1, size.width - padding * 2)
        let availableHeight = max(1, size.height - padding * 2)
        let fitted = min(availableWidth / max(union.width, 1), availableHeight / max(union.height, 1))
        scale = fitted
        offset = CGPoint(x: (size.width - union.width * fitted) / 2 - union.minX * fitted,
                         y: (size.height - union.height * fitted) / 2 - union.minY * fitted)
    }

    func viewRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * scale + offset.x, y: rect.minY * scale + offset.y,
               width: rect.width * scale, height: rect.height * scale)
    }
}

/// Edge snapping for dropped displays.
enum ArrangementSnapper {
    /// Returns the position closest to `rect` where it touches one of `others` along an edge without overlapping any.
    static func snap(_ rect: CGRect, to others: [CGRect], threshold: CGFloat) -> CGRect {
        guard !others.isEmpty else { return rect }
        var best: CGRect?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for other in others {
            for candidate in candidates(for: rect, touching: other, threshold: threshold) {
                if others.contains(where: { overlaps(candidate, $0) }) { continue }
                let distance = hypot(candidate.minX - rect.minX, candidate.minY - rect.minY)
                if distance < bestDistance {
                    bestDistance = distance
                    best = candidate
                }
            }
        }
        return best ?? rect
    }

    private static func candidates(for rect: CGRect, touching other: CGRect, threshold: CGFloat) -> [CGRect] {
        let y = slide(rect.minY, length: rect.height, along: other.minY, otherLength: other.height, threshold: threshold)
        let x = slide(rect.minX, length: rect.width, along: other.minX, otherLength: other.width, threshold: threshold)
        return [
            CGRect(x: other.maxX, y: y, width: rect.width, height: rect.height),               // right of
            CGRect(x: other.minX - rect.width, y: y, width: rect.width, height: rect.height),  // left of
            CGRect(x: x, y: other.maxY, width: rect.width, height: rect.height),               // below
            CGRect(x: x, y: other.minY - rect.height, width: rect.width, height: rect.height), // above
        ]
    }

    /// Keeps the two edges overlapping (at least 10 % of the shorter one) and snaps to aligned edges or centres.
    private static func slide(_ position: CGFloat, length: CGFloat, along otherPosition: CGFloat, otherLength: CGFloat,
                              threshold: CGFloat) -> CGFloat {
        let minimumOverlap = max(1, min(length, otherLength) * 0.1)
        let lower = otherPosition - length + minimumOverlap
        let upper = otherPosition + otherLength - minimumOverlap
        var value = min(max(position, lower), upper)
        let alignments = [otherPosition, otherPosition + otherLength - length, otherPosition + (otherLength - length) / 2]
        if let nearest = alignments.min(by: { abs($0 - value) < abs($1 - value) }), abs(nearest - value) <= threshold {
            value = nearest
        }
        return value
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let intersection = a.intersection(b)
        return !intersection.isNull && intersection.width > 0.5 && intersection.height > 0.5
    }
}

/// Visual representation of one display in the canvas.
private struct ArrangementTile: View {
    let display: ArrangedDisplay
    let isSelected: Bool
    let isDragging: Bool

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.36, green: 0.47, blue: 0.62), Color(red: 0.22, green: 0.30, blue: 0.43)],
                               startPoint: .top, endPoint: .bottom)
                if display.isMain {
                    Rectangle()
                        .fill(Color.white.opacity(0.85))
                        .frame(height: max(3, min(8, size.height * 0.07)))
                }
                labels(for: size)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color.white.opacity(0.35), lineWidth: isSelected ? 3 : 1)
            )
            .shadow(color: .black.opacity(isDragging ? 0.35 : 0.15), radius: isDragging ? 8 : 1.5, y: isDragging ? 3 : 0.5)
            .opacity(isDragging ? 0.9 : 1)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func labels(for size: CGSize) -> some View {
        VStack(spacing: 1) {
            if size.height > 30 && size.width > 44 {
                Text(display.name)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            if size.height > 48 && size.width > 60 {
                Text(display.detail)
                    .font(.system(size: 9))
                    .opacity(0.85)
                    .lineLimit(1)
            }
            if !display.mirroredBy.isEmpty && size.height > 64 && size.width > 70 {
                Label(display.mirroredBy.count == 1 ? "Mirrored" : "Mirrored ×\(display.mirroredBy.count)",
                      systemImage: "rectangle.on.rectangle")
                    .font(.system(size: 9))
                    .opacity(0.85)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help(display.mirroredBy.isEmpty ? display.name : "\(display.name) — mirrored by \(display.mirroredBy.joined(separator: ", "))")
    }
}
