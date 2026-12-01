import AVFoundation
import CoreMotion
import SwiftUI

@MainActor
final class CameraFraming {
    var captureAngle: CGFloat = 90
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let device: AVCaptureDevice?
    let framing: CameraFraming
    let showsLevel: Bool
    let canFocus: Bool
    let onFocus: (CGPoint) -> Void
    let onSettingsDrag: ((SettingsDragEvent) -> Void)?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.pointSelected = canFocus ? onFocus : nil
        view.settingsPan.onDrag = onSettingsDrag
        view.setDevice(device, framing: framing)
        view.setLevelVisible(showsLevel)
    }
}

final class PreviewView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()
    var pointSelected: ((CGPoint) -> Void)?
    let settingsPan = SettingsPanRecognizer()

    private let thirdsGrid = CAShapeLayer()
    private let levelGuide = CAShapeLayer()
    private let focusReticle = CAShapeLayer()
    private let motion = CMMotionManager()
    private let levelAccent = (UIColor(named: "AccentColor") ?? .systemOrange).cgColor
    private let levelWhite = UIColor.white.withAlphaComponent(0.52).cgColor
    private var wantsLevel = false
    private var isLevel = false
    private weak var currentDevice: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observations: [NSKeyValueObservation] = []

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspect
        layer.addSublayer(previewLayer)
        thirdsGrid.fillColor = nil
        thirdsGrid.strokeColor = UIColor.white.withAlphaComponent(0.28).cgColor
        layer.addSublayer(thirdsGrid)
        levelGuide.bounds = CGRect(x: 0, y: 0, width: 40, height: 18)
        levelGuide.fillColor = nil
        levelGuide.lineCap = .round
        levelGuide.isHidden = true
        layer.addSublayer(levelGuide)
        configureFocusReticle()
        layer.addSublayer(focusReticle)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        addGestureRecognizer(settingsPan)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        let scale = max(traitCollection.displayScale, 1)
        thirdsGrid.frame = bounds
        thirdsGrid.contentsScale = scale
        thirdsGrid.lineWidth = 2 / scale
        thirdsGrid.path = thirdsGridPath()
        levelGuide.position = CGPoint(x: bounds.midX, y: bounds.midY)
        levelGuide.contentsScale = scale
        levelGuide.lineWidth = 3 / scale
        focusReticle.contentsScale = scale
        focusReticle.lineWidth = 2 / scale
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLevelMotion()
    }

    func setLevelVisible(_ visible: Bool) {
        guard wantsLevel != visible else { return }
        wantsLevel = visible
        updateLevelMotion()
    }

    private func updateLevelMotion() {
        guard wantsLevel, window != nil, motion.isDeviceMotionAvailable else {
            motion.stopDeviceMotionUpdates()
            levelGuide.isHidden = true
            isLevel = false
            return
        }
        guard !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            guard let self, self.motion.isDeviceMotionActive, let sample else { return }
            self.updateLevel(gravity: sample.gravity)
        }
    }

    private func updateLevel(gravity: CMAcceleration) {
        // Use the nearest portrait or landscape axis. Roll becomes unreliable with the phone flat.
        let roll = atan2(-gravity.x, -gravity.y).remainder(dividingBy: .pi / 2)
        let degrees = abs(roll) * 180 / .pi
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard hypot(gravity.x, gravity.y) > 0.25, degrees <= 15 else {
            levelGuide.isHidden = true
            isLevel = false
            return
        }

        // A wider exit threshold keeps the orange cue steady near level.
        isLevel = degrees <= (isLevel ? 1.4 : 0.8)
        let angle = isLevel ? 0 : roll
        let dx = 10 * cos(angle)
        let dy = 10 * sin(angle)
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 2, y: 9), CGPoint(x: 6, y: 9)])
        path.addLines(between: [CGPoint(x: 20 - dx, y: 9 - dy), CGPoint(x: 20 + dx, y: 9 + dy)])
        path.addLines(between: [CGPoint(x: 34, y: 9), CGPoint(x: 38, y: 9)])
        levelGuide.path = path
        levelGuide.strokeColor = isLevel ? levelAccent : levelWhite
        levelGuide.isHidden = false
    }

    private func thirdsGridPath() -> CGPath? {
        let frame = thirdsGrid.bounds
        guard currentDevice != nil, !frame.isEmpty else { return nil }

        let path = CGMutablePath()
        for third in [CGFloat(1) / 3, CGFloat(2) / 3] {
            let x = frame.width * third
            let y = frame.height * third
            path.addLines(between: [CGPoint(x: x, y: 0), CGPoint(x: x, y: frame.height)])
            path.addLines(between: [CGPoint(x: 0, y: y), CGPoint(x: frame.width, y: y)])
        }
        return path
    }

    private func configureFocusReticle() {
        let center: CGFloat = 9
        let gap: CGFloat = 3
        let edge: CGFloat = 18
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 0, y: center), CGPoint(x: center - gap, y: center)])
        path.addLines(between: [CGPoint(x: center + gap, y: center), CGPoint(x: edge, y: center)])
        path.addLines(between: [CGPoint(x: center, y: 0), CGPoint(x: center, y: center - gap)])
        path.addLines(between: [CGPoint(x: center, y: center + gap), CGPoint(x: center, y: edge)])

        focusReticle.bounds = CGRect(x: 0, y: 0, width: edge, height: edge)
        focusReticle.path = path
        focusReticle.fillColor = nil
        focusReticle.strokeColor = (UIColor(named: "AccentColor") ?? .systemOrange).cgColor
        focusReticle.opacity = 0
    }

    func setDevice(_ device: AVCaptureDevice?, framing: CameraFraming) {
        guard currentDevice != device else {
            applyRotation(framing: framing)
            return
        }
        currentDevice = device
        setNeedsLayout()
        focusReticle.removeAllAnimations()
        observations.removeAll()
        rotation = nil
        guard let device else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotation = coordinator
        observations = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) {
                [weak self, weak framing] _, _ in
                DispatchQueue.main.async {
                    guard let framing else { return }
                    self?.applyRotation(framing: framing)
                }
            },
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) {
                [weak self, weak framing] _, _ in
                DispatchQueue.main.async {
                    guard let framing else { return }
                    self?.applyRotation(framing: framing)
                }
            }
        ]
        applyRotation(framing: framing)
    }

    private func applyRotation(framing: CameraFraming) {
        guard let rotation else { return }
        framing.captureAngle = rotation.videoRotationAngleForHorizonLevelCapture
        let previewAngle = rotation.videoRotationAngleForHorizonLevelPreview
        if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(previewAngle),
           connection.videoRotationAngle != previewAngle {
            connection.videoRotationAngle = previewAngle
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard let pointSelected else { return }
        let point = gesture.location(in: self)
        let cameraPoint = previewLayer.captureDevicePointConverted(fromLayerPoint: previewLayer.convert(point, from: layer))
        guard (0...1).contains(cameraPoint.x), (0...1).contains(cameraPoint.y) else { return }
        pointSelected(cameraPoint)
        showFocusFeedback(at: point)
    }

    private func showFocusFeedback(at point: CGPoint) {
        focusReticle.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = focusReticle.contentsScale
        let windowPoint = convert(point, to: window)
        let alignedPoint = CGPoint(
            x: (windowPoint.x * scale).rounded() / scale,
            y: (windowPoint.y * scale).rounded() / scale
        )
        focusReticle.position = convert(alignedPoint, from: window)
        CATransaction.commit()

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.92, 0.92, 0]
        fade.keyTimes = [0, 0.68, 1]
        fade.duration = 1
        focusReticle.add(fade, forKey: "focusFeedback")
    }
}

