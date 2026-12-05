import Foundation

enum AIProvider: String, CaseIterable, Identifiable, Sendable {
    case openAI, fal, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .fal: "fal.ai"
        case .custom: String(localized: "Custom server")
        }
    }
}

struct AIConfiguration: Equatable, Sendable {
    var provider: AIProvider = .openAI
    var gptModel: GPTImageModel = .sunburst
    var falModel = Self.defaultFalModel
    var customURL = ""
    var customModel = ""
    static let defaultFalModel = "blackforestlabs/flux-3/edit-image"

    var endpoint: URL {
        get throws {
            switch provider {
            case .openAI: return AIImageClient.endpoint
            case .fal:
                let path = falModel.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count >= 2, parts.allSatisfy({ part in
                    !part.isEmpty && part != "." && part != ".." && part.allSatisfy {
                        $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0))
                    }
                }), let url = URL(string: "https://queue.fal.run/" + path) else { throw AIImageError.invalidConfiguration }
                return url
            case .custom:
                guard let url = URL(string: customURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                      Self.allowedCustomURL(url) else { throw AIImageError.invalidConfiguration }
                return url
            }
        }
    }
    var destination: String { (try? endpoint.host) ?? provider.title }

    /// Cleartext is limited to explicitly configured LAN hosts. Public endpoints require HTTPS.
    static func allowedCustomURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil, url.query == nil else { return false }
        if url.scheme == "https" { return true }
        guard url.scheme == "http" else { return false }
        if host == "localhost" || host == "[::1]" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
    }
}
