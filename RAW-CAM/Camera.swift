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

enum PhotoFormat: String, CaseIterable {
    case bayer, proRAW, heic, jpg

    var title: String {
        switch self {
        case .bayer: "Bayer RAW"
        case .proRAW: "Apple ProRAW"
        case .heic: "HEIC"
        case .jpg: "JPEG"
        }
    }

    var label: String {
        switch self {
        case .bayer: "RAW"
        case .proRAW: "ProR"
        case .heic: "HEIC"
        case .jpg: "JPG"
        }
    }

    var fileExtension: String {
        switch self {
        case .bayer, .proRAW: "dng"
        case .heic: "heic"
        case .jpg: "jpg"
        }
    }

    var isRAW: Bool { self == .bayer || self == .proRAW }

    var encoding: (codec: AVVideoCodecType, container: AVFileType)? {
        switch self {
        case .bayer, .proRAW: nil
        case .heic: (.hevc, .heic)
        case .jpg: (.jpeg, .jpg)
        }
    }

    func matchesRAWPixelFormat(_ pixelFormat: OSType) -> Bool {
        switch self {
        case .bayer: AVCapturePhotoOutput.isBayerRAWPixelFormat(pixelFormat)
        case .proRAW: AVCapturePhotoOutput.isAppleProRAWPixelFormat(pixelFormat)
        case .heic, .jpg: false
        }
    }
}

struct SavedPhoto: Equatable {
    let format: PhotoFormat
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
    case saved(SavedPhoto, inPhotos: Bool)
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
    var photoFormat: PhotoFormat = .bayer
    var photoFormats: [PhotoFormat] = []
    var flashEnabled = false
    var flashAvailable = false
    var exposure = Exposure(iso: 0, duration: 0, aperture: 0)
    var manualExposure: Exposure?
    var ev: Double = 0
    var focus: Double?
    var lastTapFocusPoint: CGPoint?
    var adjustingExposure = false
    var adjustingFocus = false

    var exposureIsLocked: Bool { manualExposure != nil }
    var canShoot: Bool { status.canCapture && device != nil && !adjustingExposure && !adjustingFocus }
    var canAdjust: Bool { device != nil && status.canCapture }
    var nextPhotoFormat: PhotoFormat? {
        guard photoFormats.count > 1, let index = photoFormats.firstIndex(of: photoFormat) else { return nil }
        return photoFormats[(index + 1) % photoFormats.count]
    }
    var nextLens: RearLens? {
        guard lenses.count > 1, let lens, let index = lenses.firstIndex(of: lens) else { return nil }
        return lenses[(index + 1) % lenses.count]
    }
}

@MainActor
final class CameraModel: ObservableObject {
    @Published private(set) var state = CameraState()
    let framing = CameraFraming()
    private let engine: CameraEngine

    var session: AVCaptureSession { engine.session }

    init(lockedCaptureFolder: URL? = nil) {
        engine = CameraEngine(lockedCaptureFolder: lockedCaptureFolder)
        engine.onChange = { [weak self] state in
            self?.state = state
        }
    }

    func setActive(_ active: Bool) { engine.setActive(active) }
    func restartPreview() { engine.restartPreview() }
    func setFocusPreview(_ renderer: FocusPreviewRenderer, active: Bool, angle: CGFloat) {
        engine.setFocusPreview(renderer, active: active, angle: angle)
    }
    func setLockedPhotographerCredit(_ credit: String?) { engine.setLockedPhotographerCredit(credit) }
    func cycleLens() { engine.cycleLens() }
    func cyclePhotoFormat() { engine.cyclePhotoFormat() }
    func setFlashEnabled(_ enabled: Bool) { engine.setFlashEnabled(enabled) }
    func toggleAutoExposure() { engine.toggleAutoExposure() }
    func useAutoExposure() { engine.useAutoExposure() }
    func useAutoFocus() { engine.useAutoFocus() }
    func resetSettings() { engine.resetSettings() }
    func resetFileNumbering() { engine.resetFileNumbering() }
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

final class FocusPreviewRenderer: @unchecked Sendable {
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    let receiver: AVSampleBufferVideoRenderer.Receiver

