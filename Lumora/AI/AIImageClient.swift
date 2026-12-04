import Foundation

enum AIImageError: LocalizedError {
    case missingKey, invalidPrompt, invalidImage, invalidConfiguration, authentication, rateLimit, rejected, server, transport
    case customTimeout, customGatewayTimeout
    var errorDescription: String? {
        switch self {
        case .missingKey: String(localized: "Add the selected provider’s API key in AI settings.")
        case .invalidConfiguration: String(localized: "Check the model and endpoint in AI settings. Use HTTPS, or HTTP for a local network address.")
        case .invalidPrompt: String(localized: "Enter an instruction of up to 32,000 characters.")
        case .invalidImage: String(localized: "The AI service did not return a usable image.")
        case .authentication: String(localized: "Check your API key and access to the selected image model.")
        case .rateLimit: String(localized: "The API limit or credit balance has been reached. Check your provider account before trying again.")
        case .rejected: String(localized: "The image service could not accept this request. Try a different instruction or model.")
        case .server: String(localized: "The image service is temporarily unavailable. Please try again later.")
        case .transport: String(localized: "The request could not be completed. Check your connection. If it was already sent, the provider may still charge for it.")
        case .customTimeout: String(localized: "Lumora stopped waiting for the custom server. The edit may still be running there. Check the server before retrying.")
        case .customGatewayTimeout: String(localized: "The custom server returned HTTP 504. Check the gateway’s timeout and whether the edit is still running before retrying.")
        }
    }
}

enum GPTImageModel: String, CaseIterable, Identifiable, Sendable {
    case sunburst = "gpt-image-2.6-sunburst"
    case flare = "gpt-image-2.6-flare"
    case image2 = "gpt-image-2"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sunburst: "GPT Image 2.6 · Sunburst"
        case .flare: "GPT Image 2.6 · Flare"
        case .image2: "GPT Image 2"
        }
    }
}

/// No bundled developer keys, metadata, or automatic retries of paid submissions.
struct AIImageClient: Sendable {
    static let endpoint = URL(string: "https://api.openai.com/v1/images/edits")!
    private static let customRequestTimeout: TimeInterval = 15 * 60
    private let sessionOverride: URLSession?

    init(session: URLSession? = nil) { sessionOverride = session }

