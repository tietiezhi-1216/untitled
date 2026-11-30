import Foundation
import UntitledPluginSDK

struct SingBoxNodeEndpoint: Sendable {
    let port: UInt16
    let secret = UUID().uuidString
}

final class SingBoxNodeAPI: Sendable {
    private struct Selection: Codable { let name: String }
    private struct Delay: Decodable { let delay: Int }
    private let session: URLSession
    private let endpoint: SingBoxNodeEndpoint

    init(endpoint: SingBoxNodeEndpoint) {
        self.endpoint = endpoint
        let config = URLSessionConfiguration.ephemeral
        // The controller is local even when another application owns the system proxy.
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        config.timeoutIntervalForRequest = 7
        config.timeoutIntervalForResource = 7
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    func cancel() { session.invalidateAndCancel() }

    func select(group: String, tag: String) async throws {
        var request = try request(tag: group)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Selection(name: tag))
        let (_, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
            throw PluginError.invalid("内核没有接受节点切换，请检查当前配置。")
        }
    }

    func delay(tag: String, target: String = "https://www.gstatic.com/generate_204") async throws -> Int {
        let request = try request(tag: tag, probing: target)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let reply = try? JSONDecoder().decode(Delay.self, from: data), (0...7000).contains(reply.delay) else {
            throw PluginError.invalid("节点未能在时限内访问测试地址。")
        }
        return reply.delay
    }

    private func request(tag: String, probing: String? = nil) throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "http"; url.host = "127.0.0.1"; url.port = Int(endpoint.port)
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard var encoded = tag.addingPercentEncoding(withAllowedCharacters: unreserved), !encoded.isEmpty else {
            throw PluginError.invalid("节点标签无效。")
        }
        // Never let a dot-only tag turn into a relative path segment.
        if encoded == "." || encoded == ".." { encoded = encoded.replacingOccurrences(of: ".", with: "%2E") }
        url.percentEncodedPath = "/proxies/\(encoded)" + (probing == nil ? "" : "/delay")
        if let probing { url.queryItems = [URLQueryItem(name: "url", value: probing), URLQueryItem(name: "timeout", value: "5000")] }
        guard let target = url.url else { throw PluginError.invalid("无法构建本地节点请求。") }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        return request
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
