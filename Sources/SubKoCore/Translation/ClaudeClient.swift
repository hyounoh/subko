import Foundation

/// Claude Messages API 호출의 공통 부분: 요청 본문, 헤더, 다시 시도, 응답에서 글 꺼내기.
/// 번역과 문맥 다듬기가 함께 쓴다. 실패는 종류만 알리고, 화면에 보일 문구는 부르는 쪽이 정한다.
struct ClaudeClient: Sendable {
    enum Failure: Error, Equatable {
        case badKey
        case network(String)
        /// 429·5xx. 다시 시도해도 받지 못했다.
        case busy(String)
        /// 그 밖의 요청 오류. 다시 시도해도 소용없다.
        case rejected(String)
        case refused(category: String?)
        case truncated
        case unreadable
    }

    static let defaultEndpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    let apiKey: String
    let model: String
    let endpoint: URL
    let session: URLSession
    /// 다시 시도하기 전에 기다리는 기본 시간(초). 시도할 때마다 늘린다.
    var retryDelay: Double = 3

    /// 서버 측 대체(fallbacks)는 Opus 5.5와 Sonnet 5.5에서만 쓴다. Haiku 5.5는 지원하지 않는다.
    var usesServerFallback: Bool {
        model.hasPrefix("claude-opus-5-5") || model.hasPrefix("claude-sonnet-5-5")
    }

    /// - Parameters:
    ///   - system: 지시문 블록들. 캐시할 블록에는 부르는 쪽이 `cache_control`을 붙인다.
    ///   - user: 사용자 메시지. 글 하나(String)이거나 내용 블록 배열이다.
    func body(system: [[String: Any]], user: Any, schema: [String: Any]) throws -> Data {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "output_config": ["format": ["type": "json_schema", "schema": schema] as [String: Any]],
        ]
        if usesServerFallback {
            // 안전 분류기가 묶음 하나를 거절해도 작업 전체가 멈추지 않도록 서버 측 대체 모델을 켠다.
            body["fallbacks"] = "default"
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// 요청을 보내고 응답의 글(구조화 출력 JSON)을 돌려준다.
    func send(_ body: Data) async throws -> String {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if usesServerFallback {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = body

        var lastFailure = Failure.busy("알 수 없는 오류")
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if attempt > 0 {
                try await Task.sleep(nanoseconds: UInt64(Double(attempt) * retryDelay * 1_000_000_000))
            }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastFailure = .network(error.localizedDescription)
                continue
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let message = (try? JSONDecoder().decode(APIError.self, from: data))?.error?.message ?? "HTTP \(status)"
                switch status {
                case 401, 403:
                    throw Failure.badKey
                case 429, 500...599:
                    lastFailure = .busy(message)
                    continue
                default:
                    throw Failure.rejected(message)
                }
            }
            return try Self.text(in: data)
        }
        throw lastFailure
    }

    private struct Response: Decodable {
        struct Block: Decodable {
            var type: String
            var text: String?
        }
        struct StopDetails: Decodable {
            var category: String?
        }
        var content: [Block]?
        var stop_reason: String?
        var stop_details: StopDetails?
    }

    private struct APIError: Decodable {
        struct Detail: Decodable {
            var type: String?
            var message: String?
        }
        var error: Detail?
    }

    static func text(in data: Data) throws -> String {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw Failure.unreadable }
        switch response.stop_reason {
        case "refusal": throw Failure.refused(category: response.stop_details?.category)
        case "max_tokens": throw Failure.truncated
        default: break
        }
        guard let text = response.content?.first(where: { $0.type == "text" })?.text else { throw Failure.unreadable }
        return text
    }
}
