import SwiftUI
import UIKit

struct CameraScale: UIViewRepresentable {
    static let trackHeight: CGFloat = 24

    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var notchStep: Double?
    var notchSpacing: CGFloat = 10
    let reading: String
    let resetLabel: String
    let onReset: () -> Void
    var accessibilityHint: String?
    var onEditingChanged: ((Bool) -> Void)?

    func makeUIView(context: Context) -> CameraDialView {
        let dial = CameraDialView()
        dial.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: resetLabel) { [weak dial] _ in
                dial?.performReset() ?? false
            }
        ]
        return dial
    }

    func updateUIView(_ dial: CameraDialView, context: Context) {
        let span = range.upperBound - range.lowerBound
        let validRange = span.isFinite && span > 0
        dial.isEnabled = context.environment.isEnabled && validRange
        dial.accessibilityLabel = title
        dial.accessibilityValue = reading
        dial.accessibilityHint = accessibilityHint
        dial.onReset = onReset
        dial.onAdjust = adjust
        dial.onEditingChanged = onEditingChanged
        if validRange {
            let interval = notchStep ?? step
            dial.tickStep = min((interval ?? span / 20) / span, 1)
            dial.tickSpacing = notchSpacing
            dial.majorTickInterval = interval != nil ? 3 : 5
            dial.updatePosition(value.isFinite ? (value - range.lowerBound) / span : 0)
        }
    }

    static func dismantleUIView(_ dial: CameraDialView, coordinator: ()) {
        dial.cancelEditing()
    }

    private func adjust(_ position: Double) {
        let offset = position * (range.upperBound - range.lowerBound)
        let snapped = step.map { (offset / $0).rounded() * $0 } ?? offset
        let next = position == 1 ? range.upperBound :
            min(max(range.lowerBound + snapped, range.lowerBound), range.upperBound)
        if next != value { value = next }
    }
}

final class CameraDialView: UIControl, UIGestureRecognizerDelegate {
    var onAdjust: ((Double) -> Void)?
    var onReset: (() -> Void)?
    var onEditingChanged: ((Bool) -> Void)?

    var tickStep = 0.05 {
        didSet { if tickStep != oldValue { setNeedsDisplay() } }
    }
    var majorTickInterval = 5 {
        didSet { if majorTickInterval != oldValue { setNeedsDisplay() } }
    }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            pan.isEnabled = isEnabled
            accessibilityTraits = isEnabled ? [.adjustable] : [.adjustable, .notEnabled]
            setNeedsDisplay()
        }
    }

    var tickSpacing: CGFloat = 10 {
        didSet { if tickSpacing != oldValue { setNeedsDisplay() } }
    }
    private let accent = UIColor(named: "AccentColor") ?? .systemOrange
    private var position = 0.0 {
        didSet { if position != oldValue { setNeedsDisplay() } }
    }
    private var isDragging = false
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
    private lazy var tickFeedback = UIImpactFeedbackGenerator(style: .light, view: self)
    private var direction: Double { effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1 }

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .adjustable

        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        addGestureRecognizer(pan)

        let resetTap = UITapGestureRecognizer(target: self, action: #selector(resetTapped))
        resetTap.numberOfTapsRequired = 2
        addGestureRecognizer(resetTap)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func updatePosition(_ value: Double) {
        if !isDragging { position = min(max(value, 0), 1) }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.maxY - CameraScale.trackHeight / 2)
        let centerTick = position / tickStep
        let radius = Int(ceil(bounds.width / (2 * tickSpacing))) + 1
        let first = max(Int(floor(centerTick)) - radius, 0)
        let last = min(Int(ceil(centerTick)) + radius, Int(ceil(1 / tickStep)))
        let brightness: CGFloat = isEnabled ? 1 : 0.4

        context.setLineCap(.round)
        for index in first...last {
            let tick = min(Double(index) * tickStep, 1)
            let x = center.x + CGFloat((tick - position) / tickStep * direction) * tickSpacing
            let edgeFade = min(max(min(x - bounds.minX, bounds.maxX - x) / 18, 0), 1)
            let major = index.isMultiple(of: majorTickInterval)
            let height: CGFloat = major ? 9 : 4
            context.setLineWidth(1)
            context.setStrokeColor(UIColor.white.withAlphaComponent((major ? 0.55 : 0.32) * edgeFade * brightness).cgColor)
            context.move(to: CGPoint(x: x, y: center.y - height / 2))
            context.addLine(to: CGPoint(x: x, y: center.y + height / 2))
            context.strokePath()
        }

        context.setLineWidth(2)
        context.setStrokeColor(accent.withAlphaComponent(brightness).cgColor)
        context.move(to: CGPoint(x: center.x, y: center.y - 6))
        context.addLine(to: CGPoint(x: center.x, y: center.y + 6))
        context.strokePath()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: self)
        return isEnabled && abs(velocity.x) > abs(velocity.y)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            isDragging = true
            onEditingChanged?(true)
            tickFeedback.prepare()
            fallthrough
        case .changed, .ended:
            let ticks = Double(gesture.translation(in: self).x / tickSpacing) * direction
            gesture.setTranslation(.zero, in: self)
            move(to: position - ticks * tickStep)
            if gesture.state == .ended { finishDragging() }
        case .cancelled, .failed:
            finishDragging()
        default:
            break
        }
    }

    private func finishDragging() {
        guard isDragging else { return }
        isDragging = false
        onEditingChanged?(false)
    }

    func cancelEditing() {
        guard isDragging else { return }
        isDragging = false
        let notify = onEditingChanged
        DispatchQueue.main.async { notify?(false) }
    }

    @objc private func resetTapped() { _ = performReset() }

    func performReset() -> Bool {
        guard isEnabled, let onReset else { return false }
        onReset()
        return true
    }

    override func accessibilityIncrement() { move(to: position + tickStep) }
    override func accessibilityDecrement() { move(to: position - tickStep) }

    private func move(to value: Double) {
        let next = min(max(value, 0), 1)
        guard isEnabled, next != position else { return }
        if isDragging, crossesNotch(from: position, to: next) {
            tickFeedback.impactOccurred()
            tickFeedback.prepare()
        }
        position = next
        onAdjust?(next)
    }

    private func crossesNotch(from previous: Double, to next: Double) -> Bool {
        if next == 0 || next == 1 { return true }
        let tolerance = 1e-8
        let start = previous / tickStep
        let end = next / tickStep
        // Count arriving at a notch, so leaving it on the next sample stays quiet.
        if next > previous { return floor(end + tolerance) > floor(start + tolerance) }
        return ceil(end - tolerance) < ceil(start - tolerance)
    }
}
