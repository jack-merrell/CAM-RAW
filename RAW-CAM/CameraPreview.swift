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
    let showsGrid: Bool
    let showsLevel: Bool
    let magnifiesFocus: Bool
    let lastTapFocusPoint: CGPoint?
    let reduceMotion: Bool
    let canFocus: Bool
    let onFocus: (CGPoint) -> Void
    let onPreviewingChanged: (Bool) -> Void
    let configureFocusPreview: (FocusPreviewRenderer, Bool, CGFloat) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView(configureFocusPreview: configureFocusPreview)
        view.previewLayer.session = session
        view.observePreview(onPreviewingChanged)
        return view
    }

    static func dismantleUIView(_ view: PreviewView, coordinator: ()) {
        view.detachFocusPreview()
        view.stopObservingPreview()
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.pointSelected = canFocus ? onFocus : nil
        view.setDevice(device, framing: framing)
        view.setFocusMagnified(magnifiesFocus, at: lastTapFocusPoint, animated: !reduceMotion)
        view.setGridVisible(showsGrid)
        view.setLevelVisible(showsLevel)
    }
}

final class PreviewView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()
    private var focusPreviewLayer: AVSampleBufferDisplayLayer?
    private var focusRenderer: FocusPreviewRenderer?
    var pointSelected: ((CGPoint) -> Void)?

    private let focusWindow = CALayer()
    private let focusContentLayer = CALayer()
    private let configureFocusPreview: (FocusPreviewRenderer, Bool, CGFloat) -> Void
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
    private var captureRotationObservation: NSKeyValueObservation?
    private var previewObservation: NSKeyValueObservation?
    private var focusPreviewObservation: (any NSObjectProtocol)?
    private var focusMagnificationPoint: CGPoint?
    private var animatesFocusWindow = true

    init(configureFocusPreview: @escaping (FocusPreviewRenderer, Bool, CGFloat) -> Void) {
        self.configureFocusPreview = configureFocusPreview
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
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
        focusWindow.masksToBounds = true
        focusWindow.cornerRadius = 6
        focusWindow.cornerCurve = .continuous
        focusWindow.borderColor = levelAccent
        focusWindow.borderWidth = 1.5
        focusWindow.opacity = 0
        layer.addSublayer(focusWindow)
        focusWindow.addSublayer(focusContentLayer)
        configureFocusReticle()
        layer.addSublayer(focusReticle)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func observePreview(_ onChange: @escaping (Bool) -> Void) {
        previewObservation = previewLayer.observe(\.isPreviewing, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.previewObservation != nil else { return }
                onChange(self.previewLayer.isPreviewing)
            }
        }
    }

    func stopObservingPreview() {
        previewObservation = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        updateFocusWindow(animated: false)
        let scale = max(traitCollection.displayScale, 1)
        let guideLineWidth = 3 / scale
        thirdsGrid.frame = bounds
        thirdsGrid.contentsScale = scale
        thirdsGrid.lineWidth = 2 / scale
        thirdsGrid.path = thirdsGridPath()
        levelGuide.position = CGPoint(x: bounds.midX, y: bounds.midY)
        levelGuide.contentsScale = scale
        levelGuide.lineWidth = guideLineWidth
        focusReticle.contentsScale = scale
        focusReticle.lineWidth = guideLineWidth
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLevelMotion()
    }

    func setGridVisible(_ visible: Bool) {
        thirdsGrid.isHidden = !visible
    }

    func setFocusMagnified(_ magnified: Bool, at tapPoint: CGPoint?, animated: Bool) {
        guard magnified != (focusMagnificationPoint != nil) else { return }
        if magnified {
            guard let device = currentDevice else { return }
            let autofocusPoint = device.isFocusPointOfInterestSupported ? device.focusPointOfInterest : nil
            focusMagnificationPoint = tapPoint ?? autofocusPoint ?? CGPoint(x: 0.5, y: 0.5)
            focusReticle.removeAllAnimations()
            attachFocusPreview()
        } else {
            focusMagnificationPoint = nil
            detachFocusPreview()
        }
        animatesFocusWindow = animated
        updateFocusWindow(animated: magnified && animated)
    }

    private func attachFocusPreview() {
        // Each drag gets a fresh layer so the window cannot show a frame from the last drag.
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        focusPreviewLayer = layer
        focusRenderer = FocusPreviewRenderer(layer: layer)
        focusContentLayer.addSublayer(layer)
        focusPreviewObservation = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: layer, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateFocusWindow(animated: self.animatesFocusWindow)
            }
        }
        setFocusPreviewActive(true)
    }

    func detachFocusPreview() {
        setFocusPreviewActive(false)
        if let focusPreviewObservation {
            NotificationCenter.default.removeObserver(focusPreviewObservation)
        }
        focusPreviewObservation = nil
        focusPreviewLayer?.removeFromSuperlayer()
        focusPreviewLayer = nil
        focusRenderer = nil
    }

    private func setFocusPreviewActive(_ active: Bool) {
        guard let focusRenderer else { return }
        configureFocusPreview(focusRenderer, active, previewLayer.connection?.videoRotationAngle ?? 90)
    }

    private func updateFocusWindow(animated: Bool) {
        guard let focusMagnificationPoint, let focusPreviewLayer, !bounds.isEmpty else {
            setFocusWindowVisible(false, animated: animated)
            return
        }
        let point = previewLayer.layerPointConverted(fromCaptureDevicePoint: focusMagnificationPoint)
        let window = FocusMagnification.window(in: bounds, at: point)
        let image = previewLayer.layerRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusWindow.frame = window
        focusContentLayer.bounds = previewLayer.bounds
        focusContentLayer.position = CGPoint(x: window.width / 2, y: window.height / 2)
        focusPreviewLayer.frame = focusContentLayer.bounds
        focusContentLayer.setAffineTransform(FocusMagnification.transform(
            viewport: previewLayer.bounds, image: image, focus: point, windowSize: window.size
        ))
        CATransaction.commit()
        setFocusWindowVisible(focusPreviewLayer.isReadyForDisplay, animated: animated)
    }

    private func setFocusWindowVisible(_ visible: Bool, animated: Bool) {
        let opacity: Float = visible ? 1 : 0
        guard focusWindow.opacity != opacity else { return }
        let current = focusWindow.presentation()?.opacity ?? focusWindow.opacity
        focusWindow.removeAnimation(forKey: "focusWindowOpacity")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusWindow.opacity = opacity
        CATransaction.commit()
        if animated {
            let transition = CABasicAnimation(keyPath: "opacity")
            transition.fromValue = current
            transition.duration = 0.15
            transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
            focusWindow.add(transition, forKey: "focusWindowOpacity")
        }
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
        let deviceRoll = atan2(-gravity.x, -gravity.y)
        let roll = deviceRoll.remainder(dividingBy: .pi / 2)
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
        levelGuide.setAffineTransform(CGAffineTransform(rotationAngle: deviceRoll - roll))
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
        setFocusMagnified(false, at: nil, animated: false)
        currentDevice = device
        setNeedsLayout()
        focusReticle.removeAllAnimations()
        captureRotationObservation = nil
        rotation = nil
        guard let device else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotation = coordinator
        captureRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) {
            [weak self, weak framing] _, _ in
            DispatchQueue.main.async {
                guard let framing else { return }
                self?.applyRotation(framing: framing)
            }
        }
        applyRotation(framing: framing)
    }

    private func applyRotation(framing: CameraFraming) {
        guard let rotation else { return }
        framing.captureAngle = rotation.videoRotationAngleForHorizonLevelCapture
        // The viewfinder stays aligned to the phone while saved photos follow gravity.
        let previewAngle = rotation.videoRotationAngleRelative(toDeviceOrientation: .portrait)
        if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(previewAngle),
           connection.videoRotationAngle != previewAngle {
            connection.videoRotationAngle = previewAngle
            if focusMagnificationPoint != nil { setFocusPreviewActive(true) }
            updateFocusWindow(animated: false)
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

enum FocusMagnification {
    static func window(in viewport: CGRect, at focus: CGPoint) -> CGRect {
        let width = viewport.width * 0.5
        let height = viewport.height * 0.5
        let inset = min(8, min(width, height) / 2)
        let x = focus.x.isFinite ? focus.x : viewport.midX
        let y = focus.y.isFinite ? focus.y : viewport.midY
        return CGRect(x: min(max(x - width / 2, viewport.minX + inset), viewport.maxX - width - inset),
                      y: min(max(y - height / 2, viewport.minY + inset), viewport.maxY - height - inset),
                      width: width, height: height)
    }

    static func transform(viewport: CGRect, image: CGRect, focus: CGPoint, windowSize: CGSize) -> CGAffineTransform {
        let scale: CGFloat = 2.5
        let image = image.isEmpty || image.isInfinite ? viewport : image
        let x = offset(center: viewport.midX, size: windowSize.width, focus: focus.x,
                       lower: image.minX, upper: image.maxX, scale: scale)
        let y = offset(center: viewport.midY, size: windowSize.height, focus: focus.y,
                       lower: image.minY, upper: image.maxY, scale: scale)
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y)
    }

    private static func offset(center: CGFloat, size: CGFloat, focus: CGFloat,
                               lower: CGFloat, upper: CGFloat, scale: CGFloat) -> CGFloat {
        let minimum = size / 2 - (upper - center) * scale
        let maximum = -size / 2 - (lower - center) * scale
        guard minimum <= maximum else { return (minimum + maximum) / 2 }
        let desired = focus.isFinite ? (center - focus) * scale : 0
        return min(max(desired, minimum), maximum)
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
    let onDrag: ((SettingsDragEvent) -> Void)?

    func makeUIGestureRecognizer(context: Context) -> SettingsPanRecognizer {
        let pan = SettingsPanRecognizer()
        pan.onDrag = onDrag
        return pan
    }

    func updateUIGestureRecognizer(_ pan: SettingsPanRecognizer, context: Context) {
        pan.onDrag = onDrag
    }
}
