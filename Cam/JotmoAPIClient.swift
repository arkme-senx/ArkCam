import Foundation

enum JotmoAPIError: LocalizedError, Equatable {
    case unauthorized(String)
    case routeUnavailable(String)
    case backend(code: Int, message: String)
    case invalidResponse(String)
    case network(String)
    case sessionChanged
    case quotaExceeded(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized(let msg): msg.isEmpty ? "登录已过期，请重新绑定即我账号" : msg
        case .routeUnavailable(let msg): msg.isEmpty ? "即我云端服务暂未就绪，请稍后再试" : msg
        case .backend(_, let msg): msg.isEmpty ? "服务请求失败，请稍后重试" : msg
        case .invalidResponse(let msg): msg.isEmpty ? "服务器返回数据异常" : msg
        case .network(let msg): msg.isEmpty ? "网络连接异常，请检查网络后重试" : msg
        case .sessionChanged: "账号已切换，当前操作已取消"
        case .quotaExceeded(let msg): msg.isEmpty ? "即我云存储空间不足，请清理或升级会员" : msg
        }
    }

    var isAuthFailure: Bool {
        if case .unauthorized = self { return true }
        return false
    }
}

enum JotmoEnvelopeMode: Sendable {
    /// jotmo-backend: code == 200 means success.
    case backend
    /// jotmo-record: code == 0 means success.
    case record

    var successCode: Int { self == .backend ? 200 : 0 }
}

struct JotmoHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

protocol JotmoHTTPTransport: Sendable {
    func send(_ request: URLRequest, body: Data?) async throws -> JotmoHTTPResponse
    func download(_ request: URLRequest, to destination: URL) async throws -> HTTPURLResponse
}

final class URLSessionJotmoTransport: JotmoHTTPTransport, @unchecked Sendable {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest, body: Data?) async throws -> JotmoHTTPResponse {
        let data: Data
        let response: URLResponse
        do {
            if let body {
                (data, response) = try await session.upload(for: request, from: body)
            } else {
                (data, response) = try await session.data(for: request)
            }
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw JotmoAPIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw JotmoAPIError.invalidResponse("非 HTTP 响应")
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers[String(describing: k)] = String(describing: v)
        }
        return JotmoHTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }

    func download(_ request: URLRequest, to destination: URL) async throws -> HTTPURLResponse {
        let tempURL: URL
        let response: URLResponse
        do {
            (tempURL, response) = try await session.download(for: request)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw JotmoAPIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tempURL)
            throw JotmoAPIError.invalidResponse("下载响应异常")
        }
        guard (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw JotmoAPIError.network("下载失败（HTTP \(http.statusCode)）")
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try? fm.removeItem(at: destination) }
        try fm.moveItem(at: tempURL, to: destination)
        return http
    }
}

enum JotmoEnvelopeDecoder {
    private struct Envelope<T: Decodable>: Decodable {
        let code: Int
        let message: String?
        let data: T?
    }

    private struct EmptyData: Decodable {}

    private static func mapEnvelopeError(code: Int, message: String, mode: JotmoEnvelopeMode) -> JotmoAPIError {
        if code == 401 || code == 403 || (mode == .backend && code == 10002) {
            return .unauthorized(message)
        }
        if message.lowercased().contains("quota") || message.contains("空间不足") {
            return .quotaExceeded(message)
        }
        return .backend(code: code, message: message)
    }

    static func decode<T: Decodable>(_ type: T.Type, from response: JotmoHTTPResponse, mode: JotmoEnvelopeMode) throws -> T {
        if response.statusCode == 401 {
            throw JotmoAPIError.unauthorized("登录已过期，请重新登录")
        }
        if response.statusCode == 403, response.header("x-jotmo-auth-failure") != nil {
            throw JotmoAPIError.unauthorized("登录凭证无效，请重新登录")
        }
        if response.statusCode == 404 || response.statusCode == 501 {
            throw JotmoAPIError.routeUnavailable("即我云端接口暂未部署（HTTP \(response.statusCode)）")
        }
        guard let envelope = try? JSONDecoder().decode(Envelope<T>.self, from: response.body) else {
            if response.statusCode == 403 {
                throw JotmoAPIError.unauthorized("无访问权限（HTTP 403）")
            }
            if !(200...299).contains(response.statusCode) {
                throw JotmoAPIError.network("请求失败（HTTP \(response.statusCode)）")
            }
            throw JotmoAPIError.invalidResponse("无法解析响应体")
        }
        if envelope.code == mode.successCode {
            if let data = envelope.data { return data }
            if T.self == EmptyData.self { return EmptyData() as! T }
            throw JotmoAPIError.invalidResponse("响应缺少 data 字段")
        }
        throw mapEnvelopeError(code: envelope.code, message: envelope.message ?? "", mode: mode)
    }

