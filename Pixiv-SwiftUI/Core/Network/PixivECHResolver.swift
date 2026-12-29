import Foundation

nonisolated enum PixivECHResolverError: Error {
    case invalidResponse
    case expiredResponse
}

nonisolated struct PixivECHResolution: Sendable {
    let configuration: String
    let lifetime: TimeInterval
    let noStore: Bool
}

actor PixivECHResolver {
    static let shared = PixivECHResolver()

    private struct CacheEntry {
        let configuration: String
        let wallExpiry: Date
        let clockExpiry: ContinuousClock.Instant

        var isFresh: Bool {
            Date() < wallExpiry && ContinuousClock.now < clockExpiry
        }
    }

    private struct Lookup {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<String, any Error>]
    }

    private let fetch: @Sendable () async throws -> PixivECHResolution
    private var cached: CacheEntry?
    private var lookup: Lookup?

    init(fetch: @escaping @Sendable () async throws -> PixivECHResolution = PixivECHDoH.fetch) {
        self.fetch = fetch
    }

    func configuration() async throws -> String {
        try Task.checkCancellation()
        if let cached, cached.isFresh {
            return cached.configuration
        }
        cached = nil

        let waiterID = UUID()
        let configuration: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if lookup == nil {
                    let lookupID = UUID()
                    let wallStart = Date()
                    let clockStart = ContinuousClock.now
                    let fetch = self.fetch
                    let task = Task.detached {
                        let result: Result<PixivECHResolution, any Error>
                        do {
                            result = .success(try await fetch())
                        } catch {
                            result = .failure(error)
                        }
                        await self.complete(lookupID, result: result, wallStart: wallStart, clockStart: clockStart)
                    }
                    lookup = Lookup(id: lookupID, task: task, waiters: [:])
                }
                lookup?.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        try Task.checkCancellation()
        return configuration
    }

    func invalidate(_ configuration: String) {
        if cached?.configuration == configuration { cached = nil }
    }

    func reset() {
        cached = nil
        guard let lookup else { return }
        self.lookup = nil
        lookup.task.cancel()
        for waiter in lookup.waiters.values {
            waiter.resume(throwing: CancellationError())
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = lookup?.waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if let lookup, lookup.waiters.isEmpty {
            self.lookup = nil
            lookup.task.cancel()
        }
    }

    private func complete(
        _ id: UUID,
        result: Result<PixivECHResolution, any Error>,
        wallStart: Date,
        clockStart: ContinuousClock.Instant
    ) {
        guard let lookup, lookup.id == id else { return }
        self.lookup = nil
        let output: Result<String, any Error>
        switch result {
        case .success(let resolution):
            let entry = CacheEntry(
                configuration: resolution.configuration,
                wallExpiry: wallStart.addingTimeInterval(resolution.lifetime),
                clockExpiry: clockStart.advanced(by: .seconds(resolution.lifetime))
            )
            if entry.isFresh {
                if !resolution.noStore { cached = entry }
                output = .success(resolution.configuration)
            } else {
                output = .failure(PixivECHResolverError.expiredResponse)
            }
        case .failure(let error):
            output = .failure(error)
        }
        for waiter in lookup.waiters.values {
            waiter.resume(with: output)
        }
    }
}

