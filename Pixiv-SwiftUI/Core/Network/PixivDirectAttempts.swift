import Foundation
import os

nonisolated final class PixivDirectAttempts: Sendable {
    let id: UUID
    let interactive: Bool
    private let tried = OSAllocatedUnfairLock(initialState: [String: Bool]())

    init(id: UUID, request: URLRequest, allowCompetition: Bool) {
        self.id = id
        interactive = allowCompetition && request.url?.host?.lowercased() == "app-api.pixiv.net"
            && request.url?.path == "/v2/search/autocomplete"
            && (request.httpMethod ?? "GET") == "GET"
            && request.httpBody == nil && request.httpBodyStream == nil
            && request.value(forHTTPHeaderField: "Range") == nil
    }

    var canCompete: Bool { interactive && tried.withLock { $0.isEmpty } }

    var permitsRetry: Bool {
        !interactive || tried.withLock { $0.count < 2 }
    }

    func candidates(_ ordered: [String]) -> [String] {
        tried.withLock { previous in
            guard !previous.isEmpty else { return ordered }
            let remaining = ordered.filter { previous[$0] == nil }
            return remaining.isEmpty && !interactive ? ordered : remaining
        }
    }

    func begin(_ address: String) -> Bool {
        tried.withLock { $0.updateValue(false, forKey: address) == true }
    }

    func failed(_ address: String) {
        tried.withLock { $0[address] = true }
    }
}
