import AVKit
import Photos
import SwiftUI

@main
struct RawCamApp: App {
    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .preferredColorScheme(.dark)
        }
    }
}

struct CameraScreen: View {
    @StateObject private var camera = CameraModel()
    @StateObject private var photoLocation = PhotoLocation()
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

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            if landscape {
                HStack(spacing: 12) {
                    viewfinder(landscape: true)
                    cameraControls(maxAdjustmentHeight: max(80, geometry.size.height - shutterDiameter - 95))
                        .frame(width: 288)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .zIndex(1)
                }
                .padding(.trailing, 12)
            } else {
                VStack(spacing: 8 - 5 * settingsExpansion) {
                    viewfinder(landscape: false)
                    cameraControls(maxAdjustmentHeight: nil)
                        .padding(.horizontal, 14)
                        .zIndex(1)
                }
                .padding(.bottom, 4)
            }
        }
        .animation(reduceMotion || !showsControls || draggingSettings ? nil : settingsMotion,
                   value: lensApertureRange != nil)
        .background(background.ignoresSafeArea())
        .tint(accent)
        .onCameraCaptureEvent(isEnabled: scenePhase == .active && state.canShoot) { event in
            if event.phase == .ended {
                shoot()
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Permission prompts make the scene inactive.
            photoLocation.setActive(phase == .active)
            if phase == .active { camera.setActive(true) }
            if phase == .background { camera.setActive(false) }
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
        .confirmationDialog("Discard this unsaved DNG?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard DNG", role: .destructive, action: camera.discardUnsavedShot)
        }
        .alert("Photos couldn’t be opened", isPresented: $photosLaunchFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Location access is off", isPresented: $locationAccessBlocked) {
            Button("Open Settings", action: showSettings)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow location access in Settings to add a location to new photos.")
        }
    }

    private func viewfinder(landscape: Bool) -> some View {
        GeometryReader { geometry in
            let ratio: CGFloat = landscape ? 4.0 / 3 : 3.0 / 4
            let width = min(geometry.size.width, geometry.size.height * ratio)
            ZStack {
                CameraPreview(session: camera.session, device: state.device, framing: camera.framing,
                              showsLevel: scenePhase == .active && state.device != nil && state.status != .interrupted,
                              canFocus: state.canAdjust, onFocus: camera.focus,
                              onSettingsDrag: state.controls == nil ? nil : handleSettingsDrag)
                    .opacity(state.device == nil ? 0 : 1)
                if state.status != .starting, state.device == nil || state.status == .interrupted {
                    cameraMessage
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
            } else if state.status == .interrupted {
                Text("Camera interrupted").font(CameraTypography.headline)
                Button("Retry camera") { camera.setActive(true) }.buttonStyle(.glass)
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

    private func cameraControls(maxAdjustmentHeight: CGFloat?) -> some View {
        VStack(spacing: 8) {
            if let controls = state.controls {
                let shape = RoundedRectangle(cornerRadius: controlPillHeight / 2)
                SettingsCardLayout(expansion: settingsExpansion) {
                    GlassEffectContainer(spacing: 8) {
                        adjustmentPanel(controls, maxHeight: maxAdjustmentHeight)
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
                .gesture(SettingsPanGesture(onDrag: handleSettingsDrag))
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
            let open = settingsExpansion + speed * 0.16 >= 0.5
            settleSettings(open: open, speed: speed)
        case .cancelled:
            guard draggingSettings else { return }
            settleSettings(open: settingsGeometry.wasOpen)
        }
    }

    private func settleSettings(open: Bool, speed: CGFloat = 0) {
        let target: CGFloat = open ? 1 : 0
        let remaining = target - settingsExpansion
        let velocity = remaining == 0 ? 0 : min(max(speed / remaining, 0), 1)
        withAnimation(reduceMotion ? nil : .interpolatingSpring(duration: 0.3, bounce: 0.02,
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
        var accessibilitySummary = "\(shutter), \(iso), \(aperture)"
        if state.exposureIsLocked { accessibilitySummary += ", exposure locked" }
        if state.flashEnabled { accessibilitySummary += state.flashAvailable ? ", flash on" : ", flash on, unavailable" }
        return Button {
            settleSettings(open: !showsControls)
        } label: {
            HStack(spacing: 7) {
                if state.exposureIsLocked {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(accent)
                }
                Text(shutter)
                Text(iso)
                Text(aperture)
                if state.flashEnabled {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(state.flashAvailable ? accent : .secondary)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(Double(settingsExpansion) * 180))
            }
            .font(CameraTypography.control)
            .foregroundStyle(showsControls ? accent : .primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .frame(height: controlPillHeight)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: state.flashEnabled)
        .accessibilityLabel(showsControls ? "Hide camera settings" : "Show camera settings")
        .accessibilityValue(accessibilitySummary)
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

    private func adjustmentPanel(_ controls: LensControls, maxHeight: CGFloat?) -> some View {
        let verticalPadding: CGFloat = 12
        return Group {
            if let maxHeight {
                let contentHeight = maxHeight - 2 * verticalPadding
                ViewThatFits(in: .vertical) {
                    adjustmentRows(controls).fixedSize(horizontal: false, vertical: true)
                    ScrollView { adjustmentRows(controls) }
                        .frame(height: contentHeight)
                        .clipped()
                }
                .frame(maxHeight: contentHeight)
            } else {
                adjustmentRows(controls)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, verticalPadding)
        .disabled(!state.canAdjust)
    }

    private func adjustmentRows(_ controls: LensControls) -> some View {
        let exposure = state.manualExposure ?? state.exposure
        return VStack(spacing: 8) {
            SettingsToolbar(
                state: state, controls: controls, camera: camera,
                locationEnabled: photoLocation.isEnabled,
                toggleLocation: { locationAccessBlocked = !photoLocation.toggle() },
                accent: accent, controlPillHeight: controlPillHeight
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
                                accessibilityHint: "Lower values focus nearer. Higher values focus farther.")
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
        String(format: "%+.1f", abs(value) < 0.05 ? 0 : value)
    }

    private func control<Content: View>(reading: String, limits: (minimum: String, maximum: String)? = nil,
                                        endpoints: (near: String, far: String)? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .bottom, spacing: 3) {
            dialLimit(limits?.minimum, symbol: endpoints?.near, isMinimum: true)
            content()
                .frame(maxWidth: .infinity)
                .frame(height: dialHeight)
                .overlay(alignment: .top) {
                    Text(reading)
                        .font(CameraTypography.control)
                        .lineLimit(1)
                        .padding(.top, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            dialLimit(limits?.maximum, symbol: endpoints?.far, isMinimum: false)
        }
    }

    private func dialLimit(_ value: String?, symbol: String?, isMinimum: Bool) -> some View {
        HStack(spacing: 4) {
            if isMinimum {
                Spacer(minLength: 0)
                if let value { Text(value) }
            }
            if let symbol {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .frame(height: focusEndpointHeight)
                    .foregroundStyle(.secondary)
            }
            if !isMinimum {
                if let value { Text(value) }
                Spacer(minLength: 0)
            }
        }
        .font(CameraTypography.control)
        .foregroundStyle(.secondary.opacity(0.7))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(width: dialGutterWidth, height: CameraScale.trackHeight)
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
            statusLine
            shutterButton
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) { photosButton }
                .overlay(alignment: .trailing) { lensButton }
        }
        .frame(maxWidth: .infinity)
    }

    private var photosButton: some View {
        Button {
            guard let url = URL(string: "photos-redirect://") else { return }
            openURL(url) { accepted in photosLaunchFailed = !accepted }
        } label: {
            Image(systemName: "photo.on.rectangle")
                .font(controlFont.weight(.semibold))
                .frame(width: controlPillHeight, height: controlPillHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(state.status == .capturing)
        .accessibilityLabel("Open Photos")
    }

    private var shutterButton: some View {
        let busy = shutterProgress != nil
        let discDiameter = shutterDiameter - 10
        let ringDiameter = shutterDiameter - 5
        let ringOpacity = state.status == .starting ? 0.42 : showsShutterConfirmation && !busy ? 0.8 : 0
        return Button(action: shoot) {
            ZStack {
                Circle()
                    .fill(.white.opacity(busy ? 0.66 : state.canShoot ? 0.96 : 0.42))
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
            }
            .frame(width: shutterDiameter, height: shutterDiameter)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(!state.canShoot)
        .accessibilityLabel("Take RAW photo")
        .accessibilityValue(shutterFeedback)
    }

    private var shutterProgress: String? {
        switch state.status {
        case .starting: "Starting camera"
        case .switching: "Changing lenses"
        case .switchingFormat: "Preparing Apple ProRAW"
        case .resetting: "Restoring camera settings"
        case .capturing: "Capturing"
        case .saving: "Saving to Photos"
        default: nil
        }
    }

    private var shutterFeedback: String {
        if let shutterProgress { return shutterProgress }
        if case .saved(let photo) = state.status, showsShutterConfirmation {
            return "\(photo.summary) saved to Photos"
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
        case .saveFailed(let message):
            VStack(spacing: 4) {
                Text(message).font(CameraTypography.message).multilineTextAlignment(.center)
                HStack {
                    Button("Retry save", action: camera.retrySave)
                    if PHPhotoLibrary.authorizationStatus(for: .addOnly) == .denied {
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
        camera.shoot(location: scenePhase == .active ? photoLocation.locationForShot : nil)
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
    let locationEnabled: Bool
    let toggleLocation: () -> Void
    let accent: Color
    let controlPillHeight: CGFloat

    private let controlFont = Font.caption2

    var body: some View {
        ViewThatFits(in: .horizontal) {
            settingsToolbarRow(compact: false)
            settingsToolbarRow(compact: true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    formatSwitch(compact: true)
                    flashSwitch
                    locationSwitch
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
            formatSwitch(compact: compact)
            flashSwitch
            locationSwitch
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
        Button(action: camera.resetSettings) {
            Image(systemName: "arrow.counterclockwise")
                .font(controlFont.weight(.semibold))
                .frame(width: controlPillHeight, height: controlPillHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Reset all camera settings")
        .accessibilityHint("Selects RAW, turns off the flash, restores autofocus and auto exposure, and sets exposure compensation to zero.")
    }

    private func formatSwitch(compact: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(RAWFormat.allCases, id: \.self) { format in
                let selected = state.rawFormat == format
                Button {
                    camera.selectFormat(format)
                } label: {
                    Text(format.label)
                        .font(CameraTypography.control.weight(.semibold))
                        .foregroundStyle(selected ? accent : .primary)
                        .padding(.horizontal, compact ? 4 : 9)
                        .frame(minWidth: controlPillHeight)
                        .frame(height: controlPillHeight)
                        .background {
                            if selected {
                                Capsule().fill(accent.opacity(0.16)).padding(3)
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(format.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(format == .proRAW && !state.supportsProRAW)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .glassEffect(.regular.interactive())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture format")
        .disabled(!state.canAdjust)
    }

    private var flashSwitch: some View {
        Button {
            camera.setFlashEnabled(!state.flashEnabled)
        } label: {
            Image(systemName: state.flashEnabled ? "bolt.fill" : "bolt.slash")
                .font(controlFont.weight(.semibold))
                .foregroundStyle(state.flashEnabled ? accent : .secondary)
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
        // Fit the controls in the portion of the glass above the pinned readout.
        content
            .scaleEffect(fraction, anchor: .bottom)
            .opacity(fraction * fraction)
    }
}

private struct SettingsCardLayout: Layout {
    var expansion: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let panelProposal = proposedPanelSize(proposal)
        let readout = subviews[1].sizeThatFits(panelProposal)
        let panel = subviews[0].sizeThatFits(panelProposal)
        let fraction = min(max(expansion, 0), 1)
        return CGSize(width: readout.width + (max(readout.width, panel.width) - readout.width) * fraction,
                      height: readout.height + panel.height * fraction)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let panelProposal = proposedPanelSize(proposal)
        let readout = subviews[1].sizeThatFits(panelProposal)
        // The readout stays pinned to the bottom as the glass expands above it.
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.maxY - readout.height),
                          anchor: .bottom, proposal: panelProposal)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.maxY),
                          anchor: .bottom, proposal: panelProposal)
    }

    private func proposedPanelSize(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width?.isFinite == true ? proposal.width : nil, height: nil)
    }
}
