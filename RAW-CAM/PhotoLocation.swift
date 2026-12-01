import Combine
import CoreLocation
import CoreMotion
import ImageIO
import simd

final class PhotoLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var isEnabled: Bool

    private static let preferenceKey = "geotagPhotos"
    private let manager = CLLocationManager()
    private let motion = CMMotionManager()
    private var isActive = false
    private var requestingAccess = false
    private var latestLocation: CLLocation?

    override init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.preferenceKey)
        super.init()
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.delegate = self
    }

    var locationForShot: ShotLocation? {
        guard isEnabled, isActive, isAuthorized, let latestLocation, latestLocation.isRecentPhotoLocation else {
            return nil
        }
        let sample = motion.deviceMotion
        let heading = sample.flatMap { sample -> Double? in
            let age = ProcessInfo.processInfo.systemUptime - sample.timestamp
            guard age >= 0, age <= 2,
                  sample.magneticField.accuracy == .medium || sample.magneticField.accuracy == .high else { return nil }
            let gravity = sample.gravity
            let field = sample.magneticField.field
            return ShotLocation.magneticBearing(
                gravity: SIMD3(gravity.x, gravity.y, gravity.z),
                field: SIMD3(field.x, field.y, field.z)
            )
        }
        return ShotLocation(fix: latestLocation, magneticHeading: heading)
    }

    // Returns false if iOS has blocked the permission and the user needs Settings.
    func toggle() -> Bool {
        if isEnabled || isAuthorized {
            setEnabled(!isEnabled)
            updateTracking()
        } else if manager.authorizationStatus == .notDetermined {
            if !requestingAccess {
                requestingAccess = true
                manager.requestWhenInUseAuthorization()
            }
        } else {
            return false
        }
        return true
    }

    func setActive(_ active: Bool) {
        isActive = active
        updateTracking()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if requestingAccess && manager.authorizationStatus != .notDetermined {
            requestingAccess = false
            if isAuthorized { setEnabled(true) }
        } else if isEnabled && !isAuthorized {
            setEnabled(false)
        }
        updateTracking()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isEnabled, isActive, isAuthorized else { return }
        if let location = locations.last(where: { $0.isRecentPhotoLocation }),
           latestLocation.map({ location.timestamp >= $0.timestamp }) ?? true {
            latestLocation = location
        }
    }

    private var isAuthorized: Bool {
        manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
    }

    private func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.preferenceKey)
    }

    private func updateTracking() {
        if isEnabled && isActive && isAuthorized {
            manager.startUpdatingLocation()
            if !motion.isDeviceMotionActive,
               CMMotionManager.availableAttitudeReferenceFrames().contains(.xArbitraryCorrectedZVertical) {
                motion.deviceMotionUpdateInterval = 0.25
                motion.startDeviceMotionUpdates(using: .xArbitraryCorrectedZVertical)
            }
        } else {
            manager.stopUpdatingLocation()
            motion.stopDeviceMotionUpdates()
            latestLocation = nil
        }
    }
}

extension CLLocation {
    var isRecentPhotoLocation: Bool {
        horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid(coordinate)
            && abs(timestamp.timeIntervalSinceNow) <= 30
    }
}

struct ShotLocation {
    let fix: CLLocation
    let magneticHeading: Double?

    var gpsMetadata: [String: Any] {
        let coordinate = fix.coordinate
        var gps: [String: Any] = [
            kCGImagePropertyGPSLatitude as String: abs(coordinate.latitude),
            kCGImagePropertyGPSLatitudeRef as String: coordinate.latitude < 0 ? "S" : "N",
            kCGImagePropertyGPSLongitude as String: abs(coordinate.longitude),
            kCGImagePropertyGPSLongitudeRef as String: coordinate.longitude < 0 ? "W" : "E"
        ]
        if fix.verticalAccuracy >= 0, fix.altitude.isFinite {
            gps[kCGImagePropertyGPSAltitude as String] = abs(fix.altitude)
            gps[kCGImagePropertyGPSAltitudeRef as String] = fix.altitude < 0 ? 1 : 0
        }
        if let magneticHeading {
            gps[kCGImagePropertyGPSImgDirection as String] = magneticHeading
            gps[kCGImagePropertyGPSImgDirectionRef as String] = "M"
        }
        return gps
    }

    static func magneticBearing(gravity: SIMD3<Double>, field: SIMD3<Double>) -> Double? {
        let up = -gravity
        let forward = SIMD3<Double>(0, 0, -1) // The rear camera points out of the back of the device.
        let horizontalForward = forward - dot(forward, up) * up
        let horizontalNorth = field - dot(field, up) * up
        guard length(horizontalForward) >= 0.25, length(horizontalNorth) >= 1 else { return nil }
        let east = cross(horizontalNorth, up)
        let degrees = atan2(dot(horizontalForward, east), dot(horizontalForward, horizontalNorth)) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }
}