    static func sessionConfiguration(for provider: AIProvider) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // A synchronous custom endpoint can remain silent while the model runs.
        configuration.timeoutIntervalForRequest = provider == .custom ? customRequestTimeout : 240
        configuration.timeoutIntervalForResource = provider == .custom ? customRequestTimeout + 60 : 300
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return configuration
    }

    func request(image: Data, prompt: String, configuration: AIConfiguration, key: String) throws -> URLRequest {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (configuration.provider == .custom || !key.isEmpty), !key.contains(where: { $0.isNewline }) else { throw AIImageError.missingKey }
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, prompt.count <= 32_000 else { throw AIImageError.invalidPrompt }
        guard !image.isEmpty, image.count <= 12_000_000 else { throw AIImageError.invalidImage }
        var request = URLRequest(url: try configuration.endpoint)
        request.httpMethod = "POST"
        if !key.isEmpty {
            request.setValue((configuration.provider == .fal ? "Key " : "Bearer ") + key, forHTTPHeaderField: "Authorization")
        }
        if configuration.provider == .custom {
            request.timeoutInterval = Self.customRequestTimeout
            let boundary = "Lumora-\(UUID().uuidString)"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            var body = Data()
            var fields = [("prompt", prompt), ("n", "1"), ("response_format", "b64_json")]
            if !configuration.customModel.isEmpty { fields.append(("model", configuration.customModel)) }
            for (name, value) in fields {
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"photo.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8))
            body.append(image); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            request.httpBody = body
            return request
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = configuration.provider == .fal ? [
            "prompt": prompt, "image_urls": ["data:image/jpeg;base64," + image.base64EncodedString()],
            "output_format": "png", "sync_mode": true
        ] : [
            "model": configuration.gptModel.rawValue, "prompt": prompt,
            "images": [["image_url": "data:image/jpeg;base64," + image.base64EncodedString()]],
            "n": 1, "quality": "medium", "size": "auto", "output_format": "png"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func edit(image: Data, prompt: String, configuration: AIConfiguration, key: String,
              progress: @Sendable (String) -> Void = { _ in }) async throws -> Data {
        let request = try request(image: image, prompt: prompt, configuration: configuration, key: key)
        let session = sessionOverride ?? URLSession(configuration: Self.sessionConfiguration(for: configuration.provider),
                                                   delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let data = try await perform(request, using: session, customServer: configuration.provider == .custom)
        if configuration.provider == .fal {
            return try await falResult(submission: data, key: key, using: session, progress: progress)
        }
        return try Self.decode(data, status: 200)
    }

    private func perform(_ request: URLRequest, using session: URLSession, customServer: Bool = false) async throws -> Data {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if customServer, (error as? URLError)?.code == .timedOut { throw AIImageError.customTimeout }
            throw AIImageError.transport
        }
        try Task.checkCancellation()
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw AIImageError.transport }
        if customServer, status == 504 { throw AIImageError.customGatewayTimeout }
        try Self.checkStatus(status)
        guard data.count <= 64_000_000 else { throw AIImageError.invalidImage }
        return data
    }

    static func checkStatus(_ status: Int) throws {
        switch status {
        case 200...299: break
        case 401, 403: throw AIImageError.authentication
        case 429: throw AIImageError.rateLimit
        case 500...599: throw AIImageError.server
        default: throw AIImageError.rejected
        }
    }

    static func decode(_ data: Data, status: Int) throws -> Data {
        try checkStatus(status)
        // Never show raw server errors: they can contain request data or credentials.
        struct Response: Decodable {
            struct Item: Decodable { let b64_json: String? }
            let data: [Item]
        }
        guard data.count <= 64_000_000,
              let response = try? JSONDecoder().decode(Response.self, from: data),
              let encoded = response.data.first?.b64_json,
              let image = Data(base64Encoded: encoded), !image.isEmpty else { throw AIImageError.invalidImage }
        return image
    }

    static func falURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host == "queue.fal.run",
              url.user == nil, url.password == nil, url.port == nil,
              url.path.contains("/requests/") else { throw AIImageError.invalidImage }
        return url
    }

    private func falResult(submission: Data, key: String, using session: URLSession,
                           progress: @Sendable (String) -> Void) async throws -> Data {
        struct Queue: Decodable { let status_url: String; let response_url: String; let cancel_url: String }
        struct Status: Decodable { let status: String; let error: String? }
        struct Result: Decodable {
            struct Item: Decodable { let url: String }
            let images: [Item]
        }
        guard let queue = try? JSONDecoder().decode(Queue.self, from: submission) else { throw AIImageError.invalidImage }
        let statusURL = try Self.falURL(queue.status_url)
        let resultURL = try Self.falURL(queue.response_url)
        let cancelURL = try Self.falURL(queue.cancel_url)
        func authorized(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url)
            request.setValue("Key \(key)", forHTTPHeaderField: "Authorization")
            return request
        }
        do {
            let deadline = Date().addingTimeInterval(300)
            while Date() < deadline {
                try Task.checkCancellation()
                let data = try await perform(authorized(statusURL), using: session)
                let status = try JSONDecoder().decode(Status.self, from: data)
                if status.error != nil { throw AIImageError.rejected }
                if status.status == "COMPLETED" {
                    let data = try await perform(authorized(resultURL), using: session)
                    let response = try JSONDecoder().decode(Result.self, from: data)
                    guard let value = response.images.first?.url else { throw AIImageError.invalidImage }
                    if value.hasPrefix("data:image/"), let split = value.range(of: ";base64,"),
                       let image = Data(base64Encoded: String(value[split.upperBound...])), !image.isEmpty { return image }
                    guard let url = URL(string: value), url.scheme == "https", let host = url.host,
                          host == "fal.media" || host.hasSuffix(".fal.media"), url.user == nil, url.password == nil
                    else { throw AIImageError.invalidImage }
                    // Output retrieval never carries the API key to the media host.
                    return try await perform(URLRequest(url: url), using: session)
                }
                guard status.status == "IN_QUEUE" || status.status == "IN_PROGRESS" else { throw AIImageError.rejected }
                progress(status.status == "IN_QUEUE" ? "Waiting for fal.ai…" : "Editing with fal.ai…")
                try await Task.sleep(for: .seconds(2))
            }
            throw AIImageError.transport
        } catch {
            // Best effort: queued jobs can be cancelled; a running job may still be charged.
            var cancel = authorized(cancelURL)
            cancel.httpMethod = "PUT"; cancel.timeoutInterval = 5
            let cancellation = cancel
            _ = await Task.detached { try? await session.data(for: cancellation) }.value
            throw error
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
