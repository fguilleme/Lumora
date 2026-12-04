import Foundation
import Testing
@testable import LumoraCore

@Test func aiUploadStripsMetadataWithoutChangingTheCompressedImage() throws {
    let header = Data([0xff, 0xd8])
    let exif = Data([0xff, 0xe1, 0, 6, 69, 120, 105, 102])
    let iptc = Data([0xff, 0xed, 0, 5, 1, 2, 3])
    let comment = Data([0xff, 0xfe, 0, 5, 4, 5, 6])
    let icc = Data([0xff, 0xe2, 0, 5, 7, 8, 9])
    let scan = Data([0xff, 0xda, 0, 2, 10, 11, 12, 0xff, 0, 20, 0xff, 0xd9])
    #expect(try AIImageInput.withoutMetadata(header + exif + iptc + comment + icc + scan) == header + icc + scan)
    #expect(throws: AIImageError.self) { try AIImageInput.withoutMetadata(header + Data([0xff, 0xe1, 0, 10])) }
}

@Test func aiProviderCredentialsAndRequestFormatsStaySeparate() throws {
    let client = AIImageClient()
    let image = Data([1, 2, 3])
    let gpt = try client.request(image: image, prompt: "A completely arbitrary edit", configuration: AIConfiguration(), key: "openai-test")
    #expect(gpt.url?.host == "api.openai.com")
    #expect(gpt.value(forHTTPHeaderField: "Authorization") == "Bearer openai-test")
    let gptBody = try #require(gpt.httpBody)
    let json = try #require(JSONSerialization.jsonObject(with: gptBody) as? [String: Any])
    #expect(json["prompt"] as? String == "A completely arbitrary edit")
    #expect(json["n"] as? Int == 1)
    let fal = try client.request(image: image, prompt: "Remove cables", configuration: AIConfiguration(provider: .fal), key: "fal-test")
    #expect(fal.url?.absoluteString == "https://queue.fal.run/blackforestlabs/flux-3/edit-image")
    #expect(fal.value(forHTTPHeaderField: "Authorization") == "Key fal-test")
    let falBody = try #require(fal.httpBody)
    let falJSON = try #require(JSONSerialization.jsonObject(with: falBody) as? [String: Any])
    #expect(falJSON["image_urls"] as? [String] == ["data:image/jpeg;base64,AQID"])
    #expect(falJSON["sync_mode"] as? Bool == true)
    #expect(falJSON["model"] == nil)
    let frenchPrompt = "Colorise la photo, sans modifier le cadrage ni les détails."
    let local = try client.request(image: image, prompt: frenchPrompt, configuration: AIConfiguration(provider: .custom,
        customURL: "http://mac.local:8000/v1/images/edits", customModel: "local-image"), key: "")
    #expect(local.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(local.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
    let body = String(decoding: try #require(local.httpBody), as: UTF8.self)
    #expect(body.contains("name=\"image\"; filename=\"photo.jpg\""))
    #expect(body.contains("name=\"prompt\"\r\n\r\n\(frenchPrompt)\r\n"))
    #expect(body.contains("local-image"))
    #expect(!body.contains("openai-test"))
    #expect(!body.contains("fal-test"))
}

@Test func onlyCustomServerGetsAnExtendedWait() throws {
    let localConfiguration = AIImageClient.sessionConfiguration(for: .custom)
    #expect(localConfiguration.timeoutIntervalForRequest == 900)
    #expect(localConfiguration.timeoutIntervalForResource == 960)
    let localRequest = try AIImageClient().request(image: Data([1]), prompt: "test", configuration: AIConfiguration(
        provider: .custom, customURL: "http://localhost:8765/v1/images/edits"), key: "")
    #expect(localRequest.timeoutInterval == 900)
    for provider: AIProvider in [.openAI, .fal] {
        let configuration = AIImageClient.sessionConfiguration(for: provider)
        #expect(configuration.timeoutIntervalForRequest == 240)
        #expect(configuration.timeoutIntervalForResource == 300)
    }
}

@Test func aiRejectsUnsafeEndpointsAndRedirectDestinations() throws {
    for url in ["http://example.com/v1/images/edits", "https://user:secret@example.com/edit", "file:///private/photo.jpg",
                "https://host.test/edit?api_key=secret", "http://192.168.1.999/edit"] {
        #expect(!AIConfiguration.allowedCustomURL(try #require(URL(string: url))))
    }
    for url in ["https://example.com/v1/images/edits", "http://192.168.1.2:8000/v1/images/edits", "http://mac.local:8000/edit"] {
        #expect(AIConfiguration.allowedCustomURL(try #require(URL(string: url))))
    }
    for path in ["../steal", "host/model?key=x", "https://evil.test/image", "owner//app", "owner/../app"] {
        #expect(throws: AIImageError.self) { try AIConfiguration(provider: .fal, falModel: path).endpoint }
    }
    for url in ["https://evil.test/requests/key", "https://queue.fal.run.evil.test/requests/x", "http://queue.fal.run/requests/x",
                "https://user:secret@queue.fal.run/requests/x"] {
        #expect(throws: AIImageError.self) { try AIImageClient.falURL(url) }
    }
}

@Test func aiErrorsDoNotEchoSecretsOrServerContent() throws {
    let secret = Data("{\"error\":{\"message\":\"secret-key and private photo information\"}}".utf8)
    for status in [400, 401, 403, 429, 500] {
        do { _ = try AIImageClient.decode(secret, status: status); Issue.record("Expected failure") }
        catch { #expect(!error.localizedDescription.contains("secret-key")) }
    }
    #expect(throws: AIImageError.self) { try AIImageClient.decode(Data("{}".utf8), status: 200) }
    let data = try JSONSerialization.data(withJSONObject: ["data": [["b64_json": Data([9, 8, 7]).base64EncodedString()]]])
    #expect(try AIImageClient.decode(data, status: 200) == Data([9, 8, 7]))
}

@Test func aiRejectsEmptyInstructionsBeforeSending() throws {
    let client = AIImageClient()
    for prompt in ["  \n ", String(repeating: "a", count: 32_001)] {
        #expect(throws: AIImageError.self) {
            try client.request(image: Data([1]), prompt: prompt, configuration: AIConfiguration(), key: "test")
        }
    }
    #expect(throws: AIImageError.self) {
        try client.request(image: Data([1]), prompt: "test", configuration: AIConfiguration(), key: "")
    }
}

