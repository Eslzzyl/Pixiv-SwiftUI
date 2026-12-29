import Foundation

struct PixivTransferRoute {
    enum Backend: Equatable {
        case system
        case officialImages
        case direct
    }

    let request: URLRequest
    let backend: Backend

    init(_ original: URLRequest, direct: Bool) throws {
        guard let url = original.url else { throw NetworkError.invalidURL }
        let routed = PixivNetworkConfiguration.routedImageURL(from: url)
        var request = original
        request.url = routed
        if direct, let host = routed.host, PixivNetworkConfiguration.isPixivImageHost(host) {
            if PixivImageDomain.selected == .http3Origin,
               routed.scheme?.lowercased() == "https",
               PixivNetworkConfiguration.isHTTP3OfficialImageHost(host) {
                backend = .direct
                self.request = request
            } else {
                backend = .officialImages
                self.request = Self.makeDirectImageSessionRequest(request)
            }
        } else if direct, routed.scheme?.lowercased() == "https", let host = routed.host,
                  PixivNetworkConfiguration.supportsHTTP3DirectConnection(host: host) {
            backend = .direct
            self.request = request
        } else {
            backend = .system
            self.request = request
        }
    }

    private static func makeDirectImageSessionRequest(_ request: URLRequest) -> URLRequest {
        guard let url = request.url,
              let originalHost = url.host,
              PixivNetworkConfiguration.isPixivImageHost(originalHost) else {
            return request
        }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = "s.pximg.net"

        var rewrittenRequest = request
        if let rewrittenURL = components?.url {
            rewrittenRequest.url = rewrittenURL
        }
        rewrittenRequest.setValue(originalHost, forHTTPHeaderField: "Host")
        rewrittenRequest.assumesHTTP3Capable = false
        return rewrittenRequest
    }
}
