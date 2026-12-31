import Foundation

/// Each recognition result belongs to the crop that started the request.
struct AnnotationOCRState {
    private(set) var text: String?
    private var requestID: UUID?
    var isRecognizing: Bool { requestID != nil }

    mutating func begin() -> UUID {
        let id = UUID()
        requestID = id
        text = nil
        return id
    }

    mutating func invalidate() {
        requestID = nil
        text = nil
    }

    mutating func finish(_ id: UUID, text: String?) -> Bool {
        guard id == requestID else { return false }
        requestID = nil
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.text = text
        }
        return true
    }
}