@Suite(.serialized)
struct AIQueueTests {
    @Test(arguments: [URLError.timedOut.rawValue, 504])
    func customTimeoutReportsItsOriginWithoutResubmitting(status: Int) async throws {
        MockAIProtocol.state.reset([("POST", "localhost", "/v1/images/edits", status, "{}")])
        let configuration = AIConfiguration(provider: .custom, customURL: "http://localhost:8765/v1/images/edits")
        let expected: AIImageError = status == 504 ? .customGatewayTimeout : .customTimeout
        do {
            _ = try await client().edit(image: Data([1]), prompt: "test", configuration: configuration, key: "")
            Issue.record("Expected timeout")
        } catch {
            #expect(error as? AIImageError == expected)
        }
        #expect(MockAIProtocol.state.requests.count == 1)
    }

    @Test func followsFalQueueAndRetrievesInlineResultWithoutAnotherSubmission() async throws {
        MockAIProtocol.state.reset([
            ("POST", "queue.fal.run", "/blackforestlabs/flux-3/edit-image", 200,
             "{\"status_url\":\"https://queue.fal.run/blackforestlabs/flux-3/requests/test/status\",\"response_url\":\"https://queue.fal.run/blackforestlabs/flux-3/requests/test\",\"cancel_url\":\"https://queue.fal.run/blackforestlabs/flux-3/requests/test/cancel\"}"),
            ("GET", "queue.fal.run", "/blackforestlabs/flux-3/requests/test/status", 200, "{\"status\":\"COMPLETED\"}"),
            ("GET", "queue.fal.run", "/blackforestlabs/flux-3/requests/test", 200, "{\"images\":[{\"url\":\"data:image/png;base64,AQID\"}]}")
        ])
        let result = try await client().edit(image: Data([1]), prompt: "Arbitrary prompt", configuration: AIConfiguration(provider: .fal), key: "test-fal-key")
        #expect(result == Data([1, 2, 3]))
        #expect(MockAIProtocol.state.remaining == 0)
        #expect(MockAIProtocol.state.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Key test-fal-key" })
    }

