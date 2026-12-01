import AVFoundation
import Combine
import CoreLocation
import ImageIO
import OSLog
import Photos
import UIKit
import UniformTypeIdentifiers

enum RearLens: String, CaseIterable {
    case ultraWide, main, telephoto

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: .builtInUltraWideCamera
        case .main: .builtInWideAngleCamera
        case .telephoto: .builtInTelephotoCamera
        }
    }

    var label: String {
        switch self {
        case .ultraWide: "0.5×"
        case .main: "1×"
        case .telephoto: "4×"
        }
    }

    var title: String {
        switch self {
        case .ultraWide: "Ultra Wide"
        case .main: "Main"
        case .telephoto: "Telephoto"
        }
    }
}

enum RAWFormat: String, CaseIterable {
    case bayer = "BAYER"
    case proRAW = "PRORAW"

    var title: String { self == .bayer ? "Bayer RAW" : "Apple ProRAW" }
    var label: String { self == .bayer ? "RAW" : "ProRAW" }

    func matches(_ pixelFormat: OSType) -> Bool {
        switch self {
        case .bayer: AVCapturePhotoOutput.isBayerRAWPixelFormat(pixelFormat)
        case .proRAW: AVCapturePhotoOutput.isAppleProRAWPixelFormat(pixelFormat)
        }
    }
}

struct SavedPhoto: Equatable {
    let format: RAWFormat
    let width: Int32
    let height: Int32

    var summary: String {
        guard width > 0, height > 0 else { return format.title }
        let megapixels = Double(width) * Double(height) / 1_000_000
        return "\(megapixels.formatted(.number.precision(.fractionLength(0)))) MP \(format.title)"
    }
}

enum CameraStatus: Equatable {
    case starting, ready, switching, switchingFormat, resetting, capturing, saving
    case saved(SavedPhoto)
    case cameraPermission, photosPermission, unavailable, interrupted, flashUnavailable
    case failure(String), saveFailed(String)

    var canCapture: Bool {
        switch self {
        case .ready, .saved, .failure, .photosPermission, .flashUnavailable: true
        default: false
        }
    }
}

struct Exposure: Equatable {
    var iso: Float
    var duration: Double
    var aperture: Float
}

enum ExposureStops {
    static let shutterTimes: [Double] = {
        let seconds = [30.0, 25, 20, 15, 13, 10, 8, 6, 5, 4, 3.2, 2.5, 2, 1.6, 1.3, 1, 0.8, 0.6, 0.5, 0.4]
        let denominators = [
            3, 4, 5, 6, 8, 10, 13, 15, 20, 25, 30, 40, 50, 60, 80, 100, 125, 160, 200, 250,
            320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000,
            10000, 12800, 16000, 20000, 25600, 32000, 40000, 51200, 64000, 80000, 102400, 128000
        ]
        return seconds + denominators.map { 1 / Double($0) }
    }()

    static let isoSpeeds: [Double] = [
        12, 16, 20, 25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800,
        1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800, 16000, 20000,
        25600, 32000, 40000, 51200, 64000, 80000, 102400, 128000, 160000, 204800
    ]

    static let apertures = [
        1.0, 1.1, 1.2, 1.4, 1.6, 1.8, 2, 2.2, 2.5, 2.8, 3.2, 3.5, 4, 4.5, 5, 5.6,
        6.3, 7.1, 8, 9, 10, 11, 13, 14, 16, 18, 20, 22
    ]

    static func within(_ range: ClosedRange<Double>, presets: [Double], descending: Bool = false) -> [Double] {
        let minimum = range.lowerBound
        let maximum = range.upperBound
        guard minimum < maximum else { return [minimum] }
        // The lens limits remain selectable. Skip presets that differ only by hardware rounding.
        let stops = presets.filter { $0 > minimum * 1.005 && $0 < maximum / 1.005 }
        return descending ? [maximum] + stops + [minimum] : [minimum] + stops + [maximum]
    }

    static func aperturePosition(_ value: Double, in stops: [Double]) -> Double {
        guard let upper = stops.firstIndex(where: { $0 > value }) else { return Double(stops.count - 1) }
        guard upper > 0 else { return 0 }
        let lower = upper - 1
        let fraction = (value - stops[lower]) / (stops[upper] - stops[lower])
        return Double(lower) + fraction
    }

    static func apertureValue(at position: Double, in stops: [Double]) -> Double {
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, stops.count - 1)
        return stops[lower] + (stops[upper] - stops[lower]) * (position - Double(lower))
    }
}

struct LensControls {
    let iso: ClosedRange<Double>
    let shutter: ClosedRange<Double>
    let isoStops: [Double]
    let shutterStops: [Double]
    let ev: ClosedRange<Double>
    let apertureRange: ClosedRange<Float>?
    let apertureStops: [Double]
    let canSetExposure: Bool
    let canSetFocus: Bool

