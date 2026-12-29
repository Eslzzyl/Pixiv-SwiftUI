import Foundation

private enum TestFailure: Error { case failed(String) }

// The offline harness exercises the resolver with injected fetches, not the app transport.
actor PixivDirectConnection {
    static let shared = PixivDirectConnection()
    func echBootstrap(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw TestFailure.failed("network bootstrap invoked by offline test")
    }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.failed(message) }
}

private func response(ttl: UInt32 = 10) -> Data {
    var data = Data([0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 14])
    data.append(contentsOf: "cloudflare-ech".utf8)
    data.append(contentsOf: [3, 99, 111, 109, 0, 0, 65, 0, 1])
    data[2] = 0x81
    data[3] = 0x80
    data[7] = 1
    data.append(contentsOf: [
        0xc0, 0x0c, 0, 65, 0, 1,
        UInt8((ttl >> 24) & 255), UInt8((ttl >> 16) & 255), UInt8((ttl >> 8) & 255), UInt8(ttl & 255),
        0, 14, 0, 1, 0, 0, 5, 0, 7, 0, 5, 0xfe, 0x0d, 0, 1, 0x42,
    ])
    return data
}

private func rejected(_ data: Data, age: String? = nil, cacheControl: String? = nil) throws {
    do {
        _ = try PixivECHDoH.decode(data, id: 0x1234, ageHeader: age, cacheControl: cacheControl)
        throw TestFailure.failed("invalid response accepted")
    } catch is PixivECHResolverError {
    }
}

private actor Fetcher {
    private(set) var count = 0
    let noStore: Bool
    let lifetime: TimeInterval

    init(noStore: Bool = false, lifetime: TimeInterval = 30) {
        self.noStore = noStore
        self.lifetime = lifetime
    }

    func fetch() async throws -> PixivECHResolution {
        count += 1
        try await Task.sleep(for: .milliseconds(100))
        return PixivECHResolution(configuration: "test", lifetime: lifetime, noStore: noStore)
    }
}

private actor StubbornFetcher {
    private var count = 0
    func fetch() async throws -> PixivECHResolution {
        count += 1
        if count == 1 {
            try? await Task.sleep(for: .seconds(1))
            return PixivECHResolution(configuration: "stale", lifetime: 30, noStore: false)
        }
        return PixivECHResolution(configuration: "fresh", lifetime: 30, noStore: false)
    }
}

@main
private enum ResolverTests {
    static func main() async throws {
        let data = response()
        let decoded = try PixivECHDoH.decode(data, id: 0x1234, ageHeader: "3", cacheControl: "max-age=5")
        try require(decoded.configuration == Data([0, 5, 0xfe, 0x0d, 0, 1, 0x42]).base64EncodedString(), "configuration bytes")
        try require(decoded.lifetime == 2, "TTL, Age and max-age")
        let noStore = try PixivECHDoH.decode(data, id: 0x1234, ageHeader: nil, cacheControl: "public, no-store")
        try require(noStore.noStore, "no-store")
        try rejected(data, age: "10")
        try rejected(data, age: "1, 2")
        try rejected(data, age: "+3")
        try rejected(data, age: "3", cacheControl: "max-age=3")
        try rejected(data, cacheControl: "max-age=oops")
        try rejected(data, cacheControl: "max-age=\"\"5\"\"")
        try rejected(Data(data.dropLast()))
        var corrupt = data
        corrupt[0] ^= 1
        try rejected(corrupt)
        corrupt = data
        corrupt[corrupt.count - 2] = 7
        try rejected(corrupt)
        corrupt = data
        corrupt[12] = 0xc0
        corrupt[13] = 12
        try rejected(corrupt)

        let fetcher = Fetcher()
        let resolver = PixivECHResolver(fetch: { try await fetcher.fetch() })
        let first = Task { try await resolver.configuration() }
        let second = Task { try await resolver.configuration() }
        let values = try await [first.value, second.value]
        try require(values == ["test", "test"], "single flight values")
        let count1 = await fetcher.count
        try require(count1 == 1, "single flight")
        _ = try await resolver.configuration()
        let count2 = await fetcher.count
        try require(count2 == 1, "cache hit")
        await resolver.reset()
        _ = try await resolver.configuration()
        let count3 = await fetcher.count
        try require(count3 == 2, "reset invalidates cache")
        await resolver.invalidate("older")
        _ = try await resolver.configuration()
        let unchanged = await fetcher.count
        try require(unchanged == 2, "rejecting stale configuration purged newer cache")
        await resolver.invalidate("test")
        _ = try await resolver.configuration()
        let refreshed = await fetcher.count
        try require(refreshed == 3, "rejected configuration reused")

        let uncacheable = Fetcher(noStore: true)
        let uncachedResolver = PixivECHResolver(fetch: { try await uncacheable.fetch() })
        _ = try await uncachedResolver.configuration()
        _ = try await uncachedResolver.configuration()
        let count4 = await uncacheable.count
        try require(count4 == 2, "no-store not cached")

        let cancellable = Fetcher()
        let cancelResolver = PixivECHResolver(fetch: { try await cancellable.fetch() })
        let cancelled = Task { try await cancelResolver.configuration() }
        let survivor = Task { try await cancelResolver.configuration() }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw TestFailure.failed("cancelled waiter succeeded")
        } catch is CancellationError {}
        let survivorValue = try await survivor.value
        try require(survivorValue == "test", "remaining waiter")
        let count5 = await cancellable.count
        try require(count5 == 1, "cancelled waiter must not cancel shared lookup")

        await cancelResolver.reset()
        let resetting = Task { try await cancelResolver.configuration() }
        try await Task.sleep(for: .milliseconds(20))
        await cancelResolver.reset()
        do {
            _ = try await resetting.value
            throw TestFailure.failed("reset waiter succeeded")
        } catch is CancellationError {}
        _ = try await cancelResolver.configuration()
        let count6 = await cancellable.count
        try require(count6 == 3, "reset starts a new lookup")
        let expiring = Fetcher(lifetime: 0.01)
        let expiringResolver = PixivECHResolver(fetch: { try await expiring.fetch() })
        do {
            _ = try await expiringResolver.configuration()
            throw TestFailure.failed("response expired during fetch was accepted")
        } catch PixivECHResolverError.expiredResponse {}

        let stubborn = StubbornFetcher()
        let resetRaceResolver = PixivECHResolver(fetch: { try await stubborn.fetch() })
        let old = Task { try await resetRaceResolver.configuration() }
        try await Task.sleep(for: .milliseconds(20))
        await resetRaceResolver.reset()
        do {
            _ = try await old.value
            throw TestFailure.failed("reset accepted old result")
        } catch is CancellationError {}
        let fresh = try await resetRaceResolver.configuration()
        try require(fresh == "fresh", "old lookup overwrote reset")
        let cachedFresh = try await resetRaceResolver.configuration()
        try require(cachedFresh == "fresh", "old lookup polluted cache")
        print("offline: DNS, TTL/Age, HTTP cache, single-flight, expiry, cancellation and reset PASS")
    }
}
