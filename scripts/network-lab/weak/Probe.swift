import Foundation
import CryptoKit
import NativeCurl
import os

nonisolated struct AppLog {
    static let network = AppLog()
    private let logger = Logger(subsystem: "network-lab", category: "http3")

    func debug(_ message: AppLogMessage) { logger.debug("\(message.text)") }
    func info(_ message: AppLogMessage) { logger.info("\(message.text)") }
    func notice(_ message: AppLogMessage) {
        logger.notice("\(message.text)")
        if Lab.scenario == "public", message.text.hasPrefix("direct timing ") {
            FileHandle.standardError.write(Data((message.text + "\n").utf8))
        }
    }
    func error(_ message: AppLogMessage) {
        logger.error("\(message.text)")
        if Lab.scenario == "public" { FileHandle.standardError.write(Data((message.text + "\n").utf8)) }
    }
}

struct Measurement: Encodable, Sendable {
    let id: String
    let outcome: String
    let ms: Int
    let attempts: [String]
}

private struct Trial: Encodable {
    let cpuMs: Double
    let requests: [Measurement]
}

@main enum Lab {
    static let ca = CommandLine.arguments[1]
    static let scenario = CommandLine.arguments[4]
    static let policy = CommandLine.arguments[5]
    static let parameter = Int(policy.split(separator: ":").last ?? "") ?? 0
    static let perAddress = policy.hasPrefix("budget:")
    static let headerSeconds = perAddress || policy.hasPrefix("short:") ? Double(parameter) / 1000 : 10
    @TaskLocal static var trace: OSAllocatedUnfairLock<[String]>?
    @TaskLocal static var pin: String?
    @MainActor static let coordinator = PixivTransferCoordinator()
    @MainActor static var recent: [Int] = []
    @MainActor static var leader = "A"
    static let secondary = PixivCurlMulti()

    static func pool(_ shared: PixivCurlMulti, host: String) -> PixivCurlMulti {
        policy == "split" && host == "image.lab.test" ? secondary : shared
    }

    static func port(_ address: String) -> String {
        precondition(address == "A" || address == "B")
        return CommandLine.arguments[address == "A" ? 2 : 3]
    }

    static func order(_ addresses: [String]) -> [String] {
        if let pin { return [pin] }
        if policy == "single" { return ["A"] }
        if policy == "distinct", let tried = trace?.withLock({ $0 }), !tried.isEmpty {
            let remaining = addresses.filter { !tried.contains($0) }
            if !remaining.isEmpty { return remaining }
        }
        guard ["reuse", "fresh", "switch", "both"].contains(policy) else { return addresses }
        let first = trace?.withLock { $0.first } ?? addresses[0]
        if policy == "switch" || policy == "both", trace?.withLock({ !$0.isEmpty }) == true {
            return [first == "A" ? "B" : "A"]
        }
        return [first]
    }

    static var fresh: Bool {
        (policy == "fresh" || policy == "both") && trace?.withLock { $0.count > 1 } == true
    }

    static func record(_ address: String) {
        trace?.withLock { $0.append(address) }
    }

    @MainActor static func send(_ request: URLRequest, retries: Int) async throws -> String {
        let (data, response) = try await coordinator.send(request, maxRetries: retries)
        guard let url = request.url, response.statusCode == 200, data == Data(url.path.utf8),
              let edge = response.value(forHTTPHeaderField: "X-Edge"), edge == "A" || edge == "B" else {
            throw PixivDirectConnectionError.invalidResponse
        }
        return edge
    }

    @MainActor static func race(_ request: URLRequest, after delay: Int) async throws -> String {
        let first = policy == "leader" ? leader : "A"
        return try await withThrowingTaskGroup(of: String.self) { group in
            defer { group.cancelAll() }
            for edge in [first, first == "A" ? "B" : "A"] {
                group.addTask {
                    if edge != first { try await Task.sleep(for: .milliseconds(delay)) }
                    try Task.checkCancellation()
                    return try await $pin.withValue(edge) { try await send(request, retries: 0) }
                }
            }
            var last: Error = PixivDirectConnectionError.allEndpointsFailed
            while let result = await group.nextResult() {
                switch result {
                case .success(let edge): return edge
                case .failure(let error): last = error
                }
            }
            throw last
        }
    }