    init(device: AVCaptureDevice) {
        let format = device.activeFormat
        iso = Double(format.minISO)...Double(format.maxISO)
        shutter = format.minExposureDuration.seconds...format.maxExposureDuration.seconds
        isoStops = ExposureStops.within(iso, presets: ExposureStops.isoSpeeds)
        shutterStops = ExposureStops.within(shutter, presets: ExposureStops.shutterTimes, descending: true)
        ev = Double(device.minExposureTargetBias)...Double(device.maxExposureTargetBias)
        canSetExposure = device.isExposureModeSupported(.custom)
        canSetFocus = device.isLockingFocusWithCustomLensPositionSupported
        let minimumAperture = format.minLensAperture
        let maximumAperture = format.maxLensAperture
        if canSetExposure, minimumAperture.isFinite, maximumAperture.isFinite,
           minimumAperture > 0, minimumAperture < maximumAperture,
           format.supportsExposureModeCustom(
               lensAperture: minimumAperture, duration: AVCaptureDevice.currentExposureDuration, iso: AVCaptureDevice.currentISO
           ) {
            apertureRange = minimumAperture...maximumAperture
            apertureStops = ExposureStops.within(Double(minimumAperture)...Double(maximumAperture),
                                                 presets: ExposureStops.apertures)
        } else {
            apertureRange = nil
            apertureStops = []
        }
    }
}

struct CameraState {
    var status: CameraStatus = .starting
    var lenses: [RearLens] = []
    var lens: RearLens?
    var device: AVCaptureDevice?
    var controls: LensControls?
    var rawFormat: RAWFormat = .bayer
    var supportsProRAW = false
    var flashEnabled = false
    var flashAvailable = false
    var exposure = Exposure(iso: 0, duration: 0, aperture: 0)
    var manualExposure: Exposure?
    var ev: Double = 0
    var focus: Double?
    var adjustingExposure = false
    var adjustingFocus = false

    var exposureIsLocked: Bool { manualExposure != nil }
    var canShoot: Bool { status.canCapture && device != nil && !adjustingExposure && !adjustingFocus }
    var canAdjust: Bool { device != nil && status.canCapture }
    var nextLens: RearLens? {
        guard lenses.count > 1, let lens, let index = lenses.firstIndex(of: lens) else { return nil }
        return lenses[(index + 1) % lenses.count]
    }
}

@MainActor
final class CameraModel: ObservableObject {
    @Published private(set) var state = CameraState()
    let framing = CameraFraming()
    private let engine = CameraEngine()

    var session: AVCaptureSession { engine.session }

    init() {
        engine.onChange = { [weak self] state in
            self?.state = state
        }
    }

    func setActive(_ active: Bool) { engine.setActive(active) }
    func cycleLens() { engine.cycleLens() }
    func selectFormat(_ format: RAWFormat) { engine.selectFormat(format) }
    func setFlashEnabled(_ enabled: Bool) { engine.setFlashEnabled(enabled) }
    func toggleAutoExposure() { engine.toggleAutoExposure() }
    func useAutoExposure() { engine.useAutoExposure() }
    func useAutoFocus() { engine.useAutoFocus() }
    func resetSettings() { engine.resetSettings() }
    func setEV(_ ev: Double) { engine.setEV(ev) }
    func setISO(_ iso: Double) { engine.setISO(iso) }
    func setShutter(_ seconds: Double) { engine.setShutter(seconds) }
    func setAperture(_ value: Float) { engine.setAperture(value) }
    func setFocus(_ position: Double) { engine.setFocus(position) }
    func focus(at point: CGPoint) { engine.focus(at: point) }
    func shoot(location: ShotLocation?) { engine.shoot(rotation: framing.captureAngle, location: location) }
    func retrySave() { engine.retrySave() }
    func discardUnsavedShot() { engine.discardUnsavedShot() }
}

private final class CameraEngine: @unchecked Sendable {
    let session = AVCaptureSession()
    var onChange: (@MainActor (CameraState) -> Void)?

