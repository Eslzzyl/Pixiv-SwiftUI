import Foundation

nonisolated enum LogContext {
    @TaskLocal static var values: [String: String] = [:]

    static func withContext<T>(_ additional: [String: String], operation: () async throws -> T) async rethrows -> T {
        let merged = values.merging(additional) { _, new in new }
        return try await $values.withValue(merged) {
            try await operation()
        }
    }

    static func makeID() -> String {
        String(UUID().uuidString.prefix(8)).lowercased()
    }
}
