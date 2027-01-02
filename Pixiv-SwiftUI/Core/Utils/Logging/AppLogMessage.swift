import Foundation

nonisolated enum LogPrivacy: Sendable {
    case `public`
    case `private`
    case sensitive
}

nonisolated struct AppLogMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String
    let template: String

    init(stringLiteral value: String) {
        text = value
        template = value
    }

    init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.output
        template = stringInterpolation.template
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var output: String
        var template: String

        init(literalCapacity: Int, interpolationCount: Int) {
            output = ""
            output.reserveCapacity(literalCapacity + interpolationCount * 16)
            template = ""
            template.reserveCapacity(literalCapacity + interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) {
            output.append(literal)
            template.append(literal)
        }

        mutating func appendInterpolation<T>(_ value: T, privacy: LogPrivacy = .public) {
            switch privacy {
            case .public:
                output.append(String(describing: value))
            case .private, .sensitive:
                output.append("<redacted>")
            }
            template.append("…")
        }
    }
}