    private let queue = DispatchQueue(label: "com.jackmerrell.rawcam.camera", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private let log = Logger(subsystem: "com.jackmerrell.rawcam", category: "Capture")
    private let fileSequence = PhotoFileSequence()
    private var input: AVCaptureDeviceInput?
    private var lenses: [RearLens: AVCaptureDevice] = [:]
    private var state = CameraState()
    private var deviceObservations: [NSKeyValueObservation] = []
    private var exposureReadoutScheduled = false
    private var sessionObservers: [NSObjectProtocol] = []
    private var isActive = false
    private var cameraRequestInFlight = false
    private var initialized = false
    private var startedLensDiscovery = false
    private var interrupted = false
    private var actionInFlight = false
    private var captureDelegate: RAWCaptureDelegate?
    private var flashPreviewSettings: FlashPreviewSettings?
    private var pendingShot: Shot?
    private var pendingReset: SettingsReset?
    private var automaticEV: Double = 0
    private var exposureRevision = 0
    private var focusRevision = 0

    private enum SettingsReset {
        case all
        case autoExposure
        case autoFocus
    }

    private struct FlashPreviewSettings {
        let exposureMode: AVCaptureDevice.ExposureMode
        let exposurePoint: CGPoint
        let exposureBias: Float
        let manualExposure: Exposure?
        let focusMode: AVCaptureDevice.FocusMode
        let focusPoint: CGPoint
        let focusPosition: Float

        init(device: AVCaptureDevice, state: CameraState) {
            exposureMode = device.exposureMode
            exposurePoint = device.exposurePointOfInterest
            exposureBias = Float(state.ev)
            manualExposure = state.manualExposure
            focusMode = device.focusMode
            focusPoint = device.focusPointOfInterest
            focusPosition = state.focus.map(Float.init) ?? device.lensPosition
        }
    }

    private struct Shot {
        let data: Data
        let filename: String
        let photo: SavedPhoto
        let location: CLLocation?
    }

    init() {
        let center = NotificationCenter.default
        sessionObservers = [
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) {
                [weak self] _ in self?.setInterrupted(true)
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) {
                [weak self] _ in self?.setInterrupted(false)
            },
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) {
                [weak self] notice in
                let error = notice.userInfo?[AVCaptureSessionErrorKey] as? AVError
                self?.handleRuntimeError(error)
            }
        ]
    }

    deinit {
        sessionObservers.forEach(NotificationCenter.default.removeObserver)
    }

    private func publish() {
        let snapshot = state
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(snapshot)
        }
    }

    private func setStatus(_ status: CameraStatus) {
        state.status = status
        publish()
    }

    func setActive(_ active: Bool) {
        queue.async {
            self.isActive = active
            if active {
                self.startIfAuthorized()
            } else {
                if self.session.isRunning { self.session.stopRunning() }
                self.clearAdjustmentsForPendingReset()
            }
        }
    }

    private func startIfAuthorized() {
        guard isActive else { return }
        #if targetEnvironment(simulator)
        setStatus(.unavailable)
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            if !initialized { configureSession() }
            resumeSession()
        case .notDetermined:
            guard !cameraRequestInFlight else { return }
            cameraRequestInFlight = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.cameraRequestInFlight = false
                    self.startIfAuthorized()
                }
            }
        default:
            setStatus(.cameraPermission)
        }
        #endif
    }

    private func resumeSession() {
        guard input != nil, !interrupted else { return }
        if !session.isRunning { session.startRunning() }
        refreshFlashAvailability()
        restoreFlashPreview()
        guard !actionInFlight else { return }
        if !session.isRunning {
            setStatus(.interrupted)
        } else if let pendingShot {
            setStatus(.saveFailed("The original \(pendingShot.filename) is ready to retry."))
        } else if pendingReset != nil {
            finishPendingReset()
        } else {
            setStatus(.ready)
            discoverRemainingLenses()
        }
    }

    private func setInterrupted(_ interrupted: Bool) {
        queue.async {
            self.interrupted = interrupted
            if interrupted {
                self.clearAdjustmentsForPendingReset()
                if !self.actionInFlight && self.pendingShot == nil {
                    self.setStatus(.interrupted)
                }
            } else if self.isActive {
                self.startIfAuthorized()
            }
        }
    }

    private func handleRuntimeError(_ error: AVError?) {
        queue.async {
            if let error { self.log.error("Camera session error: \(error.localizedDescription, privacy: .public)") }
            if !self.actionInFlight && self.pendingShot == nil {
                self.setStatus(.interrupted)
            }
            if error?.code == .mediaServicesWereReset {
                self.clearAdjustmentsForPendingReset()
                if self.isActive { self.startIfAuthorized() }
            }
        }
    }

    private func configureSession() {
        initialized = true
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            setStatus(.unavailable)
            return
        }
        session.addOutput(output)
        output.maxPhotoQualityPrioritization = .speed
        session.commitConfiguration()

        // Start with Main. Only try another lens here if Main cannot shoot Bayer RAW.
        for lens in [RearLens.main, .ultraWide, .telephoto] {
            guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
                  replaceInput(with: device), pixelFormat(for: .bayer) != nil else { continue }

            lenses[lens] = device
            state.lenses = [lens]
            configureLens(lens, device: device)
            return
        }

        clearInput()
        setStatus(.unavailable)
    }

    private func discoverRemainingLenses() {
        guard !startedLensDiscovery, let activeLens = state.lens else { return }
        startedLensDiscovery = true
        let candidates = RearLens.allCases.filter { $0 != activeLens }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for lens in candidates {
                guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
                      Self.supportsBayerRAW(device) else { continue }
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    self.lenses[lens] = device
                    self.state.lenses = RearLens.allCases.filter { self.lenses[$0] != nil }
                    self.publish()
                }
            }
        }
    }

    private static func supportsBayerRAW(_ device: AVCaptureDevice) -> Bool {
        guard let input = try? AVCaptureDeviceInput(device: device) else { return false }
        // RAW formats can be queried after connecting the graph, without running it.
        let probe = AVCaptureSession()
        let output = AVCapturePhotoOutput()
        probe.beginConfiguration()
        probe.sessionPreset = .photo
        guard probe.canAddInput(input) else {
            probe.commitConfiguration()
            return false
        }
        probe.addInput(input)
        guard probe.canAddOutput(output) else {
            probe.commitConfiguration()
            return false
        }
        probe.addOutput(output)
        output.maxPhotoQualityPrioritization = .speed
        probe.commitConfiguration()
        return output.availableRawPhotoPixelFormatTypes.contains(where: AVCapturePhotoOutput.isBayerRAWPixelFormat)
    }

    private func replaceInput(with device: AVCaptureDevice) -> Bool {
        if input?.device == device { return true }
        guard let candidate = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        let previous = input
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(candidate) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            else { input = nil }
            session.commitConfiguration()
            return false
        }
        session.addInput(candidate)
        input = candidate
        session.commitConfiguration()
        return true
    }

    private func clearInput() {
        if let input {
            session.beginConfiguration()
            session.removeInput(input)
            session.commitConfiguration()
        }
        input = nil
        state.device = nil
        state.lens = nil
        state.controls = nil
        state.supportsProRAW = false
        state.flashAvailable = false
        deviceObservations.removeAll()
    }

    private func pixelFormat(for format: RAWFormat) -> OSType? {
        output.availableRawPhotoPixelFormatTypes.first(where: format.matches)
    }

    func selectFormat(_ format: RAWFormat) {
        queue.async {
            guard self.state.canAdjust, self.state.rawFormat != format, self.session.isRunning,
                  !self.session.isInterrupted, let device = self.input?.device else { return }
            if format == .proRAW {
                self.setStatus(.switchingFormat)
                guard self.configureProRAW(on: device) else {
                    self.setStatus(.failure("Apple ProRAW is unavailable for this camera setup."))
                    return
                }
            }
            self.state.rawFormat = format
            self.refreshFlashAvailability()
            self.setStatus(.ready)
        }
    }

    func setFlashEnabled(_ enabled: Bool) {
        queue.async {
            guard self.state.canAdjust else { return }
            self.refreshFlashAvailability()
            if !enabled || self.state.flashAvailable {
                self.state.flashEnabled = enabled
            }
            if self.state.status == .flashUnavailable,
               !self.state.flashEnabled {
                self.setStatus(.ready)
            } else {
                self.publish()
            }
        }
    }

    private func refreshFlashAvailability() {
        state.flashAvailable = input?.device.isFlashAvailable == true && output.supportedFlashModes.contains(.on)
    }

    private func configureProRAW(on device: AVCaptureDevice) -> Bool {
        let dimensions = device.activeFormat.supportedMaxPhotoDimensions.max {
            Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        }
        guard output.isAppleProRAWSupported, let dimensions else { return false }

        let current = output.maxPhotoDimensions
        if !output.isAppleProRAWEnabled || output.maxPhotoQualityPrioritization == .speed
            || current.width != dimensions.width || current.height != dimensions.height {
            session.beginConfiguration()
            output.maxPhotoQualityPrioritization = .balanced
            output.maxPhotoDimensions = dimensions
            output.isAppleProRAWEnabled = true
            session.commitConfiguration()
        }
        return pixelFormat(for: .proRAW) != nil
    }

    func cycleLens() {
        queue.async {
            guard self.state.canAdjust, let lens = self.state.nextLens else { return }
            self.activateLens(lens)
        }
    }

    func resetSettings() {
        queue.async {
            guard self.state.canAdjust, self.isActive, self.session.isRunning, !self.session.isInterrupted else { return }
            self.requestReset(.all)
        }
    }

    private func requestReset(_ reset: SettingsReset) {
        pendingReset = reset
        setStatus(.resetting)
        finishPendingReset()
    }

    private func finishPendingReset() {
        guard let reset = pendingReset, isActive, session.isRunning, !session.isInterrupted,
              !state.adjustingExposure, !state.adjustingFocus else { return }
        pendingReset = nil

        switch reset {
        case .all:
            guard let lens = state.lens, let device = input?.device else {
                setStatus(.unavailable)
                return
            }
            if configureLens(lens, device: device, restoringDefaults: true) {
                setStatus(.ready)
            }
        case .autoExposure:
            restoreAutoExposure()
        case .autoFocus:
            restoreAutoFocus()
        }
    }

    private func clearAdjustmentsForPendingReset() {
        guard pendingReset != nil else { return }
        exposureRevision += 1
        focusRevision += 1
        state.adjustingExposure = false
        state.adjustingFocus = false
    }

    private func activateLens(_ lens: RearLens) {
        guard let device = lenses[lens] else { return }
        setStatus(.switching)
        let previous = input?.device
        guard replaceInput(with: device), pixelFormat(for: .bayer) != nil else {
            if let previous, replaceInput(with: previous), pixelFormat(for: .bayer) != nil {
                setStatus(.failure("That lens could not start."))
            } else {
                clearInput()
                setStatus(.unavailable)
            }
            return
        }

        guard configureLens(lens, device: device) else { return }
        let formatAvailable = state.rawFormat != .proRAW || configureProRAW(on: device)
        refreshFlashAvailability()
        if formatAvailable {
            setStatus(.ready)
        } else {
            state.rawFormat = .bayer
            setStatus(.failure("Apple ProRAW is unavailable on this lens. Bayer RAW selected."))
        }
    }

    @discardableResult
    private func configureLens(_ lens: RearLens, device: AVCaptureDevice, restoringDefaults: Bool = false) -> Bool {
        let priorManualExposure = state.manualExposure
        exposureRevision += 1
        focusRevision += 1
        state.adjustingFocus = false
        state.adjustingExposure = false
        state.device = device
        state.lens = lens
        state.controls = LensControls(device: device)
        state.supportsProRAW = output.isAppleProRAWSupported
        refreshFlashAvailability()

        let configured = configure(device) {
            device.videoZoomFactor = 1
            if device.isGeometricDistortionCorrectionSupported {
                // RAW capture keeps the full field of view, so the preview must match it.
                device.isGeometricDistortionCorrectionEnabled = false
            }
            if restoringDefaults {
                let center = CGPoint(x: 0.5, y: 0.5)
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = center }
                if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = center }
            }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if restoringDefaults {
                device.setExposureTargetBias(0, completionHandler: nil)
            }
        }
        observeDevice(of: device)
        guard configured else { return false }

        state.focus = nil
        state.manualExposure = nil
        updateExposure(device, publishChange: false)
        if restoringDefaults {
            automaticEV = 0
            state.ev = 0
            state.rawFormat = .bayer
            state.flashEnabled = false
        } else if var exposure = priorManualExposure, state.controls?.canSetExposure == true {
            exposure.aperture = device.lensAperture
            if !applyManualExposure(exposure) { applyExposureBias(automaticEV) }
        } else {
            applyExposureBias(automaticEV)
        }
        return true
    }

    private func observeDevice(of device: AVCaptureDevice) {
        deviceObservations = [
            device.observe(\.iso, options: [.new]) { [weak self] device, _ in self?.exposureChanged(on: device) },
            device.observe(\.exposureDuration, options: [.new]) { [weak self] device, _ in self?.exposureChanged(on: device) },
            device.observe(\.lensAperture, options: [.new]) { [weak self] device, _ in self?.exposureChanged(on: device) },
            device.observe(\.isFlashAvailable) { [weak self] device, _ in
                guard let self else { return }
                self.queue.async {
                    guard device == self.state.device else { return }
                    let wasAvailable = self.state.flashAvailable
                    self.refreshFlashAvailability()
                    if self.state.flashAvailable && self.state.status == .flashUnavailable {
                        self.setStatus(.ready)
                    } else if self.state.flashAvailable != wasAvailable {
                        self.publish()
                    }
                }
            }
        ]
    }

    private func exposureChanged(on device: AVCaptureDevice) {
        queue.async { [self] in
            guard self.isActive, device == self.state.device, !self.state.exposureIsLocked,
                  self.flashPreviewSettings == nil,
                  !self.exposureReadoutScheduled else { return }
            self.exposureReadoutScheduled = true

            // ISO, shutter, and aperture can all notify for the same preview frame.
            self.queue.asyncAfter(deadline: .now() + .milliseconds(83)) { [weak self] in
                guard let self else { return }
                self.exposureReadoutScheduled = false
                guard self.isActive, !self.state.exposureIsLocked, self.flashPreviewSettings == nil,
                      let device = self.state.device else { return }
                self.updateExposure(device)
            }
        }
    }

    private func updateExposure(_ device: AVCaptureDevice, publishChange: Bool = true) {
        let reading = Exposure(iso: device.iso, duration: device.exposureDuration.seconds, aperture: device.lensAperture)
        guard reading != state.exposure else { return }
        state.exposure = reading
        if publishChange { publish() }
    }

    @discardableResult
    private func configure(_ device: AVCaptureDevice, changes: () -> Void) -> Bool {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            changes()
            return true
        } catch {
            log.error("Camera configuration failed: \(error.localizedDescription, privacy: .public)")
            setStatus(.failure("Camera settings could not be applied."))
            return false
        }
    }

    func toggleAutoExposure() {
        queue.async {
            guard self.state.canAdjust, let device = self.state.device else { return }
            if self.state.exposureIsLocked {
                self.requestAutoExposure()
            } else {
                self.updateExposure(device, publishChange: false)
                self.applyManualExposure(self.state.exposure)
            }
        }
    }

    func useAutoExposure() {
        queue.async {
            guard self.state.canAdjust else { return }
            self.requestAutoExposure()
        }
    }

    private func requestAutoExposure() {
        guard state.exposureIsLocked, state.device?.isExposureModeSupported(.continuousAutoExposure) == true else { return }
        requestReset(.autoExposure)
    }

    private func restoreAutoExposure() {
        guard let device = state.device, let controls = state.controls,
              device.isExposureModeSupported(.continuousAutoExposure) else {
            setStatus(.failure("Auto exposure is unavailable."))
            return
        }
        let bias = min(max(automaticEV, controls.ev.lowerBound), controls.ev.upperBound)
        guard configure(device, changes: {
            device.exposureMode = .continuousAutoExposure
            device.setExposureTargetBias(Float(bias), completionHandler: nil)
        }) else { return }
        state.manualExposure = nil
        state.ev = bias
        updateExposure(device, publishChange: false)
        setStatus(.ready)
    }

    func useAutoFocus() {
        queue.async {
            guard self.state.canAdjust, let device = self.state.device,
                  device.isFocusModeSupported(.continuousAutoFocus),
                  self.state.focus != nil || device.focusMode != .continuousAutoFocus else { return }
            self.requestReset(.autoFocus)
        }
    }

    private func restoreAutoFocus() {
        guard let device = state.device, device.isFocusModeSupported(.continuousAutoFocus) else {
            setStatus(.failure("Autofocus is unavailable."))
            return
        }
        guard configure(device, changes: { device.focusMode = .continuousAutoFocus }) else { return }
        state.focus = nil
        setStatus(.ready)
    }

    func setEV(_ ev: Double) {
        queue.async {
            guard self.state.canAdjust, !self.state.exposureIsLocked, ev.isFinite else { return }
            if self.applyExposureBias(ev) { self.automaticEV = ev }
        }
    }

    @discardableResult
    private func applyExposureBias(_ ev: Double) -> Bool {
        guard let device = state.device, let controls = state.controls else { return false }
        let bias = min(max(ev, controls.ev.lowerBound), controls.ev.upperBound)
        guard configure(device, changes: { device.setExposureTargetBias(Float(bias), completionHandler: nil) })
        else { return false }
        state.ev = bias
        publish()
        return true
    }

    func setISO(_ iso: Double) { changeManual { $0.iso = Float(iso) } }
    func setShutter(_ seconds: Double) { changeManual { $0.duration = seconds } }
    func setAperture(_ value: Float) {
        guard value.isFinite else { return }
        changeManual { $0.aperture = value }
    }

    private func changeManual(_ change: @escaping (inout Exposure) -> Void) {
        queue.async {
            guard self.state.canAdjust, let device = self.state.device else { return }
            self.updateExposure(device, publishChange: false)
            var exposure = self.state.manualExposure ?? self.state.exposure
            change(&exposure)
            self.applyManualExposure(exposure)
        }
    }

    @discardableResult
    private func applyManualExposure(_ requested: Exposure) -> Bool {
        guard let device = state.device, let controls = state.controls, controls.canSetExposure else { return false }
        let format = device.activeFormat
        let iso = min(max(requested.iso, format.minISO), format.maxISO)
        let time = minCMTime(maxCMTime(CMTime(seconds: requested.duration, preferredTimescale: 1_000_000_000),
                                       format.minExposureDuration), format.maxExposureDuration)
        let aperture = controls.apertureRange.map { range in
            min(max(requested.aperture, range.lowerBound), range.upperBound)
        }
        let requestedAperture = aperture ?? AVCaptureDevice.currentLensAperture
        guard format.supportsExposureModeCustom(lensAperture: requestedAperture, duration: time, iso: iso)
        else {
            setStatus(.failure("That manual exposure is unavailable for this lens."))
            return false
        }

        let revision = exposureRevision + 1
        let applied = configure(device) {
            device.setExposureModeCustom(lensAperture: requestedAperture, duration: time, iso: iso) {
                [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    guard self.exposureRevision == revision else { return }
                    self.state.adjustingExposure = false
                    self.updateExposure(device, publishChange: false)
                    self.state.manualExposure = self.state.exposure
                    if self.pendingReset == nil { self.publish() }
                    else { self.finishPendingReset() }
                }
            }
        }
        guard applied else { return false }
        exposureRevision = revision
        state.adjustingExposure = true
        state.manualExposure = Exposure(iso: iso, duration: time.seconds, aperture: aperture ?? device.lensAperture)
        publish()
        return true
    }

    private func minCMTime(_ a: CMTime, _ b: CMTime) -> CMTime { CMTimeCompare(a, b) <= 0 ? a : b }
    private func maxCMTime(_ a: CMTime, _ b: CMTime) -> CMTime { CMTimeCompare(a, b) >= 0 ? a : b }

    func focus(at point: CGPoint) {
        queue.async {
            guard self.state.canAdjust, let device = self.state.device else { return }
            let applied = self.configure(device) {
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = point
                    device.focusMode = .autoFocus
                }
                if !self.state.exposureIsLocked, device.isExposurePointOfInterestSupported,
                   device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .continuousAutoExposure
                }
            }
            if applied {
                self.focusRevision += 1
                self.state.adjustingFocus = false
                self.state.focus = nil
                self.publish()
            }
        }
    }

    func setFocus(_ position: Double) {
        queue.async { [self] in
            guard self.state.canAdjust, self.state.controls?.canSetFocus == true,
                  let device = self.state.device else { return }
            let position = min(max(position, 0), 1)
            self.focusRevision += 1
            let revision = self.focusRevision
            let applied = self.configure(device) {
                device.setFocusModeLocked(lensPosition: Float(position)) { [weak self] _ in
                    guard let self else { return }
                    self.queue.async {
                        guard self.focusRevision == revision else { return }
                        self.state.adjustingFocus = false
                        if self.pendingReset == nil { self.publish() }
                        else { self.finishPendingReset() }
                    }
                }
            }
            self.state.adjustingFocus = applied
            if applied { self.state.focus = position }
            self.publish()
        }
    }

    func shoot(rotation: CGFloat, location: ShotLocation?) {
        queue.async {
            guard self.state.canShoot, self.isActive, self.session.isRunning, !self.session.isInterrupted,
                  !self.actionInFlight else { return }
            self.actionInFlight = true
            self.setStatus(.capturing)
            self.withPhotosAccess { self.capture(rotation: rotation, location: location) }
        }
    }

    private func withPhotosAccess(_ authorized: @escaping () -> Void) {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            authorized()
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
                guard let self else { return }
                self.queue.async {
                    if status == .authorized || status == .limited {
                        authorized()
                    } else {
                        self.finishWithoutPhotosAccess()
                    }
                }
            }
        default:
            finishWithoutPhotosAccess()
        }
    }

    private func finishWithoutPhotosAccess() {
        actionInFlight = false
        if pendingShot != nil {
            setStatus(.saveFailed("Allow RAW-CAM to add photos in Settings, then retry."))
        } else {
            setStatus(.photosPermission)
        }
    }

    private func capture(rotation: CGFloat, location: ShotLocation?) {
        if !session.isRunning || !isActive {
            actionInFlight = false
            setStatus(.interrupted)
            return
        }
        let format = state.rawFormat
        guard !session.isInterrupted, let rawFormat = pixelFormat(for: format), let connection = output.connection(with: .video),
              let device = state.device, device.videoZoomFactor == 1, connection.videoScaleAndCropFactor == 1 else {
            actionInFlight = false
            setStatus(.failure("\(format.title) is unavailable for the current camera setup."))
            return
        }
        if connection.isVideoRotationAngleSupported(rotation) { connection.videoRotationAngle = rotation }

        refreshFlashAvailability()
        guard !state.flashEnabled || state.flashAvailable else {
            actionInFlight = false
            setStatus(.flashUnavailable)
            return
        }

        let settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
        let shotLocation = location.flatMap { $0.fix.isRecentPhotoLocation ? $0 : nil }
        let gps = shotLocation?.gpsMetadata
        if let gps {
            settings.metadata = [kCGImagePropertyGPSDictionary as String: gps]
        }
        if state.flashEnabled {
            settings.flashMode = .on
            flashPreviewSettings = FlashPreviewSettings(device: device, state: state)
        }
        switch format {
        case .bayer:
            settings.photoQualityPrioritization = .speed
        case .proRAW:
            settings.maxPhotoDimensions = output.maxPhotoDimensions
            settings.photoQualityPrioritization = .balanced
        }
        let modes = CaptureModes(format: format, exposureLocked: state.exposureIsLocked, manualFocus: state.focus != nil)
        let delegate = RAWCaptureDelegate(metadata: RAWMetadata(modes: modes, gps: gps)) { [weak self] result in
            guard let self else { return }
            self.queue.async { self.captureFinished(result, modes: modes, location: shotLocation?.fix) }
        }
        captureDelegate = delegate
        output.capturePhoto(with: settings, delegate: delegate)
    }

    private func captureFinished(_ result: Result<RAWCapture, Error>, modes: CaptureModes, location: CLLocation?) {
        captureDelegate = nil
        restoreFlashPreview()
        switch result {
        case .success(let capture):
            let filename = modes.filename(sequence: fileSequence.reserve(), flashFired: capture.flashFired)
            let photo = SavedPhoto(format: modes.format, width: capture.width, height: capture.height)
            pendingShot = Shot(data: capture.data, filename: filename, photo: photo, location: location)
            savePendingShot()
        case .failure(let error):
            actionInFlight = false
            log.error("RAW capture failed: \(error.localizedDescription, privacy: .public)")
            setStatus(.failure("The camera couldn’t capture a RAW photo. Try again."))
        }
    }

    private func restoreFlashPreview() {
        guard let preview = flashPreviewSettings, captureDelegate == nil,
              isActive, session.isRunning, !session.isInterrupted,
              let device = state.device else { return }
        flashPreviewSettings = nil

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if device.isExposurePointOfInterestSupported, device.exposurePointOfInterest != preview.exposurePoint {
                device.exposurePointOfInterest = preview.exposurePoint
            }
            if let exposure = preview.manualExposure {
                let aperture = state.controls?.apertureRange == nil
                    ? AVCaptureDevice.currentLensAperture : exposure.aperture
                let duration = CMTime(seconds: exposure.duration, preferredTimescale: 1_000_000_000)
                if device.activeFormat.supportsExposureModeCustom(lensAperture: aperture, duration: duration, iso: exposure.iso) {
                    device.setExposureModeCustom(lensAperture: aperture, duration: duration, iso: exposure.iso,
                                                 completionHandler: nil)
                }
            } else if device.exposureMode != preview.exposureMode,
                      device.isExposureModeSupported(preview.exposureMode) {
                device.exposureMode = preview.exposureMode
            }
            if device.exposureTargetBias != preview.exposureBias {
                device.setExposureTargetBias(preview.exposureBias, completionHandler: nil)
            }

            if device.isFocusPointOfInterestSupported, device.focusPointOfInterest != preview.focusPoint {
                device.focusPointOfInterest = preview.focusPoint
            }
            if preview.focusMode == .locked, device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: preview.focusPosition, completionHandler: nil)
            } else if device.focusMode != preview.focusMode, device.isFocusModeSupported(preview.focusMode) {
                device.focusMode = preview.focusMode
            }
        } catch {
            log.error("Could not restore the camera after flash: \(error.localizedDescription, privacy: .public)")
        }
        exposureChanged(on: device)
    }

    func retrySave() {
        queue.async {
            guard !self.actionInFlight, self.pendingShot != nil else { return }
            self.actionInFlight = true
            self.setStatus(.saving)
            self.withPhotosAccess { self.savePendingShot() }
        }
    }

    func discardUnsavedShot() {
        queue.async {
            guard !self.actionInFlight, self.pendingShot != nil else { return }
            self.pendingShot = nil
            self.setStatus(self.session.isRunning && !self.interrupted ? .ready : .interrupted)
        }
    }

    private func savePendingShot() {
        guard let shot = pendingShot else { return }
        setStatus(.saving)
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = shot.filename
        options.contentType = UTType(filenameExtension: "dng")
        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: shot.data, options: options)
            if let location = shot.location { request.location = location }
        } completionHandler: { [weak self] success, error in
            guard let self else { return }
            self.queue.async {
                self.actionInFlight = false
                if success {
                    self.pendingShot = nil
                    self.log.notice("Saved \(shot.filename, privacy: .public) to Photos")
                    self.setStatus(self.interrupted ? .interrupted : .saved(shot.photo))
                } else {
                    if let error {
                        self.log.error("Photos import failed: \(error.localizedDescription, privacy: .public)")
                    }
                    self.setStatus(.saveFailed("The original DNG is still available to retry."))
                }
            }
        }
    }
}

private struct RAWCapture {
    let data: Data
    let width: Int32
    let height: Int32
    let flashFired: Bool
}

private final class RAWCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private enum Failure: Error { case missingRAWData }
    private let metadata: RAWMetadata
    private let completion: (Result<RAWCapture, Error>) -> Void
    private var capture: Result<RAWCapture, Error>?

    init(metadata: RAWMetadata, completion: @escaping (Result<RAWCapture, Error>) -> Void) {
        self.metadata = metadata
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            capture = .failure(error)
        } else if photo.isRawPhoto, let data = photo.fileDataRepresentation(with: metadata) ?? photo.fileDataRepresentation() {
            let dimensions = photo.resolvedSettings.rawPhotoDimensions
            capture = .success(RAWCapture(data: data, width: dimensions.width, height: dimensions.height,
                                          flashFired: photo.resolvedSettings.isFlashEnabled))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            completion(.failure(error))
        } else {
            completion(capture ?? .failure(Failure.missingRAWData))
        }
    }
}