nonisolated enum PixivECHDoH {
    private static let host = "cloudflare-ech.com"
    private static let maxResponseSize = 65_535

    private typealias DNS = PixivDirectDNSMessage

    static func fetch() async throws -> PixivECHResolution {
        guard let query = DNS.makeQuery(for: host, type: 65), let url = URL(string: "https://223.5.5.5/dns-query") else {
            throw PixivECHResolverError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = query.message
        request.timeoutInterval = 10
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")

        let (body, http) = try await PixivDirectConnection.shared.echBootstrap(request)
        guard http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Type")?
                .split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "application/dns-message",
              body.count <= maxResponseSize else {
            throw PixivECHResolverError.invalidResponse
        }
        return try decode(body, id: query.id, ageHeader: http.value(forHTTPHeaderField: "Age"), cacheControl: http.value(forHTTPHeaderField: "Cache-Control"))
    }

    static func decode(_ data: Data, id: UInt16, ageHeader: String?, cacheControl: String?) throws -> PixivECHResolution {
        guard let answers = DNS.answers(data, for: host, queryID: id, type: 65) else {
            throw PixivECHResolverError.invalidResponse
        }
        var offset = answers.offset
        var selected: (priority: UInt16, config: Range<Int>)?
        var minimumTTL = UInt32.max
        for _ in 0..<answers.count {
            guard let owner = DNS.readName(data, at: offset), let type = DNS.readUInt16(data, at: owner.nextOffset),
                  let recordClass = DNS.readUInt16(data, at: owner.nextOffset + 2),
                  let ttl = DNS.readUInt32(data, at: owner.nextOffset + 4),
                  let size = DNS.readUInt16(data, at: owner.nextOffset + 8) else {
                throw PixivECHResolverError.invalidResponse
            }
            let start = owner.nextOffset + 10
            offset = start + Int(size)
            guard offset <= data.count else { throw PixivECHResolverError.invalidResponse }
            guard owner.name == host, type == 65, recordClass == 1 else { continue }
            minimumTTL = min(minimumTTL, ttl)
            guard size >= 3, let priority = DNS.readUInt16(data, at: start), priority != 0,
                  let target = DNS.readName(data, at: start + 2), target.nextOffset <= offset,
                  target.name.isEmpty || target.name == host else {
                throw PixivECHResolverError.invalidResponse
            }
            if let config = try configurationRange(data, in: target.nextOffset..<offset),
               selected.map({ priority < $0.priority }) ?? true {
                selected = (priority, config)
            }
        }
        guard let selected else { throw PixivECHResolverError.invalidResponse }
        let policy = try cachePolicy(ttl: minimumTTL, ageHeader: ageHeader, cacheControl: cacheControl)
        return PixivECHResolution(configuration: data[selected.config].base64EncodedString(), lifetime: policy.lifetime, noStore: policy.noStore)
    }

    private static func configurationRange(_ data: Data, in parameters: Range<Int>) throws -> Range<Int>? {
        var position = parameters.lowerBound
        var lastKey: UInt16 = 0
        var config: Range<Int>?
        while position < parameters.upperBound {
            guard position + 4 <= parameters.upperBound, let key = DNS.readUInt16(data, at: position), key > lastKey,
                  let count = DNS.readUInt16(data, at: position + 2), position + 4 + Int(count) <= parameters.upperBound else {
                throw PixivECHResolverError.invalidResponse
            }
            lastKey = key
            position += 4
            let end = position + Int(count)
            if key == 5 {
                guard count >= 6, DNS.readUInt16(data, at: position) == count - 2 else {
                    throw PixivECHResolverError.invalidResponse
                }
                var item = position + 2
                while item < end {
                    guard item + 4 <= end, let length = DNS.readUInt16(data, at: item + 2),
                          length > 0, item + 4 + Int(length) <= end else {
                        throw PixivECHResolverError.invalidResponse
                    }
                    item += 4 + Int(length)
                }
                config = position..<end
            }
            position = end
        }
        return config
    }

    private static func cachePolicy(ttl: UInt32, ageHeader: String?, cacheControl: String?) throws -> (lifetime: TimeInterval, noStore: Bool) {
        func decimal(_ value: String) -> UInt32? {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return UInt32(value)
        }
        let age: UInt32
        if let ageHeader {
            guard let value = decimal(ageHeader.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw PixivECHResolverError.invalidResponse
            }
            age = value
        } else {
            age = 0
        }
        guard age < ttl else { throw PixivECHResolverError.expiredResponse }
        var lifetime = ttl - age
        var noStore = false
        if let cacheControl {
            for directive in cacheControl.split(separator: ",", omittingEmptySubsequences: false) {
                let parts = directive.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if key == "no-store" || key == "no-cache" { noStore = true }
                if key == "max-age" {
                    guard parts.count == 2 else { throw PixivECHResolverError.invalidResponse }
                    var value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if value.first == "\"", value.last == "\"", value.count >= 2 {
                        value.removeFirst()
                        value.removeLast()
                    }
                    guard let maxAge = decimal(value) else { throw PixivECHResolverError.invalidResponse }
                    guard age < maxAge else { throw PixivECHResolverError.expiredResponse }
                    lifetime = min(lifetime, maxAge - age)
                }
            }
        }
        return (TimeInterval(lifetime), noStore)
    }
}
