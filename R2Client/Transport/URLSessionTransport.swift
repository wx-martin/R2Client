import Foundation
import R2Core

/// URLSession-backed transport.
///
/// Deliberately does **not** inherit the system proxy. `URLSessionConfiguration
/// .default` follows the Wi-Fi proxy settings, and a device-level proxy was
/// observed to stall large uploads over Wi-Fi while cellular (which bypasses it)
/// worked. R2 is reached directly, so honouring a local proxy only adds a hop.
///
/// Pipelining is off as well: several consumer routers mishandle it, and the
/// failure mode is a request that hangs until the timeout.
final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpShouldUsePipelining = false
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        // An empty dictionary means "no proxy"; nil would mean "use the system one".
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw R2Error.unknown("响应不是 HTTP")
        }

        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let name = key as? String, let text = value as? String {
                headers[name] = text
            }
        }
        return HTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }
}
