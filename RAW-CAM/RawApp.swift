import AVKit
import LockedCameraCapture
import Photos
import SwiftUI

#if !LOCKED_CAMERA_EXTENSION
@main
struct RawApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var importError: String?

    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .preferredColorScheme(.dark)
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    let defaults = UserDefaults.standard
                    let context = OpenRawCameraIntent.AppContext(
                        showsGrid: defaults.object(forKey: "showsGrid") as? Bool ?? true,
                        photographerCredit: defaults.string(forKey: "photographerCredit")?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    try? await OpenRawCameraIntent.updateAppContext(context)
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    await LockedPhotoImporter.shared.monitor { importError = $0 }
                }
                .alert("Lock Screen Photos", isPresented: Binding(
                    get: { importError != nil }, set: { if !$0 { importError = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(importError ?? "")
                }
        }
    }
}
#endif

struct CameraScreen: View {
    @StateObject private var camera: CameraModel
    @StateObject private var photoLocation = PhotoLocation()
    let lockedSession: LockedCameraCaptureSession?
    @AppStorage("showsGrid") private var showsGrid = true
    @State private var lockedGrid = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmDiscard = false
    @State private var photosLaunchFailed = false
    @State private var locationAccessBlocked = false
    @State private var settingsExpansion: CGFloat = 0
    @State private var draggingSettings = false
    @State private var settingsGeometry = SettingsGeometry()
    @State private var showsShutterConfirmation = false
    @State private var isPreviewing = false
    @State private var previewTimedOut = false
    @State private var previewRetry = 0
    @State private var focusDialIsDragging = false
    @State private var controlRotation: Angle = .zero
    @ScaledMetric(relativeTo: .caption2) private var focusEndpointHeight: CGFloat = 9
    @ScaledMetric(relativeTo: .caption2) private var dialHeight: CGFloat = 46

    private let accent = Color("AccentColor")
    private let controlFont = Font.caption2
    private let controlPillHeight: CGFloat = 44
    private let shutterDiameter: CGFloat = 84
    private let dialGutterWidth: CGFloat = 54
    private let background = Color(red: 0.062, green: 0.067, blue: 0.065)
    private let panel = Color(red: 0.098, green: 0.105, blue: 0.101)
    private let settingsMotion = Animation.timingCurve(0.2, 0.7, 0.25, 1, duration: 0.23)

    private var state: CameraState { camera.state }
    private var lensApertureRange: ClosedRange<Float>? { state.controls?.apertureRange }
    private var showsControls: Bool { settingsExpansion > 0.5 }
    private var isSideways: Bool { controlRotation != .zero }
    private var waitingForPreview: Bool {
        scenePhase == .active && !isPreviewing && (state.status == .starting || state.status == .ready)
    }

    init(lockedSession: LockedCameraCaptureSession? = nil) {
        self.lockedSession = lockedSession
        _camera = StateObject(wrappedValue: CameraModel(lockedCaptureFolder: lockedSession?.sessionContentURL))
    }