enum SettingsDragEvent {
    case began
    case moved(CGFloat)
    case ended(velocity: CGFloat)
    case cancelled
}

final class SettingsPanRecognizer: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    var onDrag: ((SettingsDragEvent) -> Void)?
    private weak var touchedScrollView: UIScrollView?

    init() {
        super.init(target: nil, action: nil)
        maximumNumberOfTouches = 1
        delegate = self
        addTarget(self, action: #selector(reportDrag))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var touchedView = touch.view
        while let view = touchedView, !(view is UIScrollView) {
            touchedView = view.superview
        }
        touchedScrollView = touchedView as? UIScrollView
        return onDrag != nil
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let speed = velocity(in: nil)
        guard onDrag != nil, abs(speed.y) > abs(speed.x) else { return false }
        guard let scrollView = touchedScrollView, scrollView.isScrollEnabled else { return true }
        // A downward pull dismisses a scrollable card only once its contents are at the top.
        return speed.y > 0 && scrollView.contentOffset.y <= -scrollView.adjustedContentInset.top + 1
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer === touchedScrollView?.panGestureRecognizer
    }

    @objc private func reportDrag() {
        let delta = translation(in: nil).y
        let speed = velocity(in: nil).y
        setTranslation(.zero, in: nil)
        // Use window coordinates so resizing the viewfinder can't move the gesture's origin.
        switch state {
        case .began:
            onDrag?(.began)
            onDrag?(.moved(delta))
        case .changed:
            onDrag?(.moved(delta))
        case .ended:
            onDrag?(.moved(delta))
            onDrag?(.ended(velocity: speed))
        case .cancelled, .failed:
            onDrag?(.cancelled)
        default:
            break
        }
    }
}

struct SettingsPanGesture: UIGestureRecognizerRepresentable {
    let onDrag: (SettingsDragEvent) -> Void

    func makeUIGestureRecognizer(context: Context) -> SettingsPanRecognizer {
        let pan = SettingsPanRecognizer()
        pan.onDrag = onDrag
        return pan
    }

    func updateUIGestureRecognizer(_ pan: SettingsPanRecognizer, context: Context) {
        pan.onDrag = onDrag
    }
}
