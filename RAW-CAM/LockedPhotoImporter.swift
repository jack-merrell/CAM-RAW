#if !LOCKED_CAMERA_EXTENSION
import LockedCameraCapture
import Photos

actor LockedPhotoImporter {
    static let shared = LockedPhotoImporter()
    private let manager = LockedCameraCaptureManager.shared
    private var importing = Set<URL>()

    func monitor(onError: @MainActor (String) -> Void) async {
        for await update in manager.sessionContentUpdates {
            let folders: [URL]
            switch update {
            case .initial(let urls): folders = urls
            case .added(let url): folders = [url]
            case .removed: continue
            @unknown default: continue
            }

            for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard !Task.isCancelled else { return }
                do {
                    try await importPhotos(from: folder)
                } catch ImportError.photosAccess {
                    await onError("Allow RAW to add photos in Settings, then reopen RAW to finish saving your Lock Screen shots.")
                } catch {
                    await onError("Your Lock Screen photos are still queued. Reopen RAW to retry saving them.")
                }
            }
        }
    }

    private enum ImportError: Error { case photosAccess }

    private func importPhotos(from folder: URL) async throws {
        guard importing.insert(folder).inserted else { return }
        defer { importing.remove(folder) }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                options: .skipsHiddenFiles)
            .map(LockedPhotoFile.init(url:))
            .filter { $0.contentType != nil }
            .sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
        if !files.isEmpty {
            var authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if authorization == .notDetermined {
                authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            }
            guard authorization == .authorized || authorization == .limited else { throw ImportError.photosAccess }
        }

        for photo in files {
            try await photo.saveToPhotos(named: photo.numberedName(sequence: PhotoFileSequence().reserve()))
        }
        try await manager.invalidateSessionContent(at: folder)
    }
}
#endif
