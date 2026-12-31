import Foundation

enum FileSearchCommand {
    static let keyword = "file"
    static let prefix = keyword + " "

    static func reserves(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(keyword) == .orderedSame
    }

    static func term(in query: String) -> String? {
        guard let match = query.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
            return nil
        }
        return String(query[match.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct Quicklink: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let urlTemplate: String
    let keyword: String

    init(id: UUID = UUID(), title: String, urlTemplate: String, keyword: String) {
        self.id = id
        self.title = title
        self.urlTemplate = urlTemplate
        self.keyword = keyword
    }
}
