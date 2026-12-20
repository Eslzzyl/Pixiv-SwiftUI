import Foundation
import os
@testable import Pixiv_SwiftUI

private extension PixivImageRequestLimiter {
    func waitForSlot(_ priority: Float, id: UUID, ready: AsyncStream<Void>.Continuation) async -> Bool {
        ready.yield(())
        return await acquire(priority: priority, requestID: id)
    }
}

@main
struct NetworkChecks {
    static let api = URL(string: "https://app-api.pixiv.net/v1/illust/comment/add")!
    static let image = URL(string: "https://i.pximg.net/check.jpg")!

    @MainActor
    static func main() async throws {
        checkRanges()
        await checkLimiter()
        try await checkSettingsCancellation()
        try checkRouting()
        try await checkRecovery()
        checkProbe()
        try checkStreaming()
        try checkResume()
        try checkFrames()
        print("PASS: ranges, limiter handoff and promotion, cancellation, routing, replay, deadlines, recovery probes, partial streams, ETag resume and HTTP/3 frames")
    }

    static func checkLimiter() async {
        let limiter = PixivImageRequestLimiter.shared
        for _ in 0..<16 {
            let acquired = await limiter.acquire(priority: 1)
            precondition(acquired)
        }
        let (ready, signal) = AsyncStream<Void>.makeStream()
        var events = ready.makeAsyncIterator()
        let visible = Task { await limiter.waitForSlot(1, id: UUID(), ready: signal) }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            visible.cancel()
        }
        _ = await events.next()
        let active = await limiter.releaseWithCount()
        let handedOff = await visible.value
        watchdog.cancel()
        precondition(active == 16 && handedOff)
        for _ in 0..<4 { await limiter.release() }
        let cancelled = Task { await limiter.waitForSlot(0.1, id: UUID(), ready: signal) }
        _ = await events.next()
        cancelled.cancel()
        let occupied = await cancelled.value
        precondition(!occupied)
        let id = UUID()
        let promoted = Task { await limiter.waitForSlot(0.1, id: id, ready: signal) }
        let promotionWatchdog = Task {
            try await Task.sleep(for: .seconds(3))
            promoted.cancel()
        }
        _ = await events.next()
        await limiter.promote(requestID: id, to: 1)
        let admitted = await promoted.value
        promotionWatchdog.cancel()
        precondition(admitted)
        for _ in 0..<12 { await limiter.release() }
        let remaining = await limiter.releaseWithCount()
        precondition(remaining == 0)
        signal.finish()
    }

    static func checkRanges() {
        let size: Int64 = 1 << 20
        let sizes: [Int64] = [1, size - 1, size, size + 1, 16 * size, 17 * size, 25 * size, 40 * size + 13]
        for length in sizes {
            var next: Int64 = 0
            for range in pixivDownloadRanges(totalLength: length, rangeSize: size) {
                precondition(range.start == next && range.end >= next && range.end < next + size)
                next = range.end + 1
            }
            precondition(next == length)
        }
    }

    static func checkSettingsCancellation() async throws {
        let key = PixivHTTP3ConnectionKey(scheme: "https", host: "example.org", port: 443, address: "127.0.0.1", tlsServerName: "example.org")
        let connection = PixivHTTP3PooledConnection(key: key) { _ in }
        let waiter = Task { try await connection.waitForSettings() }
        waiter.cancel()
        do {
            try await waiter.value
            preconditionFailure("Cancelled SETTINGS waiter completed")
        } catch is CancellationError {}
        connection.closeWhenIdle()
        precondition(!connection.acceptsRequests)
    }

    @MainActor
    static func checkRouting() throws {
        let system = try PixivTransferRoute(URLRequest(url: api), direct: false)
        precondition(system.backend == .system)
        let direct = try PixivTransferRoute(URLRequest(url: api), direct: true)
        precondition(direct.backend == .direct("https://app-api.pixiv.net:443"))
        let origin = try PixivTransferRoute(URLRequest(url: image), direct: true)
        precondition(origin.backend == .officialImages)
        precondition(origin.request.url?.host == "s.pximg.net")
        precondition(origin.request.value(forHTTPHeaderField: "Host") == image.host)
        let relay = try PixivTransferRoute(URLRequest(url: URL(string: "https://i.pixiv.re/image.jpg")!), direct: true)
        precondition(relay.backend == .direct("https://i.pixiv.re:443"))
    }

    @MainActor
    static func checkRecovery() async throws {
        let deadline = PixivRequestDeadline(timeoutInterval: 300)
        precondition(PixivRequestDeadline(timeoutInterval: 0).remainingTimeInterval == 0)
        precondition(deadline.scoped(to: 1).scoped(to: 2).generation == 1)
        precondition(deadline.remainingTimeInterval > 290)
        let reset = URLError(.networkConnectionLost)
        for method in ["GET", "HEAD", "POST"] {
            var request = URLRequest(url: api)
            request.httpMethod = method
            let route = try PixivTransferRoute(request, direct: true)
            var sent = PixivTransferAttempt(route: route, destination: .api, maxRetries: 1)
            let replayable = method != "POST"
            precondition(sent.shouldRetry(status: 503) == replayable)
            precondition(!sent.shouldRetry(status: 404))
            do {
                try await sent.recover(from: PixivTransferAttempt.classify(reset, tcp: false), deadline: deadline)
                precondition(replayable && sent.forceTCP)
            } catch let error as URLError {
                precondition(!replayable && error.code == .networkConnectionLost && !sent.forceTCP)
            }
            var before = PixivTransferAttempt(route: route, destination: .api, maxRetries: 1)
            try await before.recover(from: PixivTransferAttempt.classify(PixivBeforeSendFailure(reset), tcp: false), deadline: deadline)
            precondition(before.forceTCP)
            if replayable {
                let limited = PixivRequestDeadline(timeoutInterval: 0.01)
                do {
                    try await before.recover(from: reset, deadline: limited)
                    preconditionFailure("Retry backoff exceeded the shared deadline")
                } catch PixivDirectConnectionError.timedOut {}
            }
        }
    }

    @MainActor
    static func checkProbe() {
        var policy = PixivDirectTCPFallbackPolicy()
        let base = ContinuousClock.now
        let host = "https://app-api.pixiv.net:443"
        policy.record(.http3, for: host, success: false, now: base)
        precondition(policy.choose(for: host, now: base) == .http3)
        policy.record(.http3, for: host, success: false, now: base)
        for second in 1...29 {
            let time = base + .seconds(second)
            precondition(policy.choose(for: host, now: time) == .tcp)
            policy.record(.tcp, for: host, success: true, now: time)
        }
        let probe = base + .seconds(30)
        precondition(policy.choose(for: host, now: probe) == .probe)
        precondition(policy.choose(for: host, now: probe) == .tcp)
        policy.record(.probe, for: host, success: nil, now: probe)
        precondition(policy.choose(for: host, now: probe) == .probe)
        policy.record(.probe, for: host, success: true, now: probe)
        precondition(policy.choose(for: host, now: probe) == .http3)
    }

    static func response(_ code: Int, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: image, statusCode: code, httpVersion: "HTTP/2", headerFields: headers)!
    }

    static func checkStreaming() throws {
        let events = OSAllocatedUnfairLock(initialState: [Int64]())
        let body = PixivTransferBody(imageKey: "check") { received, total in
            precondition(total == 4)
            events.withLock { $0.append(received) }
        }
        try body.receive(response(200, ["Content-Length": "4"]))
        try body.append(Data([1, 2]))
        try body.append(Data([3, 4]))
        let data = try body.finish()
        precondition(data == Data([1, 2, 3, 4]))
        precondition(events.withLock { $0 } == [0, 2, 4])
        let truncated = PixivTransferBody(imageKey: "partial", progress: nil)
        try truncated.receive(response(206, ["Content-Range": "bytes 10-13/20"]))
        try truncated.append(Data([1, 2]))
        do {
            _ = try truncated.finish()
            preconditionFailure("Short range accepted")
        } catch PixivDirectConnectionError.incompleteResponse {}
    }

    @MainActor
    static func checkResume() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = PixivFileTransfer(url: url, progress: nil)
        var request = URLRequest(url: image)
        let first = try file.prepare(request: &request)
        try first.receive(response(200, ["ETag": "\"a\"", "Content-Length": "4"]))
        try first.append(Data([1, 2]))
        try first.close()
        let second = try file.prepare(request: &request)
        precondition(request.value(forHTTPHeaderField: "Range") == "bytes=2-")
        precondition(request.value(forHTTPHeaderField: "If-Range") == "\"a\"")
        do {
            try second.receive(response(206, ["ETag": "\"b\"", "Content-Range": "bytes 2-3/4"]))
            preconditionFailure("Changed entity accepted")
        } catch NetworkError.rangeNotSupported {}
        request = URLRequest(url: image)
        let final = try file.prepare(request: &request)
        try final.receive(response(206, ["ETag": "\"a\"", "Content-Range": "bytes 2-3/4"]))
        try final.append(Data([3, 4]))
        _ = try final.finish()
        let result = try Data(contentsOf: url)
        precondition(result == Data([1, 2, 3, 4]))
    }

    static func checkFrames() throws {
        let parser = PixivHTTP3ResponseParser(requestURL: api, requestMethod: "GET", maxResponseBytes: 1024, onResponse: nil, onBody: nil)
        for byte: UInt8 in [1, 3, 0, 0, 0xd9, 0, 3, 1, 2, 3] {
            try parser.append(Data([byte]))
        }
        let result = try parser.finish()
        precondition(result.response.statusCode == 200 && result.data == Data([1, 2, 3]))
        let delivered = OSAllocatedUnfairLock(initialState: Data())
        let cancelled = PixivHTTP3ResponseParser(
            requestURL: api, requestMethod: "GET", maxResponseBytes: 1024, onResponse: nil,
            onBody: { chunk in delivered.withLock { $0.append(chunk) } }
        )
        try cancelled.append(Data([1, 3, 0, 0, 0xd9, 0, 3, 1]))
        cancelled.disableCallbacks()
        do {
            try cancelled.append(Data([2, 3]))
            preconditionFailure("Received data after cancellation")
        } catch is CancellationError {}
        precondition(delivered.withLock { $0 } == Data([1]))
        let incomplete = PixivHTTP3ResponseParser(requestURL: api, requestMethod: "GET", maxResponseBytes: 1024, onResponse: nil, onBody: nil)
        try incomplete.append(Data([1, 3, 0, 0, 0xd9, 0, 3, 1]))
        do {
            _ = try incomplete.finish()
            preconditionFailure("Missing DATA bytes accepted")
        } catch PixivDirectConnectionError.incompleteResponse {}
    }
}
