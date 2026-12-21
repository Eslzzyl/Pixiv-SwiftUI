import Foundation

nonisolated enum PixivDirectConnectionError: LocalizedError {
    case unsupportedHost
    case invalidRequest
    case invalidResponse
    case incompleteResponse
    case responseTooLarge
    case requestTooLarge
    case timedOut
    case unsupportedContentEncoding
    case contentDecodingFailed
    case transportFailure(String, isRetryable: Bool)
    case allEndpointsFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedHost: "不支持的直连域名"
        case .invalidRequest: "无效的直连请求"
        case .invalidResponse: "无效的直连响应"
        case .incompleteResponse: "直连响应不完整"
        case .responseTooLarge: "直连响应过大"
        case .requestTooLarge: "直连请求过大"
        case .timedOut: "直连请求超时"
        case .unsupportedContentEncoding: "Unsupported content encoding"
        case .contentDecodingFailed: "Content decoding failed"
        case let .transportFailure(message, _): message
        case .allEndpointsFailed: "所有直连节点均失败"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .timedOut, .incompleteResponse, .invalidResponse, .allEndpointsFailed: true
        case let .transportFailure(_, isRetryable): isRetryable
        default: false
        }
    }
}