    @Test func falKeyNeverGoesToAnUntrustedQueueURL() async {
        MockAIProtocol.state.reset([("POST", "queue.fal.run", "/blackforestlabs/flux-3/edit-image", 200,
            "{\"status_url\":\"https://evil.test/requests/test/status\",\"response_url\":\"https://queue.fal.run/requests/test\",\"cancel_url\":\"https://queue.fal.run/requests/test/cancel\"}")])
        do {
            _ = try await client().edit(image: Data([1]), prompt: "test", configuration: AIConfiguration(provider: .fal), key: "test-key")
            Issue.record("Expected URL validation failure")
        } catch { #expect(MockAIProtocol.state.requests.count == 1) }
    }

    @Test func paidRequestIsNotAutomaticallyRetried() async {
        MockAIProtocol.state.reset([("POST", "api.openai.com", "/v1/images/edits", 429, "{}")])
        do {
            _ = try await client().edit(image: Data([1]), prompt: "test", configuration: AIConfiguration(), key: "test-key")
            Issue.record("Expected rate limit")
        } catch { #expect(MockAIProtocol.state.requests.count == 1) }
    }

    @Test func cancellingFalQueueSendsCancelWithoutResubmitting() async throws {
        MockAIProtocol.state.reset([
            ("POST", "queue.fal.run", "/blackforestlabs/flux-3/edit-image", 200,
             "{\"status_url\":\"https://queue.fal.run/blackforestlabs/flux-3/requests/test/status\",\"response_url\":\"https://queue.fal.run/blackforestlabs/flux-3/requests/test\",\"cancel_url\":\"https://queue.fal.run/blackforestlabs/flux-3/requests/test/cancel\"}"),
            ("GET", "queue.fal.run", "/blackforestlabs/flux-3/requests/test/status", 200, "{\"status\":\"IN_QUEUE\"}"),
            ("PUT", "queue.fal.run", "/blackforestlabs/flux-3/requests/test/cancel", 200, "{\"status\":\"OK\"}")
        ])
        let client = client()
        let task = Task { try await client.edit(image: Data([1]), prompt: "test", configuration: AIConfiguration(provider: .fal), key: "test") }
        for _ in 0..<100 where MockAIProtocol.state.requests.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(MockAIProtocol.state.remaining == 0)
        #expect(MockAIProtocol.state.requests.filter { $0.httpMethod == "POST" }.count == 1)
        #expect(MockAIProtocol.state.requests.last?.httpMethod == "PUT")
    }

    private func client() -> AIImageClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAIProtocol.self]
        return AIImageClient(session: URLSession(configuration: config))
    }
}

private final class MockAIProtocol: URLProtocol, @unchecked Sendable {
    typealias Step = (String, String, String, Int, String)
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [Step] = []
        private var seen: [URLRequest] = []
        func reset(_ value: [Step]) { lock.withLock { steps = value; seen = [] } }
        func next(_ request: URLRequest) -> Step? {
            lock.withLock { seen.append(request); return steps.isEmpty ? nil : steps.removeFirst() }
        }
        var requests: [URLRequest] { lock.withLock { seen } }
        var remaining: Int { lock.withLock { steps.count } }
    }
    static let state = State()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let step = Self.state.next(request), request.httpMethod == step.0,
              let url = request.url, url.host == step.1, url.path == step.2
        else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        if step.3 == URLError.timedOut.rawValue {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: step.3, httpVersion: nil, headerFields: nil)
        else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(step.4.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