    init(layer: AVSampleBufferDisplayLayer) {
        receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
    }
}

private final class FocusPreviewStream: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    // The delegate and renderer are both accessed on the camera queue.
    var renderer: FocusPreviewRenderer?
    var rotationAngle: CGFloat = 90

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let receiver = renderer?.receiver, sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer), sampleBuffer.numSamples == 1 else { return }
        var sample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sampleBuffer)
        sample.sampleProperties[0].attachments.displayImmediately = true
        if case .cancelledDueToFlushRequiredToResume = receiver.enqueueImmediately(sample) {
            receiver.flush()
        }
    }
}

private final class CameraEngine: @unchecked Sendable {
    let session = AVCaptureSession()
    var onChange: (@MainActor (CameraState) -> Void)?

    private static let photoFormatKey = "preferredPhotoFormat"
    private let queue = DispatchQueue(label: "com.jackmerrell.rawcam.camera", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private let log = Logger(subsystem: "com.jackmerrell.rawcam", category: "Capture")
    private let fileSequence = PhotoFileSequence()
    private let focusOutput = AVCaptureVideoDataOutput()
    private let focusStream = FocusPreviewStream()
    private let lockedCaptureFolder: URL?
    private var lockedPhotographerCredit: String?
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
    private var captureDelegate: PhotoCaptureDelegate?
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

    init(lockedCaptureFolder: URL?) {
        self.lockedCaptureFolder = lockedCaptureFolder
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

    func restartPreview() {
        queue.async {
            guard self.isActive, !self.interrupted, !self.session.isInterrupted,
                  !self.actionInFlight, self.pendingShot == nil, self.pendingReset == nil,
                  self.state.status == .starting || self.state.status == .ready else { return }
            if self.session.isRunning { self.session.stopRunning() }
            self.setStatus(.starting)
            self.startIfAuthorized()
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

            configureFocusOutput()
            lenses[lens] = device
            state.lenses = [lens]
            if configureLens(lens, device: device),
               lockedCaptureFolder == nil,
               let savedValue = UserDefaults.standard.string(forKey: Self.photoFormatKey),
               let format = PhotoFormat(rawValue: savedValue),
               preparePhotoFormat(format, on: device) {
                state.photoFormat = format
            }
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
            if let previous, session.canAddInput(previous) {
                session.addInput(previous)
                applyFocusPreviewConnection()
            }
            else { input = nil }
            session.commitConfiguration()
            return false
        }
        session.addInput(candidate)
        input = candidate
        applyFocusPreviewConnection()
        session.commitConfiguration()
        return true
    }

    private func configureFocusOutput() {
        guard session.canAddOutput(focusOutput) else { return }
        let supportsProRAW = output.isAppleProRAWSupported
        focusOutput.alwaysDiscardsLateVideoFrames = true
        session.beginConfiguration()
        session.addOutput(focusOutput)
        // The focus inset only needs frames when the photographer moves the focus dial.
        if focusOutput.isDeferredStartSupported { focusOutput.isDeferredStartEnabled = true }
        applyFocusPreviewConnection()
        session.commitConfiguration()
        if pixelFormat(for: .bayer) == nil || (supportsProRAW && !output.isAppleProRAWSupported) {
            session.beginConfiguration()
            session.removeOutput(focusOutput)
            session.commitConfiguration()
        } else {
            focusOutput.setSampleBufferDelegate(focusStream, queue: queue)
        }
    }

    func setFocusPreview(_ renderer: FocusPreviewRenderer, active: Bool, angle: CGFloat) {
        queue.async {
            if active {
                if let previous = self.focusStream.renderer, previous !== renderer {
                    previous.receiver.flush()
                }
                self.focusStream.renderer = renderer
                self.focusStream.rotationAngle = angle
            } else {
                guard self.focusStream.renderer === renderer else { return }
                self.focusStream.renderer = nil
                renderer.receiver.flush()
            }
            self.applyFocusPreviewConnection()
        }
    }

    private func applyFocusPreviewConnection() {
        guard let connection = focusOutput.connection(with: .video) else { return }
        let active = focusStream.renderer != nil
        let angle = focusStream.rotationAngle
        if active, connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        if connection.isEnabled != active { connection.isEnabled = active }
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
        state.photoFormats = []
        state.flashAvailable = false
        deviceObservations.removeAll()
    }

    private func pixelFormat(for format: PhotoFormat) -> OSType? {
        output.availableRawPhotoPixelFormatTypes.first(where: format.matchesRAWPixelFormat)
    }

    private func supportsEncoding(codec: AVVideoCodecType, container: AVFileType) -> Bool {
        output.availablePhotoFileTypes.contains(container)
            && output.availablePhotoCodecTypes.contains(codec)
            && output.supportedPhotoCodecTypes(for: container).contains(codec)
    }

    private func refreshPhotoFormats() {
        state.photoFormats = PhotoFormat.allCases.filter { format in
            if let encoding = format.encoding {
                return supportsEncoding(codec: encoding.codec, container: encoding.container)
            }
            return format == .bayer ? pixelFormat(for: .bayer) != nil : output.isAppleProRAWSupported
        }
    }

    private func preparePhotoFormat(_ format: PhotoFormat, on device: AVCaptureDevice) -> Bool {
        guard state.photoFormats.contains(format) else { return false }
        guard format == .proRAW else { return true }
        let available = configureProRAW(on: device)
        refreshPhotoFormats()
        if !available { state.photoFormats.removeAll { $0 == .proRAW } }
        return available
    }

    private func selectPhotoFormat(_ format: PhotoFormat) {
        state.photoFormat = format
        if lockedCaptureFolder == nil {
            UserDefaults.standard.set(format.rawValue, forKey: Self.photoFormatKey)
        }
    }

    func cyclePhotoFormat() {
        queue.async {
            guard self.state.canAdjust, self.session.isRunning, !self.session.isInterrupted,
                  let format = self.state.nextPhotoFormat, let device = self.input?.device else { return }
            if format == .proRAW {
                self.setStatus(.switchingFormat)
            }
            guard self.preparePhotoFormat(format, on: device) else {
                self.setStatus(.failure("\(format.title) is unavailable for this camera setup."))
                return
            }
            self.selectPhotoFormat(format)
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

    func resetFileNumbering() {
        queue.async {
            if self.lockedCaptureFolder == nil { self.fileSequence.reset() }
        }
    }

    func resetSettings() {
        queue.async {
            guard self.state.canAdjust, self.isActive, self.session.isRunning, !self.session.isInterrupted else { return }
            self.requestReset(.all)
        }
    }

    private func requestReset(_ reset: SettingsReset) {
        // A reset supersedes manual adjustments that haven't reached the sensor yet.
        if reset != .autoFocus {
            exposureRevision += 1
            state.adjustingExposure = false
        }
        if reset != .autoExposure {
            focusRevision += 1
            state.adjustingFocus = false
        }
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
        let format = state.photoFormat
        let formatAvailable = preparePhotoFormat(format, on: device)
        refreshFlashAvailability()
        if formatAvailable {
            setStatus(.ready)
        } else {
            state.photoFormat = .bayer
            setStatus(.failure("\(format.title) is unavailable on this lens. Bayer RAW selected."))
        }
    }

    @discardableResult
    private func configureLens(_ lens: RearLens, device: AVCaptureDevice, restoringDefaults: Bool = false) -> Bool {
        let priorManualExposure = state.manualExposure
        let changedDevice = state.device !== device
        exposureRevision += 1
        focusRevision += 1
        state.adjustingFocus = false
        state.adjustingExposure = false
        state.device = device
        state.lens = lens
        state.controls = LensControls(device: device)
        refreshPhotoFormats()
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
                if restoringDefaults {
                    enableAutoExposure(on: device, bias: 0)
                } else {
                    device.exposureMode = .continuousAutoExposure
                }
            }
        }
        if changedDevice { observeDevice(of: device) }
        guard configured else { return false }

        state.focus = nil
        state.lastTapFocusPoint = nil
        state.manualExposure = nil
        updateExposure(device, publishChange: false)
        if restoringDefaults {
            automaticEV = 0
            state.ev = 0
            selectPhotoFormat(.bayer)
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
        guard configure(device, changes: { enableAutoExposure(on: device, bias: Float(bias)) }) else { return }
        state.manualExposure = nil
        state.ev = bias
        updateExposure(device, publishChange: false)
        setStatus(.ready)
    }

    private func enableAutoExposure(on device: AVCaptureDevice, bias: Float) {
        device.exposureMode = .continuousAutoExposure
        // A long manual exposure can leave the preview running at a slower frame cadence.
        if !device.isAutoVideoFrameRateEnabled {
            device.activeVideoMinFrameDuration = .invalid
            device.activeVideoMaxFrameDuration = .invalid
        }
        device.setExposureTargetBias(bias) { [weak self, weak device] _ in
            guard let device else { return }
            self?.exposureChanged(on: device)
        }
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
    private func applyManualExposure(_ requested: Exposure, restoringAfterFlash: Bool = false) -> Bool {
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
                    if !restoringAfterFlash {
                        self.updateExposure(device, publishChange: false)
                        self.state.manualExposure = self.state.exposure
                    }
                    if self.pendingReset == nil { self.publish() }
                    else { self.finishPendingReset() }
                }
            }
        }
        guard applied else { return false }
        exposureRevision = revision
        state.adjustingExposure = true
        if !restoringAfterFlash {
            state.manualExposure = Exposure(iso: iso, duration: time.seconds, aperture: aperture ?? device.lensAperture)
        }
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
                self.state.lastTapFocusPoint = point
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
        if lockedCaptureFolder != nil {
            authorized()
            return
        }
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
            setStatus(.saveFailed("Allow RAW to add photos in Settings, then retry."))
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
        let format = state.photoFormat
        guard !session.isInterrupted, let connection = output.connection(with: .video),
              let device = state.device, device.videoZoomFactor == 1, connection.videoScaleAndCropFactor == 1,
              let settings = photoSettings(for: format) else {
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
        case .bayer, .heic, .jpg:
            settings.photoQualityPrioritization = .speed
        case .proRAW:
            settings.maxPhotoDimensions = output.maxPhotoDimensions
            settings.photoQualityPrioritization = .balanced
        }
        let modes = CaptureModes(format: format, exposureLocked: state.exposureIsLocked, manualFocus: state.focus != nil)
        let photographerCredit = lockedCaptureFolder != nil ? lockedPhotographerCredit : Self.photographerCredit()
        let metadata = PhotoMetadata(modes: modes, gps: gps, photographerCredit: photographerCredit)
        let delegate = PhotoCaptureDelegate(format: format, metadata: metadata) { [weak self] result in
            guard let self else { return }
            self.queue.async { self.captureFinished(result, modes: modes, location: shotLocation?.fix) }
        }
        captureDelegate = delegate
        output.capturePhoto(with: settings, delegate: delegate)
    }

    private func photoSettings(for format: PhotoFormat) -> AVCapturePhotoSettings? {
        if let encoding = format.encoding {
            guard supportsEncoding(codec: encoding.codec, container: encoding.container) else { return nil }
            return AVCapturePhotoSettings(rawPixelFormatType: 0, rawFileType: nil,
                                          processedFormat: [AVVideoCodecKey: encoding.codec],
                                          processedFileType: encoding.container)
        }
        guard let rawPixelFormat = pixelFormat(for: format) else { return nil }
        return AVCapturePhotoSettings(rawPixelFormatType: rawPixelFormat)
    }

    private func captureFinished(_ result: Result<PhotoCapture, Error>, modes: CaptureModes, location: CLLocation?) {
        captureDelegate = nil
        restoreFlashPreview()
        switch result {
        case .success(let capture):
            let filename = lockedCaptureFolder.map {
                LockedPhotoFile(folder: $0, suffix: modes.filenameSuffix(flashFired: capture.flashFired)).url.lastPathComponent
            } ?? modes.filename(sequence: fileSequence.reserve(), flashFired: capture.flashFired)
            let photo = SavedPhoto(format: modes.format, width: capture.width, height: capture.height)
            pendingShot = Shot(data: capture.data, filename: filename, photo: photo, location: location)
            savePendingShot()
        case .failure(let error):
            actionInFlight = false
            log.error("Photo capture failed: \(error.localizedDescription, privacy: .public)")
            setStatus(.failure("The camera couldn’t capture a \(modes.format.label) photo. Try again."))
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
            if preview.manualExposure == nil, device.exposureMode != preview.exposureMode,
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

        if let exposure = preview.manualExposure {
            // Wait for the requested exposure to reach the sensor before accepting another shot.
            applyManualExposure(exposure, restoringAfterFlash: true)
        } else {
            exposureChanged(on: device)
        }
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
        if let lockedCaptureFolder {
            saveLockedShot(shot, in: lockedCaptureFolder)
            return
        }
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = shot.filename
        options.contentType = UTType(filenameExtension: shot.photo.format.fileExtension)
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
                    self.setStatus(self.interrupted ? .interrupted : .saved(shot.photo, inPhotos: true))
                } else {
                    if let error {
                        self.log.error("Photos import failed: \(error.localizedDescription, privacy: .public)")
                    }
                    self.setStatus(.saveFailed("The original photo is still available to retry."))
                }
            }
        }
    }

    private func saveLockedShot(_ shot: Shot, in folder: URL) {
        let file = LockedPhotoFile(url: folder.appendingPathComponent(shot.filename))
        do {
            // Preserve a fallback before handing the file to Photos. PhotoKit removes it on success.
            try shot.data.write(to: file.url, options: .atomic)
        } catch {
            actionInFlight = false
            log.error("Lock Screen capture could not be saved: \(error.localizedDescription, privacy: .public)")
            setStatus(.saveFailed("The original photo is still available to retry."))
            return
        }
        pendingShot = nil

        let access = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard access == .authorized || access == .limited else {
            finishLockedSave(shot.photo, inPhotos: false)
            return
        }
        let photo = shot.photo
        Task {
            let savedToPhotos: Bool
            do {
                try await file.saveToPhotos(named: file.timestampedName)
                savedToPhotos = true
            } catch {
                log.error("Lock Screen Photos save deferred: \(error.localizedDescription, privacy: .public)")
                savedToPhotos = false
            }
            queue.async { self.finishLockedSave(photo, inPhotos: savedToPhotos) }
        }
    }

    private func finishLockedSave(_ photo: SavedPhoto, inPhotos: Bool) {
        actionInFlight = false
        setStatus(interrupted ? .interrupted : .saved(photo, inPhotos: inPhotos))
    }

    static func photographerCredit() -> String? {
        UserDefaults.standard.string(forKey: "photographerCredit")?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setLockedPhotographerCredit(_ credit: String?) {
        queue.async { self.lockedPhotographerCredit = credit }
    }
}

private struct PhotoCapture {
    let data: Data
    let width: Int32
    let height: Int32
    let flashFired: Bool
}

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private enum Failure: Error { case missingPhotoData }
    private let format: PhotoFormat
    private let metadata: PhotoMetadata
    private let completion: (Result<PhotoCapture, Error>) -> Void
    private var capture: Result<PhotoCapture, Error>?

    init(format: PhotoFormat, metadata: PhotoMetadata, completion: @escaping (Result<PhotoCapture, Error>) -> Void) {
        self.format = format
        self.metadata = metadata
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            capture = .failure(error)
        } else if photo.isRawPhoto == format.isRAW, let data = photo.fileDataRepresentation(with: metadata) ?? photo.fileDataRepresentation() {
            let dimensions = format.isRAW ? photo.resolvedSettings.rawPhotoDimensions : photo.resolvedSettings.photoDimensions
            capture = .success(PhotoCapture(data: data, width: dimensions.width, height: dimensions.height,
                                          flashFired: photo.resolvedSettings.isFlashEnabled))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            completion(.failure(error))
        } else {
            completion(capture ?? .failure(Failure.missingPhotoData))
        }
    }
}
