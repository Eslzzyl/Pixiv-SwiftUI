import Foundation

nonisolated enum LogPrivacy: Sendable {
    case `public`
    case `private`
    case sensitive
}

nonisolated struct AppLogMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String

    init(stringLiteral value: String) {
        text = value
    }

    init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.output
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var output: String

        init(literalCapacity: Int, interpolationCount: Int) {
            output = ""
            output.reserveCapacity(literalCapacity + interpolationCount * 16)
        }

        mutating func appendLiteral(_ literal: String) {
            output.append(literal)
        }

        mutating func appendInterpolation<T>(_ value: T, privacy: LogPrivacy = .public) {
            let rendered = String(describing: value)
            switch privacy {
            case .public:
                output.append(rendered)
            case .private, .sensitive:
                output.append(rendered.maskedMiddle())
            }
        }
    }
}
