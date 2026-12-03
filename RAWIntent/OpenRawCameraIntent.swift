import AppIntents

struct OpenRawCameraIntent: CameraCaptureIntent {
    struct AppContext: Codable, Sendable {
        let showsGrid: Bool
        let photographerCredit: String?
    }

    static let title: LocalizedStringResource = "Open RAW Camera"

    func perform() async throws -> some IntentResult {
        .result()
    }
}