    @MainActor static func measure(_ id: String) async -> Measurement {
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let start = DispatchTime.now().uptimeNanoseconds
        let outcome = await $trace.withValue(log) {
            let cross = scenario.hasPrefix("cross-") && id == "q1"
            let host = cross ? "image.lab.test" : "api.lab.test"
            let autocomplete = ["interactive", "post", "range", "no-retry"].contains(policy) && id != "warm"
            let path = autocomplete ? "v2/search/autocomplete?word=\(id)" : id
            guard let url = URL(string: "https://\(host)/" + path) else { return "invalidURL" }
            var request = URLRequest(url: url)
            if scenario == "deadline" { request.timeoutInterval = 0.5 }
            if policy == "post" { request.httpMethod = "POST" }
            if policy == "range" { request.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
            do {
                if policy == "leader" && id != "warm" {
                    return try await race(request, after: 1000)
                }
                if id != "warm", policy.hasPrefix("hedge:") || policy == "adaptive" {
                    let delay = policy == "adaptive" ? min(2000, max(500, 3 * (recent.sorted().dropFirst(recent.count / 2).first ?? 350))) : parameter
                    return try await race(request, after: delay)
                }
                return try await send(request, retries: perAddress || policy == "no-retry" ? 0 : 1)
            } catch is CancellationError {
                return "cancelled"
            } catch PixivDirectConnectionError.transportFailure(let detail, _)
                where detail == String(cString: curl_easy_strerror(CURLE_OPERATION_TIMEDOUT)) {
                return "curlTimeout"
            } catch {
                let detail = String(describing: error)
                return detail.replacingOccurrences(of: #"[\s:]+"#, with: "_", options: .regularExpression)
            }
        }
        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        if outcome == "A" || outcome == "B" {
            recent.append(elapsed)
            leader = outcome
        }
        return Measurement(id: id, outcome: outcome, ms: elapsed, attempts: log.withLock { $0 })
    }

    @MainActor static func verifyPublicRoutes() async throws {
        let api = URLRequest(url: URL(string: "https://app-api.pixiv.net/v2/search/autocomplete?word=cat")!)
        let (_, response) = try await coordinator.send(api)
        guard response.statusCode == 400 else { throw NetworkError.httpError(response.statusCode) }
        var image = URLRequest(url: URL(string: "https://i.pximg.net/c/260x260_80/img-master/img/2025/06/19/17/30/01/131734918_p0_square1200.jpg")!)
        image.setValue("https://www.pixiv.net/", forHTTPHeaderField: "Referer")
        let (full, complete) = try await coordinator.send(image, destination: .image("thumbnail", nil))
        let digest = SHA256.hash(data: full).map { String(format: "%02x", $0) }.joined()
        guard complete.statusCode == 200, digest == "332aa8c7f04a332d813cbf27813104df27d2dd50f5155667aac5227ecddac08c" else {
            throw NetworkError.invalidResponse
        }
        image.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (part, partial) = try await coordinator.send(image, destination: .image("range", nil))
        guard partial.statusCode == 206, part.count == 1024, full.prefix(1024) == part else { throw NetworkError.invalidResponse }
        print("\(policy) API=400 thumbnail=200 sha256=\(digest) range=206 bytes=\(part.count)")
    }

    @MainActor static func main() async throws {
        if scenario == "public" {
            do { try await verifyPublicRoutes() } catch {
                FileHandle.standardError.write(Data("\(policy): \(error)\n".utf8))
                exit(1)
            }
            return
        }
        let cpuStart = clock()
        var results: [Measurement] = []
        if ["stale", "partial", "flip", "idle", "cancel", "typing"].contains(scenario) {
            results.append(await measure("warm"))
        }
        if scenario == "stale" { try await Task.sleep(for: .milliseconds(250)) }
        if scenario == "idle" { try await Task.sleep(for: .seconds(32)) }
        if scenario.hasPrefix("cross-") {
            let api = Task { await measure("q0") }
            try await Task.sleep(for: .milliseconds(40))
            let image = await measure("q1")
            results.append(await api.value)
            results.append(image)
        } else if scenario == "typing" {
            var tasks: [Task<Measurement, Never>] = []
            for i in 0..<4 {
                tasks.last?.cancel()
                tasks.append(Task { await measure("q\(i)") })
                if i < 3 { try await Task.sleep(for: .milliseconds(250)) }
            }
            for task in tasks { results.append(await task.value) }
        } else {
            let count = ["partial", "fanout", "cancel"].contains(scenario) ? 4 : (scenario == "home" ? 3 : 1)
            let requests = (0..<count).map { i in Task { await measure("q\(i)") } }
            if scenario == "cancel" {
                try await Task.sleep(for: .milliseconds(250))
                requests.forEach { $0.cancel() }
            }
            for task in requests { results.append(await task.value) }
        }
        if ["flip", "cancel", "stale", "burst3000"].contains(scenario) {
            results.append(await measure("after"))
        }
        let cpu = Double(clock() - cpuStart) * 1000 / Double(CLOCKS_PER_SEC)
        let data = try JSONEncoder().encode(Trial(cpuMs: cpu, requests: results))
        FileHandle.standardOutput.write(data)
    }
}
