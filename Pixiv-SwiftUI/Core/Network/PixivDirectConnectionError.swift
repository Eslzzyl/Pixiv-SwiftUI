import Foundation
import Network

nonisolated enum PixivDirectConnectionError: LocalizedError {
    case unsupportedHost
    case invalidRequest
    case invalidResponse
    case incompleteResponse
    case responseTooLarge
    case requestTooLarge
    case timedOut
    case frameUnexpected
    case closedCriticalStream
    case streamCreationError
    case missingSettings
    case settingsError
    case unsupportedContentEncoding
    case contentDecodingFailed
    case decompressedResponseTooLarge
    case httpStatus(Int, retryAfterMilliseconds: Int?)
    case invalidRangeResponse
    case messageError
    case idError
    case qpackDecompressionFailed
    case qpackEncoderStreamError
    case qpackDecoderStreamError
    case directTCPFallbackFailed
    case transportFailure(String, isRetryable: Bool)
    case allEndpointsFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedHost:
            return "不支持的 HTTP/3 直连域名"
        case .invalidRequest:
            return "无效的 HTTP/3 直连请求"
        case .invalidResponse:
            return "无效的 HTTP/3 直连响应"
        case .incompleteResponse:
            return "HTTP/3 直连响应不完整"
        case .responseTooLarge:
            return "HTTP/3 直连响应过大"
        case .requestTooLarge:
            return "HTTP/3 直连请求过大"
        case .timedOut:
            return "HTTP/3 直连请求超时"
        case .frameUnexpected:
            return "Unexpected HTTP/3 frame sequence"
        case .closedCriticalStream:
            return "HTTP/3 critical stream closed"
        case .streamCreationError:
            return "Invalid HTTP/3 critical stream count"
        case .missingSettings:
            return "Missing initial HTTP/3 SETTINGS frame"
        case .settingsError:
            return "Invalid HTTP/3 SETTINGS frame"
        case .unsupportedContentEncoding:
            return "Unsupported HTTP/3 content encoding"
        case .contentDecodingFailed:
            return "HTTP/3 content decoding failed"
        case .decompressedResponseTooLarge:
            return "Decoded HTTP/3 response is too large"
        case let .httpStatus(statusCode, _):
            return "HTTP/3 response status \(statusCode)"
        case .invalidRangeResponse:
            return "Invalid HTTP/3 range response"
        case .messageError:
            return "Malformed HTTP/3 response"
        case .idError:
            return "Invalid HTTP/3 push identifier"
        case .qpackDecompressionFailed:
            return "QPACK response decoding failed"
        case .qpackEncoderStreamError:
            return "QPACK encoder stream error"
        case .qpackDecoderStreamError:
            return "QPACK decoder stream error"
        case .directTCPFallbackFailed:
            return String(localized: "Pixiv 直连请求失败，请切换到标准模式并启用系统 VPN，或配置自定义代理后重试。")
        case let .transportFailure(message, _):
            return message
        case .allEndpointsFailed:
            return "所有 HTTP/3 直连节点均失败"
        }
    }

    var quicConnectionErrorCode: UInt64? {
        switch self {
        case .frameUnexpected:
            0x0105
        case .closedCriticalStream:
            0x0104
        case .streamCreationError:
            0x0103
        case .missingSettings:
            0x010a
        case .settingsError:
            0x0109
        case .incompleteResponse:
            0x0106
        case .idError:
            0x0108
        case .qpackDecompressionFailed:
            0x0200
        case .qpackEncoderStreamError:
            0x0201
        case .qpackDecoderStreamError:
            0x0202
        default:
            nil
        }
    }

    var quicStreamErrorCode: UInt64? {
        switch self {
        case .messageError:
            0x010e
        default:
            nil
        }
    }

    var isRetryable: Bool {
        switch self {
        case .timedOut,
             .incompleteResponse,
             .invalidResponse,
             .messageError,
             .frameUnexpected,
             .closedCriticalStream,
             .streamCreationError,
             .missingSettings,
             .settingsError,
             .qpackDecompressionFailed,
             .qpackEncoderStreamError,
             .qpackDecoderStreamError,
             .allEndpointsFailed:
            true
        case let .transportFailure(_, isRetryable):
            isRetryable
        default:
            false
        }
    }

    var isResponseDecodingFailure: Bool {
        switch self {
        case .unsupportedContentEncoding, .contentDecodingFailed, .decompressedResponseTooLarge:
            true
        default:
            false
        }
    }

    var isResponseValidationFailure: Bool {
        switch self {
        case .httpStatus, .invalidRangeResponse:
            true
        default:
            false
        }
    }

    var shouldRetireHTTP3Connection: Bool {
        isRetryable && !isResponseDecodingFailure && !isResponseValidationFailure
    }

    static func fromTransportError(_ error: NWError) -> Self {
        .transportFailure(error.localizedDescription, isRetryable: error.isRetryableForPixivRequest)
    }
}

nonisolated private extension NWError {
    var isRetryableForPixivRequest: Bool {
        guard case let .posix(code) = self else { return false }

        return switch code {
        case .ETIMEDOUT, .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN,
             .ECONNRESET, .ECONNABORTED, .ECONNREFUSED, .EPIPE, .EAGAIN, .EINTR:
            true
        default:
            false
        }
    }
}