    static func decodeVoid(from response: JotmoHTTPResponse, mode: JotmoEnvelopeMode) throws {
        struct VoidPayload: Decodable {}
        if response.statusCode == 401 {
            throw JotmoAPIError.unauthorized("登录已过期")
        }
        if response.statusCode == 403, response.header("x-jotmo-auth-failure") != nil {
            throw JotmoAPIError.unauthorized("登录凭证无效")
        }
        if response.statusCode == 404 || response.statusCode == 501 {
            throw JotmoAPIError.routeUnavailable("即我云端接口暂未部署（HTTP \(response.statusCode)）")
        }
        guard let envelope = try? JSONDecoder().decode(Envelope<VoidPayload>.self, from: response.body) else {
            if response.statusCode == 403 {
                throw JotmoAPIError.unauthorized("无访问权限（HTTP 403）")
            }
            if !(200...299).contains(response.statusCode) {
                throw JotmoAPIError.network("请求失败（HTTP \(response.statusCode)）")
            }
            throw JotmoAPIError.invalidResponse("无法解析响应体")
        }
        if envelope.code == mode.successCode { return }
        throw mapEnvelopeError(code: envelope.code, message: envelope.message ?? "", mode: mode)
    }
}

struct JotmoAPIClient: Sendable {
    let transport: any JotmoHTTPTransport

    init(transport: any JotmoHTTPTransport = URLSessionJotmoTransport()) {
        self.transport = transport
    }

    func post<Body: Encodable, Result: Decodable>(
        baseURL: URL,
        path: String,
        body: Body,
        bearerToken: String? = nil,
        mode: JotmoEnvelopeMode,
        responseType: Result.Type = Result.self
    ) async throws -> Result {
        let data = try JSONEncoder().encode(body)
        var request = makeRequest(baseURL: baseURL, path: path, method: "POST", bearerToken: bearerToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let response = try await transport.send(request, body: data)
        return try JotmoEnvelopeDecoder.decode(responseType, from: response, mode: mode)
    }

    func postRawJSON<Result: Decodable>(
        baseURL: URL,
        path: String,
        rawJSON: Data = Data("{}".utf8),
        bearerToken: String? = nil,
        mode: JotmoEnvelopeMode,
        responseType: Result.Type = Result.self
    ) async throws -> Result {
        var request = makeRequest(baseURL: baseURL, path: path, method: "POST", bearerToken: bearerToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = rawJSON
        let response = try await transport.send(request, body: rawJSON)
        return try JotmoEnvelopeDecoder.decode(responseType, from: response, mode: mode)
    }

    func postVoid<Body: Encodable>(
        baseURL: URL,
        path: String,
        body: Body,
        bearerToken: String? = nil,
        mode: JotmoEnvelopeMode
    ) async throws {
        let data = try JSONEncoder().encode(body)
        var request = makeRequest(baseURL: baseURL, path: path, method: "POST", bearerToken: bearerToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let response = try await transport.send(request, body: data)
        try JotmoEnvelopeDecoder.decodeVoid(from: response, mode: mode)
    }

    func get<Result: Decodable>(
        baseURL: URL,
        path: String,
        bearerToken: String? = nil,
        mode: JotmoEnvelopeMode,
        responseType: Result.Type = Result.self
    ) async throws -> Result {
        let request = makeRequest(baseURL: baseURL, path: path, method: "GET", bearerToken: bearerToken)
        let response = try await transport.send(request, body: nil)
        return try JotmoEnvelopeDecoder.decode(responseType, from: response, mode: mode)
    }

    /// Uploads a byte range to a presigned HTTPS URL without leaking any Jotmo Bearer header.
    func putPresignedSlice(
        url: URL,
        headers: [String: String],
        fileURL: URL,
        offset: UInt64,
        length: Int
    ) async throws -> String {
        guard CloudSyncSafety.isTrustedHTTPSURL(url) else {
            throw JotmoAPIError.invalidResponse("不安全的上传地址")
        }
        guard !headers.contains(where: { $0.key.lowercased() == "authorization" && $0.value.lowercased().hasPrefix("bearer ") }) else {
            throw JotmoAPIError.invalidResponse("上传签名头非法携带 Bearer")
        }
        let slice = try autoreleasepool { () -> Data in
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            let chunk = try handle.read(upToCount: length) ?? Data()
            guard chunk.count == length else {
                throw JotmoAPIError.invalidResponse("读取原片分片不完整")
            }
            return chunk
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 120
        for (key, value) in headers {
            if key.lowercased() == "host" || key.lowercased() == "content-length" { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        let response = try await transport.send(request, body: slice)
        guard (200...299).contains(response.statusCode) else {
            throw JotmoAPIError.network("对象存储直传失败（HTTP \(response.statusCode)）")
        }
        let etag = (response.header("ETag") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return etag
    }

    func downloadFile(url: URL, to destination: URL) async throws {
        guard CloudSyncSafety.isTrustedHTTPSURL(url) else {
            throw JotmoAPIError.invalidResponse("不安全的下载地址")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 180
        _ = try await transport.download(request, to: destination)
    }

    private func makeRequest(baseURL: URL, path: String, method: String, bearerToken: String?) -> URLRequest {
        let normalizedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = baseURL.appendingPathComponent(normalizedPath)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