    var body: some View {
        VStack(spacing: 5) {
            viewfinder
            cameraControls
                .padding(.horizontal, 14)
                .zIndex(1)
        }
        .padding(.bottom, 4)
        .statusBarHidden(isSideways)
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            updateControlRotation()
        }
        .onDisappear { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            updateControlRotation()
        }
        .animation(reduceMotion || !showsControls || draggingSettings ? nil : settingsMotion,
                   value: lensApertureRange != nil)
        .background(background.ignoresSafeArea())
        .contentShape(Rectangle())
        .gesture(SettingsPanGesture(onDrag: state.controls == nil ? nil : handleSettingsDrag))
        .tint(accent)
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Permission prompts make the scene inactive.
            if lockedSession == nil { photoLocation.setActive(phase == .active) }
            if phase == .active {
                previewTimedOut = false
                camera.setActive(true)
            }
            if phase == .background {
                focusDialIsDragging = false
                camera.setActive(false)
            }
        }
        .task(id: waitingForPreview ? previewRetry : nil) {
            guard waitingForPreview else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            camera.restartPreview()
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            previewTimedOut = true
        }
        .task {
            guard lockedSession != nil else { return }
            camera.setActive(true)
            guard let context = try? await OpenRawCameraIntent.appContext else { return }
            lockedGrid = context.showsGrid
            camera.setLockedPhotographerCredit(context.photographerCredit)
        }
        .task(id: state.status) {
            guard case .saved = state.status else {
                showsShutterConfirmation = false
                return
            }
            showsShutterConfirmation = true
            try? await Task.sleep(for: .milliseconds(320))
            if !Task.isCancelled { showsShutterConfirmation = false }
        }
        .confirmationDialog("Discard this unsaved photo?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard photo", role: .destructive, action: camera.discardUnsavedShot)
        }
        .alert(lockedSession == nil ? "Photos couldn’t be opened" : "RAW couldn’t be opened",
               isPresented: $photosLaunchFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Location access is off", isPresented: $locationAccessBlocked) {
            Button("Open Settings", action: showSettings)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow location access in Settings to add a location to new photos.")
        }
    }

    private func updateControlRotation() {
        let angle: Angle
        switch UIDevice.current.orientation {
        case .portrait: angle = .zero
        case .landscapeLeft: angle = .degrees(90)
        case .landscapeRight: angle = .degrees(-90)
        default: return
        }
        guard angle != controlRotation else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            controlRotation = angle
        }
    }

    private var viewfinder: some View {
        GeometryReader { geometry in
            let ratio: CGFloat = 3.0 / 4
            let width = min(geometry.size.width, geometry.size.height * ratio)
            ZStack {
                CameraPreview(session: camera.session, device: state.device, framing: camera.framing,
                              showsGrid: lockedSession == nil ? showsGrid : lockedGrid,
                              showsLevel: scenePhase == .active && state.device != nil && state.status != .interrupted,
                              magnifiesFocus: focusDialIsDragging && showsControls && !draggingSettings && state.canAdjust,
                              lastTapFocusPoint: state.lastTapFocusPoint, reduceMotion: reduceMotion,
                              canFocus: state.canAdjust, onFocus: camera.focus,
                              onPreviewingChanged: { previewing in
                                  isPreviewing = previewing
                                  if previewing { previewTimedOut = false }
                              },
                              configureFocusPreview: camera.setFocusPreview)
                    .onCameraCaptureEvent(isEnabled: lockedSession != nil || (scenePhase == .active && state.canShoot)) { event in
                        if event.phase == .ended && state.canShoot && !waitingForPreview { shoot() }
                    }
                    .opacity(state.device == nil ? 0 : 1)
                if state.device == nil, state.status != .starting, state.status != .interrupted {
                    cameraMessage
                        .frame(maxWidth: isSideways ? 220 : nil)
                        .rotationEffect(controlRotation)
                } else if isSideways {
                    statusLine
                        .frame(maxWidth: 240)
                        .rotationEffect(controlRotation)
                }
            }
            .frame(width: width, height: max(width / ratio, 0))
            .background(state.device == nil ? panel : .black)
            .clipped()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("Camera viewfinder")
        }
    }

    private var cameraMessage: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            if state.status == .cameraPermission {
                Text("Camera access is off").font(CameraTypography.headline)
                Button("Open Settings", action: showSettings).buttonStyle(.glass)
            } else {
                Text("Bayer RAW unavailable").font(CameraTypography.headline)
                #if targetEnvironment(simulator)
                Text("Connect an iPhone to take RAW photos.")
                    .foregroundStyle(.secondary)
                #else
                Text("This camera setup does not expose Bayer RAW capture.")
                    .foregroundStyle(.secondary)
                #endif
            }
        }
        .font(CameraTypography.message)
        .padding(16)
        .multilineTextAlignment(.center)
    }

    private var cameraControls: some View {
        VStack(spacing: 8) {
            if let controls = state.controls {
                let shape = RoundedRectangle(cornerRadius: controlPillHeight / 2)
                SettingsCardLayout(expansion: settingsExpansion, readoutHeight: controlPillHeight) {
                    GlassEffectContainer(spacing: 8) {
                        adjustmentPanel(controls)
                    }
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        settingsGeometry.panelHeight = $0
                    }
                    .modifier(SettingsControlsMotion(expansion: settingsExpansion))
                    .allowsHitTesting(settingsExpansion == 1 && !draggingSettings)
                    .accessibilityHidden(settingsExpansion != 1 || draggingSettings)
                    exposureReadout
                }
                .clipShape(shape)
                .contentShape(shape)
                .glassEffect(.regular.interactive(), in: shape)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    settingsGeometry.cardHeight = $0
                }
            }
            GlassEffectContainer(spacing: 8) {
                shutterRow
            }
        }
    }

    private func handleSettingsDrag(_ event: SettingsDragEvent) {
        switch event {
        case .began:
            settingsGeometry.wasOpen = showsControls
            let expansion = settingsGeometry.presentedExpansion(readoutHeight: controlPillHeight) ?? settingsExpansion
            withTransaction(Transaction(animation: nil)) {
                settingsExpansion = expansion
                draggingSettings = true
            }
        case .moved(let delta):
            guard draggingSettings else { return }
            settingsExpansion = min(max(settingsExpansion - delta / settingsGeometry.travel, 0), 1)
        case .ended(let velocity):
            guard draggingSettings else { return }
            let speed = -velocity / settingsGeometry.travel
            let open = settingsExpansion + speed * 0.19 >= 0.5
            settleSettings(open: open, speed: speed)
        case .cancelled:
            guard draggingSettings else { return }
            settleSettings(open: settingsGeometry.wasOpen)
        }
    }

    private func settleSettings(open: Bool, speed: CGFloat = 0) {
        if !open { focusDialIsDragging = false }
        let target: CGFloat = open ? 1 : 0
        let remaining = target - settingsExpansion
        let velocity = abs(remaining) < 0.01 ? 0 : min(max(speed / remaining, -3), 5)
        withAnimation(reduceMotion ? nil : .interpolatingSpring(duration: 0.27, bounce: 0.04,
                                                              initialVelocity: Double(velocity))) {
            settingsExpansion = target
            draggingSettings = false
        }
    }

    private var exposureReadout: some View {
        let exposure = state.manualExposure ?? state.exposure
        let shutter = shutterLabel(exposure.duration)
        let iso = isoLabel(exposure.iso)
        let aperture = apertureLabel(exposure.aperture)
        let locationEnabled = lockedSession == nil && photoLocation.isEnabled
        var accessibilitySummary = "\(state.photoFormat.title), \(shutter), \(iso), \(aperture)"
        if state.flashEnabled { accessibilitySummary += state.flashAvailable ? ", flash on" : ", flash on, unavailable" }
        if locationEnabled { accessibilitySummary += ", photo location on" }
        if state.exposureIsLocked { accessibilitySummary += ", exposure locked" }
        return Button {
            settleSettings(open: !showsControls)
        } label: {
            HStack(spacing: 12) {
                readoutText(state.photoFormat.label)
                    .foregroundStyle(accent)
                if state.flashEnabled {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(state.flashAvailable ? accent : .secondary)
                        .rotationEffect(controlRotation)
                        .accessibilityHidden(true)
                }
                if locationEnabled {
                    Image(systemName: "location.fill")
                        .foregroundStyle(accent)
                        .rotationEffect(controlRotation)
                        .accessibilityHidden(true)
                }
                if state.exposureIsLocked {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(accent)
                        .rotationEffect(controlRotation)
                        .accessibilityHidden(true)
                }
                Group {
                    readoutText(shutter)
                    readoutText(iso)
                    readoutText(aperture)
                }
                .foregroundStyle(state.exposureIsLocked ? accent : .white)
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(Double(settingsExpansion) * 180) + controlRotation)
                    .foregroundStyle(accent)
                    .opacity(0.6 + 0.4 * settingsExpansion)
            }
            .font(CameraTypography.control)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 16)
            .frame(height: controlPillHeight)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: state.flashEnabled)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: locationEnabled)
        .accessibilityLabel(showsControls ? "Hide camera settings" : "Show camera settings")
        .accessibilityValue(accessibilitySummary)
    }

    private func readoutText(_ value: String) -> some View {
        Text(value)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: isSideways ? controlPillHeight - 5 : nil)
            .rotationEffect(controlRotation)
    }

    @ViewBuilder
    private var lensButton: some View {
        if let lens = state.lens, let nextLens = state.nextLens {
            Button(action: camera.cycleLens) {
                Text(lens.label)
                    .font(CameraTypography.control.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 4)
                    .rotationEffect(controlRotation)
                    .frame(width: controlPillHeight, height: controlPillHeight)
                    .background { Circle().fill(accent.opacity(0.16)).padding(3) }
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .disabled(!state.canAdjust)
            .accessibilityLabel("Camera lens")
            .accessibilityValue(lens.title)
            .accessibilityHint("Switches to \(nextLens.title).")
        }
    }

    private func adjustmentPanel(_ controls: LensControls) -> some View {
        adjustmentRows(controls)
            .padding(.horizontal, 4)
            .padding(.vertical, 12)
            .disabled(!state.canAdjust)
    }

    private func adjustmentRows(_ controls: LensControls) -> some View {
        let exposure = state.manualExposure ?? state.exposure
        return VStack(spacing: 8) {
            SettingsToolbar(
                state: state, controls: controls, camera: camera,
                isLockedCapture: lockedSession != nil,
                locationEnabled: photoLocation.isEnabled,
                toggleLocation: { locationAccessBlocked = !photoLocation.toggle() },
                accent: accent, controlPillHeight: controlPillHeight, rotation: controlRotation
            )
                .padding(.horizontal, 9)

            if controls.ev.lowerBound < controls.ev.upperBound {
                let ev = evLabel(state.ev)
                control(reading: state.exposureIsLocked ? "EV –" : "EV \(ev)",
                        limits: (evLabel(controls.ev.lowerBound), evLabel(controls.ev.upperBound))) {
                    CameraScale(title: "Exposure compensation", value: Binding(get: { state.ev }, set: camera.setEV),
                                range: controls.ev, step: 1.0 / 3,
                                reading: state.exposureIsLocked ? "Exposure locked" : "\(ev) EV",
                                resetLabel: "Reset exposure compensation", onReset: { camera.setEV(0) })
                }
                .disabled(state.exposureIsLocked)
            }
            if controls.canSetExposure {
                control(reading: shutterLabel(exposure.duration),
                        limits: (shutterLabel(controls.shutter.upperBound), shutterLabel(controls.shutter.lowerBound))) {
                    exposureScale("Shutter speed", value: exposure.duration, stops: controls.shutterStops,
                                  reading: shutterLabel(exposure.duration), set: camera.setShutter)
                }
                control(reading: isoLabel(exposure.iso),
                        limits: (isoValueLabel(Float(controls.iso.lowerBound)), isoValueLabel(Float(controls.iso.upperBound)))) {
                    exposureScale("ISO", value: Double(exposure.iso), stops: controls.isoStops,
                                  reading: isoLabel(exposure.iso), set: camera.setISO)
                }
            }
            if controls.canSetFocus {
                control(reading: state.focus == nil ? "AF" : "MF",
                        endpoints: (near: "camera.macro", far: "mountain.2")) {
                    CameraScale(title: "Manual focus",
                                value: Binding(get: { state.focus ?? Double(state.device?.lensPosition ?? 0.5) },
                                               set: camera.setFocus),
                                range: 0...1,
                                reading: state.focus.map { "Manual focus, position \(String(format: "%.2f", $0))" } ?? "Autofocus",
                                resetLabel: "Return to autofocus", onReset: camera.useAutoFocus,
                                accessibilityHint: "Lower values focus nearer. Higher values focus farther.",
                                onEditingChanged: { focusDialIsDragging = $0 })
                }
            }
            if let range = controls.apertureRange {
                control(reading: apertureLabel(exposure.aperture),
                        limits: (apertureLabel(range.lowerBound), apertureLabel(range.upperBound))) {
                    exposureScale("Aperture", value: Double(exposure.aperture), stops: controls.apertureStops,
                                  reading: apertureLabel(exposure.aperture), continuous: true,
                                  set: { camera.setAperture(Float($0)) })
                }
                .transition(.opacity)
            }
        }
    }

    private func evLabel(_ value: Double) -> String {
        let normalized: Double = abs(value) < 0.05 ? 0 : value
        return String(format: "%+.1f", normalized)
    }

    private func control<Content: View>(reading: String, limits: (minimum: String, maximum: String)? = nil,
                                        endpoints: (near: String, far: String)? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: isSideways ? .center : .bottom, spacing: 3) {
            dialLimit(limits?.minimum, symbol: endpoints?.near, isMinimum: true)
                .overlay(alignment: .leading) {
                    if isSideways {
                        dialReading(reading)
                            .frame(width: dialHeight - 4)
                            .rotationEffect(controlRotation)
                            .frame(width: 19)
                    }
                }
            content()
                .frame(maxWidth: .infinity)
                .frame(height: dialHeight)
                .overlay(alignment: .top) {
                    if !isSideways { dialReading(reading).padding(.top, 5) }
                }
            dialLimit(limits?.maximum, symbol: endpoints?.far, isMinimum: false)
        }
    }

    private func dialReading(_ reading: String) -> some View {
        Text(reading)
            .font(CameraTypography.control)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func dialLimit(_ value: String?, symbol: String?, isMinimum: Bool) -> some View {
        Group {
            if let value {
                Text(value)
                    .font(CameraTypography.control)
                    .foregroundStyle(.secondary.opacity(0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: isSideways ? dialHeight - 4 : nil)
            } else if let symbol {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .frame(height: focusEndpointHeight)
                    .foregroundStyle(.secondary)
            }
        }
        .rotationEffect(controlRotation)
        .frame(width: isSideways ? 22 : nil)
        .frame(width: dialGutterWidth, height: CameraScale.trackHeight,
               alignment: isMinimum ? .trailing : .leading)
        .accessibilityHidden(true)
    }

    private func exposureScale(_ title: String, value: Double, stops: [Double], reading: String,
                               continuous: Bool = false,
                               set: @escaping (Double) -> Void) -> some View {
        let last = max(stops.count - 1, 0)
        let position = continuous ? ExposureStops.aperturePosition(value, in: stops) :
            Double(stops.indices.min { abs(log2(stops[$0] / value)) < abs(log2(stops[$1] / value)) } ?? 0)
        let binding = Binding<Double>(get: { position }, set: { position in
            set(continuous ? ExposureStops.apertureValue(at: position, in: stops) : stops[Int(position)])
        })
        return CameraScale(title: title, value: binding, range: 0...Double(last), step: continuous ? nil : 1,
                           notchStep: 1, notchSpacing: continuous ? 18 : 10,
                           reading: reading, resetLabel: "Return to auto exposure", onReset: camera.useAutoExposure)
    }

    private var shutterRow: some View {
        VStack(spacing: 4) {
            if !isSideways { statusLine }
            shutterButton
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) { photosButton }
                .overlay(alignment: .trailing) { lensButton }
        }
        .frame(maxWidth: .infinity)
    }

    private var photosButton: some View {
        Button {
            if let lockedSession {
                Task {
                    do {
                        try await lockedSession.openApplication(for: NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture))
                    } catch {
                        photosLaunchFailed = true
                    }
                }
                return
            }
            guard let url = URL(string: "photos-redirect://") else { return }
            openURL(url) { accepted in photosLaunchFailed = !accepted }
        } label: {
            Image(systemName: lockedSession == nil ? "photo.on.rectangle" : "lock.open")
                .font(controlFont.weight(.semibold))
                .rotationEffect(controlRotation)
                .frame(width: controlPillHeight, height: controlPillHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(state.status == .capturing || (lockedSession != nil && state.status == .saving))
        .accessibilityLabel(lockedSession == nil ? "Open Photos" : "Open RAW")
    }

    private var shutterButton: some View {
        let isInterrupted = state.status == .interrupted || (waitingForPreview && previewTimedOut)
        let busy = shutterProgress != nil
        let discDiameter = shutterDiameter - 10
        let ringDiameter = shutterDiameter - 5
        let ringOpacity = !isInterrupted && (state.status == .starting || waitingForPreview)
            ? 0.42 : showsShutterConfirmation && !busy ? 0.8 : 0
        let discOpacity = isInterrupted ? 0.16 : busy ? 0.66 : state.canShoot ? 0.96 : 0.42
        return Button {
            if waitingForPreview && previewTimedOut {
                previewTimedOut = false
                previewRetry += 1
                camera.restartPreview()
            } else if isInterrupted {
                camera.setActive(true)
            } else {
                shoot()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(.white.opacity(discOpacity))
                    .frame(width: discDiameter, height: discDiameter)
                    .scaleEffect(busy && !reduceMotion ? 0.92 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: busy)

                Circle()
                    .strokeBorder(accent, lineWidth: 1.5)
                    .frame(width: ringDiameter, height: ringDiameter)
                    .opacity(ringOpacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: ringOpacity > 0 ? 0.1 : 0.28),
                               value: ringOpacity)
                    .accessibilityHidden(true)

                Image(systemName: "pause.fill")
                    .font(.system(size: 12, weight: .medium))
                    .rotationEffect(controlRotation)
                    .foregroundStyle(accent)
                    .opacity(isInterrupted ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(width: shutterDiameter, height: shutterDiameter)
            .contentShape(.circle)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isInterrupted)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled((!state.canShoot || waitingForPreview) && !isInterrupted)
        .accessibilityLabel(isInterrupted ? "Retry camera" : "Take photo")
        .accessibilityValue(isInterrupted ? "Camera interrupted" : shutterFeedback)
    }

    private var shutterProgress: String? {
        if waitingForPreview { return previewTimedOut ? nil : "Starting camera" }
        return switch state.status {
        case .starting: "Starting camera"
        case .switching: "Changing lenses"
        case .switchingFormat: "Preparing Apple ProRAW"
        case .resetting: "Restoring camera settings"
        case .capturing: "Capturing"
        case .saving: lockedSession == nil ? "Saving to Photos" : "Saving photo"
        default: nil
        }
    }

    private var shutterFeedback: String {
        if let shutterProgress { return shutterProgress }
        if case .saved(let photo, let inPhotos) = state.status, showsShutterConfirmation {
            return inPhotos ? "\(photo.summary) saved to Photos" : "\(photo.summary) saved. Open RAW to add it to Photos."
        }
        return ""
    }

    @ViewBuilder
    private var statusLine: some View {
        switch state.status {
        case .photosPermission:
            Button("Allow saving in Settings", action: showSettings).font(CameraTypography.control).buttonStyle(.glass)
        case .flashUnavailable:
            Text("Flash is unavailable. Turn it off to take a photo.")
                .font(CameraTypography.message)
                .multilineTextAlignment(.center)
        case .failure(let message):
            Text(message).font(CameraTypography.message).multilineTextAlignment(.center)
        case .saved(_, inPhotos: false):
            Text("Open RAW to finish saving to Photos.")
                .font(CameraTypography.message)
                .multilineTextAlignment(.center)
        case .saveFailed(let message):
            VStack(spacing: 4) {
                Text(message).font(CameraTypography.message).multilineTextAlignment(.center)
                HStack {
                    Button("Retry save", action: camera.retrySave)
                    if lockedSession == nil, PHPhotoLibrary.authorizationStatus(for: .addOnly) == .denied {
                        Button("Settings", action: showSettings)
                    }
                    Button("Discard", role: .destructive) { confirmDiscard = true }
                }
                .font(CameraTypography.control)
                .buttonStyle(.glass)
            }
        default:
            EmptyView()
        }
    }

    private func showSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private func shoot() {
        camera.shoot(location: lockedSession == nil && scenePhase == .active ? photoLocation.locationForShot : nil)
    }

    private func shutterLabel(_ duration: Double) -> String {
        guard duration.isFinite, duration > 0 else { return "–" }
        if duration >= 0.375 { return String(format: "%.2gs", duration) }
        return "1/\(Int((1 / duration).rounded()))s"
    }

    private func isoLabel(_ iso: Float) -> String {
        "ISO \(isoValueLabel(iso))"
    }

    private func isoValueLabel(_ iso: Float) -> String {
        iso.isFinite && iso > 0 ? String(Int(iso.rounded())) : "–"
    }

    private func apertureLabel(_ aperture: Float) -> String {
        aperture.isFinite && aperture > 0 ? String(format: "ƒ/%.3g", aperture) : "ƒ/–"
    }
}

private struct SettingsToolbar: View {
    let state: CameraState
    let controls: LensControls
    let camera: CameraModel
    let isLockedCapture: Bool
    let locationEnabled: Bool
    let toggleLocation: () -> Void
    let accent: Color
    let controlPillHeight: CGFloat
    let rotation: Angle

    private let controlFont = Font.caption2

    var body: some View {
        ViewThatFits(in: .horizontal) {
            settingsToolbarRow(compact: false)
            settingsToolbarRow(compact: true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    formatButton
                    flashSwitch
                    if !isLockedCapture { locationSwitch }
                }
                HStack(spacing: 6) {
                    exposureLockButton
                    Spacer(minLength: 0)
                    resetButton
                }
            }
        }
    }

    private func settingsToolbarRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            formatButton
            flashSwitch
            if !isLockedCapture { locationSwitch }
            exposureLockButton
            Spacer(minLength: 0)
            resetButton
        }
    }

    private var locationSwitch: some View {
        Button(action: toggleLocation) {
            Image(systemName: locationEnabled ? "location.fill" : "location")
                .font(controlFont.weight(.semibold))
                .foregroundStyle(locationEnabled ? accent : .secondary)
                .rotationEffect(rotation)
                .frame(width: controlPillHeight, height: controlPillHeight)
                .background {
                    if locationEnabled {
                        Circle().fill(accent.opacity(0.16)).padding(3)
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Photo location")
        .accessibilityValue(locationEnabled ? "On" : "Off")
        .accessibilityHint("Adds your location to new photos when available.")
    }

    private var exposureLockButton: some View {
        let isLocked = state.exposureIsLocked
        return Button(action: camera.toggleAutoExposure) {
            Image(systemName: isLocked ? "lock.fill" : "lock.open")
                .font(controlFont.weight(.semibold))
                .foregroundStyle(isLocked ? accent : .secondary)
                .rotationEffect(rotation)
                .frame(width: controlPillHeight, height: controlPillHeight)
                .background {
                    if isLocked {
                        Circle().fill(accent.opacity(0.16)).padding(3)
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(!controls.canSetExposure && !isLocked)
        .accessibilityLabel("Exposure lock")
        .accessibilityValue(isLocked ? "Locked" : "Automatic")
        .accessibilityHint(isLocked ? "Returns to automatic exposure." : "Locks the current exposure.")
    }

    private var resetButton: some View {
        let resetNumbering: (() -> Void)? = isLockedCapture ? nil : { camera.resetFileNumbering() }
        return CameraResetButton(size: controlPillHeight, rotation: rotation, resetCamera: camera.resetSettings,
                                 resetFileNumbering: resetNumbering)
    }

    private var formatButton: some View {
        let nextFormat = state.nextPhotoFormat
        return Button(action: camera.cyclePhotoFormat) {
            Text(state.photoFormat.label)
                .font(CameraTypography.control.weight(.semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, 4)
                .rotationEffect(rotation)
                .frame(width: controlPillHeight, height: controlPillHeight)
                .background { Circle().fill(accent.opacity(0.16)).padding(3) }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(!state.canAdjust || nextFormat == nil)
        .accessibilityLabel("Capture format")
        .accessibilityValue(state.photoFormat.title)
        .accessibilityHint(nextFormat.map { "Switches to \($0.title)." } ?? "")
    }

    private var flashSwitch: some View {
        Button {
            camera.setFlashEnabled(!state.flashEnabled)
        } label: {
            Image(systemName: state.flashEnabled ? "bolt.fill" : "bolt.slash")
                .font(controlFont.weight(.semibold))
                .foregroundStyle(state.flashEnabled ? accent : .secondary)
                .rotationEffect(rotation)
                .frame(width: controlPillHeight, height: controlPillHeight)
                .background {
                    if state.flashEnabled {
                        Circle().fill(accent.opacity(0.16)).padding(3)
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(!state.canAdjust || (!state.flashAvailable && !state.flashEnabled))
        .accessibilityLabel("Flash")
        .accessibilityValue(state.flashEnabled ? (state.flashAvailable ? "On" : "On, unavailable") : "Off")
    }
}

private struct CameraResetButton: View {
    let size: CGFloat
    let rotation: Angle
    let resetCamera: () -> Void
    let resetFileNumbering: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmsFileReset = false
    @State private var resetCount = 0
    @State private var highlightsReset = false
    private let spinDuration = 0.22

    var body: some View {
        Button {
            highlightsReset = true
            resetCount += 1
            resetCamera()
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(highlightsReset ? Color("AccentColor") : Color.primary)
                .rotationEffect(.degrees(-360 * Double(resetCount)))
                .animation(reduceMotion ? nil : .timingCurve(0.12, 0.64, 0.22, 1, duration: spinDuration),
                           value: resetCount)
                .rotationEffect(rotation)
                .frame(width: size, height: size)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .task(id: resetCount) {
            guard highlightsReset else { return }
            try? await Task.sleep(for: .seconds(spinDuration))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                highlightsReset = false
            }
        }
        .contextMenu {
            if resetFileNumbering != nil {
                Button("Reset File Numbering", systemImage: "number") {
                    confirmsFileReset = true
                }
            }
        }
        .alert("Reset file numbering?", isPresented: $confirmsFileReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset") { resetFileNumbering?() }
        } message: {
            Text("The next photo starts at 0000. Existing photos keep their filenames.")
        }
        .accessibilityLabel("Reset all camera settings")
        .accessibilityHint("Restores the default camera settings.")
        .accessibilityActions {
            if resetFileNumbering != nil {
                Button("Reset File Numbering") { confirmsFileReset = true }
            }
        }
    }
}

private enum CameraTypography {
    static let control = Font.system(.caption2, design: .monospaced)
    static let message = Font.system(.caption, design: .monospaced)
    static let headline = Font.system(.headline, design: .monospaced)
}

private final class SettingsGeometry {
    var cardHeight: CGFloat = 0
    var panelHeight: CGFloat = 0
    var wasOpen = false

    var travel: CGFloat { panelHeight > 0 ? panelHeight : 240 }

    func presentedExpansion(readoutHeight: CGFloat) -> CGFloat? {
        guard cardHeight >= readoutHeight, panelHeight > 0 else { return nil }
        return min(max((cardHeight - readoutHeight) / panelHeight, 0), 1)
    }
}

private struct SettingsControlsMotion: ViewModifier, Animatable {
    var expansion: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func body(content: Content) -> some View {
        let fraction = min(max(expansion, 0), 1)
        content
            .scaleEffect(x: 0.6 + 0.4 * settingsWidthFraction(fraction), y: 1, anchor: .bottom)
            .mask {
                GeometryReader { geometry in
                    let visible = geometry.size.height * fraction
                    let fade = min(18, visible / 2, geometry.size.height - visible)
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                        Rectangle().fill(.white).frame(height: visible - fade)
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .opacity(min(fraction * 2.4, 1))
    }
}

// Give the controls horizontal room early while the glass follows the full vertical pull.
private func settingsWidthFraction(_ expansion: CGFloat) -> CGFloat {
    let remaining = 1 - expansion
    return 1 - remaining * remaining * remaining
}

private struct SettingsCardLayout: Layout {
    var expansion: CGFloat
    var readoutHeight: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let panelProposal = proposedPanelSize(proposal)
        let readout = subviews[1].sizeThatFits(panelProposal)
        let panel = subviews[0].sizeThatFits(panelProposal)
        let fraction = min(max(expansion, 0), 1)
        return CGSize(width: readout.width + (max(readout.width, panel.width) - readout.width) * settingsWidthFraction(fraction),
                      height: readoutHeight + panel.height * fraction)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let panelProposal = proposedPanelSize(proposal)
        // The readout stays pinned to the bottom as the glass expands above it.
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.maxY - readoutHeight),
                          anchor: .bottom, proposal: panelProposal)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.maxY),
                          anchor: .bottom, proposal: panelProposal)
    }

    private func proposedPanelSize(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width?.isFinite == true ? proposal.width : nil, height: nil)
    }
}
