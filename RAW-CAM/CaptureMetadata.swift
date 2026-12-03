import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

struct CaptureModes {
    let format: PhotoFormat
    let exposureLocked: Bool
    let manualFocus: Bool

    private var formatName: String { format == .proRAW ? "ProRAW" : format.label }

    func comment(flashFired: Bool) -> String {
        "RAW | Format: \(formatName) | Exposure: \(exposureLocked ? "Locked" : "Auto")"
            + " | Focus: \(manualFocus ? "Manual" : "AF") | Flash: \(flashFired ? "Fired" : "Did not fire")"
    }

    func filename(sequence: Int, flashFired: Bool) -> String {
        String(format: "%04ld", sequence) + "-" + filenameSuffix(flashFired: flashFired)
    }

    func filenameSuffix(flashFired: Bool) -> String {
        var parts = ["RAW"]
        if format != .bayer { parts.append(formatName) }
        if exposureLocked { parts.append("EL") }
        if manualFocus { parts.append("MF") }
        if flashFired { parts.append("F") }
        return parts.joined(separator: "-") + "." + format.fileExtension
    }
}

struct PhotoFileSequence {
    private static let lock = NSRecursiveLock()
    var defaults = UserDefaults.standard

    func reserve() -> Int {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        // Honor a reset requested in iOS Settings before the app was updated.
        if defaults.bool(forKey: "resetFileNumbering") { reset() }
        let number = defaults.integer(forKey: "nextPhotoFileNumber")
        defaults.set(number + 1, forKey: "nextPhotoFileNumber")
        return number
    }

    func reset() {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        defaults.set(0, forKey: "nextPhotoFileNumber")
        defaults.removeObject(forKey: "resetFileNumbering")
    }
}

struct LockedPhotoFile {
    let url: URL

    init(folder: URL, suffix: String, date: Date = .now) {
        let timestamp = Int64(date.timeIntervalSince1970 * 1_000_000)
        url = folder.appendingPathComponent("\(timestamp)-\(UUID().uuidString)_\(suffix)")
    }

    init(url: URL) { self.url = url }

    var creationDate: Date? {
        guard let timestamp = url.lastPathComponent.split(separator: "-").first.flatMap({ Int64($0) })
        else { return nil }
        return Date(timeIntervalSince1970: Double(timestamp) / 1_000_000)
    }

    func numberedName(sequence: Int) -> String {
        String(format: "%04ld", sequence) + "-" + suffix
    }

    var timestampedName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmssSSS"
        return formatter.string(from: creationDate ?? .now) + "-" + suffix
    }

    var contentType: UTType? {
        let fileExtension = url.pathExtension.lowercased()
        guard PhotoFormat.allCases.contains(where: { $0.fileExtension == fileExtension }) else { return nil }
        return UTType(filenameExtension: fileExtension)
    }

    private var suffix: String {
        String(url.lastPathComponent.split(separator: "_", maxSplits: 1).last ?? "RAW.dng")
    }

    func saveToPhotos(named filename: String) async throws {
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = filename
        options.contentType = contentType
        options.shouldMoveFile = true
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = creationDate
            request.addResource(with: .photo, fileURL: url, options: options)
        }
    }
}

final class PhotoMetadata: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    private let modes: CaptureModes
    private let gps: [String: Any]?
    private let photographerCredit: String?

    init(modes: CaptureModes, gps: [String: Any]?, photographerCredit: String?) {
        self.modes = modes
        self.gps = gps
        self.photographerCredit = photographerCredit
    }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        let exifKey = kCGImagePropertyExifDictionary as String
        var exif = metadata[exifKey] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifUserComment as String] = modes.comment(flashFired: photo.resolvedSettings.isFlashEnabled)
        metadata[exifKey] = exif
        if let photographerCredit, !photographerCredit.isEmpty {
            let tiffKey = kCGImagePropertyTIFFDictionary as String
            var tiff = metadata[tiffKey] as? [String: Any] ?? [:]
            tiff[kCGImagePropertyTIFFArtist as String] = photographerCredit
            metadata[tiffKey] = tiff

            let iptcKey = kCGImagePropertyIPTCDictionary as String
            var iptc = metadata[iptcKey] as? [String: Any] ?? [:]
            iptc[kCGImagePropertyIPTCByline as String] = [photographerCredit]
            metadata[iptcKey] = iptc
        }
        if let gps {
            let gpsKey = kCGImagePropertyGPSDictionary as String
            let original = metadata[gpsKey] as? [String: Any] ?? [:]
            metadata[gpsKey] = original.merging(gps) { _, added in added }
        }
        return metadata
    }
}
