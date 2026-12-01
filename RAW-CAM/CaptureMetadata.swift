import AVFoundation
import Foundation
import ImageIO

struct CaptureModes {
    let format: RAWFormat
    let exposureLocked: Bool
    let manualFocus: Bool

    func comment(flashFired: Bool) -> String {
        "RAW-CAM | Format: \(format.label) | Exposure: \(exposureLocked ? "Locked" : "Auto")"
            + " | Focus: \(manualFocus ? "Manual" : "AF") | Flash: \(flashFired ? "Fired" : "Did not fire")"
    }

    func filename(sequence: Int, flashFired: Bool) -> String {
        var parts = [String(format: "%04ld", sequence), "RAWCAM", format.label]
        if exposureLocked { parts.append("EL") }
        if manualFocus { parts.append("MF") }
        if flashFired { parts.append("F") }
        return parts.joined(separator: "-") + ".dng"
    }
}

// The camera queue reserves a number once, before the first save attempt.
struct PhotoFileSequence {
    var defaults = UserDefaults.standard

    func reserve() -> Int {
        let reset = defaults.bool(forKey: "resetFileNumbering")
        let number = reset ? 0 : defaults.integer(forKey: "nextPhotoFileNumber")
        defaults.set(number + 1, forKey: "nextPhotoFileNumber")
        if reset { defaults.set(false, forKey: "resetFileNumbering") }
        return number
    }
}

final class RAWMetadata: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    private let modes: CaptureModes
    private let gps: [String: Any]?

    init(modes: CaptureModes, gps: [String: Any]?) {
        self.modes = modes
        self.gps = gps
    }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        let exifKey = kCGImagePropertyExifDictionary as String
        var exif = metadata[exifKey] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifUserComment as String] = modes.comment(flashFired: photo.resolvedSettings.isFlashEnabled)
        metadata[exifKey] = exif
        if let gps {
            let gpsKey = kCGImagePropertyGPSDictionary as String
            let original = metadata[gpsKey] as? [String: Any] ?? [:]
            metadata[gpsKey] = original.merging(gps) { _, added in added }
        }
        return metadata
    }
}
