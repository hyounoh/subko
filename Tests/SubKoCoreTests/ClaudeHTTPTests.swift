import XCTest
@testable import SubKoCore

/// 네트워크 없이 Claude API 호출 경로를 검증하기 위한 가짜 서버.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [(status: Int, body: String)] = []
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []
    static let lock = NSLock()

    static func reset(_ responses: [(Int, String)]) {
        lock.lock()
        defer { lock.unlock() }
        self.responses = responses.map { (status: $0.0, body: $0.1) }
        requests = []
        bodies = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        // URLSession은 본문을 스트림으로 넘긴다.
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            Self.bodies.append(data)
        } else {
            Self.bodies.append(request.httpBody ?? Data())
        }
        let next = Self.responses.isEmpty ? (status: 500, body: "{}") : Self.responses.removeFirst()
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: next.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(next.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ClaudeHTTPTests: XCTestCase {
    private func makeTranslator(model: String = ClaudeTranslator.defaultModel) -> ClaudeTranslator {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        var translator = ClaudeTranslator(apiKey: "test-key", model: model, session: URLSession(configuration: configuration))
        translator.retryDelay = 0
        return translator
    }

    private let request = TranslationRequest(items: [.init(id: 1, text: "行こう")], options: TranslationOptions())
    private let success = #"{"content":[{"type":"text","text":"{\"translations\":[{\"id\":1,\"ko\":\"가자\"}]}"}],"stop_reason":"end_turn"}"#

    func testSendsRequiredHeadersAndReturnsTranslations() async throws {
        StubProtocol.reset([(200, success)])
        let result = try await makeTranslator().translate(request)
        XCTAssertEqual(result, [1: "가자"])
        let sent = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let body = try JSONSerialization.jsonObject(with: StubProtocol.bodies[0]) as! [String: Any]
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
    }

    func testHaikuOmitsFallbackBetaHeader() async throws {
        StubProtocol.reset([(200, success)])
        _ = try await makeTranslator(model: "claude-haiku-5-5").translate(request)
        XCTAssertNil(StubProtocol.requests[0].value(forHTTPHeaderField: "anthropic-beta"))
    }

    func testRetriesOnOverloadThenSucceeds() async throws {
        StubProtocol.reset([(529, #"{"error":{"type":"overloaded_error","message":"Overloaded"}}"#), (429, "{}"), (200, success)])
        let result = try await makeTranslator().translate(request)
        XCTAssertEqual(result, [1: "가자"])
        XCTAssertEqual(StubProtocol.requests.count, 3)
    }

    func testGivesUpAfterRepeatedServerErrors() async {
        StubProtocol.reset([(500, "{}"), (500, "{}"), (500, "{}")])
        do {
            _ = try await makeTranslator().translate(request)
            XCTFail("실패해야 한다")
        } catch {
            XCTAssertEqual(StubProtocol.requests.count, 3)
            XCTAssertTrue(error.localizedDescription.contains("번역에 실패"))
        }
    }

    func testInvalidKeyFailsImmediatelyWithActionableMessage() async {
        StubProtocol.reset([(401, #"{"error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)])
        do {
            _ = try await makeTranslator().translate(request)
            XCTFail("실패해야 한다")
        } catch {
            XCTAssertEqual(StubProtocol.requests.count, 1, "키 오류는 다시 시도하지 않는다")
            XCTAssertTrue(error.localizedDescription.contains("API 키"))
            XCTAssertFalse(error.localizedDescription.contains("test-key"), "오류 문구에 키가 드러나면 안 된다")
        }
    }

    func testBadRequestSurfacesServerMessageWithoutRetry() async {
        StubProtocol.reset([(400, #"{"error":{"type":"invalid_request_error","message":"max_tokens too large"}}"#)])
        do {
            _ = try await makeTranslator().translate(request)
            XCTFail("실패해야 한다")
        } catch {
            XCTAssertEqual(StubProtocol.requests.count, 1)
            XCTAssertTrue(error.localizedDescription.contains("max_tokens too large"))
        }
    }
}
