import Foundation
import NativeCurl

nonisolated private struct PixivDirectEndpointKey: Hashable {
    let host: String
    let address: String
}

private actor PixivDirectEndpointHealth {
    private var scores: [PixivDirectEndpointKey: Double] = [:]
    private var latencySeconds: [PixivDirectEndpointKey: TimeInterval] = [:]
    private var unavailableUntil: [PixivDirectEndpointKey: Date] = [:]

    func ordered(_ addresses: [String], host: String) -> [String] {
        let now = Date()
        return addresses.enumerated().sorted { lhs, rhs in
            let leftKey = PixivDirectEndpointKey(host: host, address: lhs.element)
            let rightKey = PixivDirectEndpointKey(host: host, address: rhs.element)
            let leftUnavailable = (unavailableUntil[leftKey] ?? .distantPast) > now
            let rightUnavailable = (unavailableUntil[rightKey] ?? .distantPast) > now
            if leftUnavailable != rightUnavailable { return !leftUnavailable }
            if scores[leftKey, default: 1] != scores[rightKey, default: 1] { return scores[leftKey, default: 1] > scores[rightKey, default: 1] }
            let leftLatency = latencySeconds[leftKey] ?? .infinity
            let rightLatency = latencySeconds[rightKey] ?? .infinity
            return leftLatency == rightLatency ? lhs.offset < rhs.offset : leftLatency < rightLatency
        }.map(\.element)
    }

    func reportSuccess(_ address: String, host: String, latency: TimeInterval) {
        let key = PixivDirectEndpointKey(host: host, address: address)
        scores[key] = min(1, scores[key, default: 1] + 0.1)
        if latency > 0 { latencySeconds[key] = (latencySeconds[key] ?? latency) * 0.7 + latency * 0.3 }
        unavailableUntil.removeValue(forKey: key)
    }

    func reportFailure(_ address: String, host: String) {
        let key = PixivDirectEndpointKey(host: host, address: address)
        scores[key] = max(0.1, scores[key, default: 1] - 0.2)
        unavailableUntil[key] = Date().addingTimeInterval(15)
    }

    func reset() {
        scores.removeAll()
        latencySeconds.removeAll()
        unavailableUntil.removeAll()
    }
}

nonisolated struct PixivRequestDeadline: Sendable {
    private let expiresAtNanoseconds: UInt64
    private(set) var generation: UInt64?

    func scoped(to generation: UInt64) -> Self {
        var copy = self
        copy.generation = self.generation ?? generation
        return copy
    }

    init(timeoutInterval: TimeInterval) {
        let requestedInterval = timeoutInterval.isFinite ? max(0, timeoutInterval) : 60
        expiresAtNanoseconds = DispatchTime.now().uptimeNanoseconds + UInt64(requestedInterval * 1_000_000_000)
    }

    var remainingTimeInterval: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        guard expiresAtNanoseconds > now else { return 0 }
        return TimeInterval(expiresAtNanoseconds - now) / 1_000_000_000
    }

    func apply(to request: inout URLRequest) throws {
        let remaining = remainingTimeInterval
        guard remaining > 0 else { throw PixivDirectConnectionError.timedOut }
        let timeout = request.timeoutInterval.isFinite && request.timeoutInterval > 0 ? request.timeoutInterval : remaining
        request.timeoutInterval = min(timeout, remaining)
    }

    func check() throws {
        guard remainingTimeInterval > 0 else { throw PixivDirectConnectionError.timedOut }
    }
}

nonisolated func pixivCanReplay(_ request: URLRequest) -> Bool {
    switch request.httpMethod?.uppercased() ?? "GET" {
    case "GET", "HEAD": true
    default: false
    }
}

nonisolated struct PixivBeforeSendFailure: Error {
    let underlying: any Error
    init(_ underlying: any Error) { self.underlying = underlying }
}

nonisolated private struct PixivCurlKey: Hashable {
    let host: String
    let port: Int
    let address: String
    let tcp: Bool
}

// An easy handle owns its connection cache and must never be used concurrently.
nonisolated private final class PixivCurlPool: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity = 16
    private var idle: [(key: PixivCurlKey, handle: UnsafeMutableRawPointer)] = []
    private var generation: UInt64 = 0

    init() { curl_global_init(Int(CURL_GLOBAL_DEFAULT)) }

    func acquire(_ key: PixivCurlKey) throws -> (UnsafeMutableRawPointer, UInt64) {
        lock.lock()
        let current = generation
        let index = idle.lastIndex { $0.key == key }
        let handle = index.map { idle.remove(at: $0).handle }
        lock.unlock()
        guard let handle = handle ?? curl_easy_init() else { throw PixivDirectConnectionError.allEndpointsFailed }
        return (handle, current)
    }

    func release(_ handle: UnsafeMutableRawPointer, key: PixivCurlKey, generation: UInt64) {
        lock.lock()
        guard self.generation == generation else {
            lock.unlock()
            curl_easy_cleanup(handle)
            return
        }
        let evicted = idle.count == capacity ? idle.removeFirst().handle : nil
        idle.append((key, handle))
        lock.unlock()
        if let evicted { curl_easy_cleanup(evicted) }
    }

    func reset() {
        lock.lock()
        generation &+= 1
        let handles = idle
        idle = []
        lock.unlock()
        handles.forEach { curl_easy_cleanup($0.handle) }
    }
}

nonisolated private final class PixivCurlTransfer: @unchecked Sendable {
    let request: URLRequest
    let deadline: PixivRequestDeadline
    let firstResponseDeadline: DispatchTime
    let onResponse: (@Sendable (HTTPURLResponse) throws -> Void)?
    let onBody: (@Sendable (Data) throws -> Void)?
    private let lock = NSRecursiveLock()
    private var cancelled = false
    var reachedSendPhase = false
    private(set) var error: Error?
    private(set) var response: HTTPURLResponse?
    private(set) var data = Data()
    private(set) var bodyBytes: Int64 = 0
    private var status = 0
    private var fields: [String: String] = [:]
    private var headerBytes = 0
    private var responseDelivered = false
    private let maxResponseBytes = 128 * 1024 * 1024

    init(request: URLRequest, deadline: PixivRequestDeadline, firstResponseDeadline: DispatchTime, onResponse: (@Sendable (HTTPURLResponse) throws -> Void)?, onBody: (@Sendable (Data) throws -> Void)?) {
        self.request = request
        self.deadline = deadline
        self.firstResponseDeadline = firstResponseDeadline
        self.onResponse = onResponse
        self.onBody = onBody
    }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    var headerTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return response == nil && DispatchTime.now() >= firstResponseDeadline
    }

    func endpointRetryFailure(_ cause: Error) -> Error? {
        guard error == nil, bodyBytes == 0, response == nil || onResponse == nil,
              let failure = cause as? PixivDirectConnectionError, failure.isRetryable else { return nil }
        if pixivCanReplay(request) { return failure }
        guard !reachedSendPhase else { return nil }
        return PixivBeforeSendFailure(failure)
    }

    func receiveHeader(_ bytes: UnsafeRawPointer, count: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, error == nil else { return 0 }
        headerBytes += count
        guard headerBytes <= 128 * 1024,
              let line = String(data: Data(bytes: bytes, count: count), encoding: .isoLatin1) else {
            error = PixivDirectConnectionError.invalidResponse
            return 0
        }
        if line.hasPrefix("HTTP/") {
            let parts = line.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2, let code = Int(parts[1]) else { error = PixivDirectConnectionError.invalidResponse; return 0 }
            status = code
            fields.removeAll()
            responseDelivered = false
        } else if line == "\r\n" || line == "\n" {
            if (100...199).contains(status) || responseDelivered { return count }
            var responseFields = fields
            if onBody == nil, fields.contains(where: { $0.key.lowercased() == "content-encoding" && $0.value.lowercased() != "identity" }) {
                responseFields = fields.filter { !["content-encoding", "content-length"].contains($0.key.lowercased()) }
            }
            guard status >= 200, let url = request.url,
                  let result = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: responseFields) else {
                error = PixivDirectConnectionError.invalidResponse
                return 0
            }
            response = result
            do { try onResponse?(result); responseDelivered = true } catch { self.error = error; return 0 }
        } else if let colon = line.firstIndex(of: ":"), !responseDelivered {
            let name = String(line[..<colon])
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = fields[name] { fields[name] = existing + ", " + value } else { fields[name] = value }
        }
        return count
    }

    func receiveBody(_ bytes: UnsafeRawPointer, count: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, error == nil else { return 0 }
        guard responseDelivered else { error = PixivDirectConnectionError.invalidResponse; return 0 }
        if onBody == nil && count > maxResponseBytes - data.count {
            error = PixivDirectConnectionError.responseTooLarge
            return 0
        }
        do {
            if let onBody {
                try onBody(Data(bytes: bytes, count: count))
            } else {
                data.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
            }
            bodyBytes += Int64(count)
        } catch { self.error = error; return 0 }
        return count
    }
}

nonisolated private let pixivCurlPrereqCallback: curl_prereq_callback = { userdata, _, _, _, _ in
    guard let userdata else { return CURL_PREREQFUNC_ABORT }
    let transfer = Unmanaged<PixivCurlTransfer>.fromOpaque(userdata).takeUnretainedValue()
    transfer.reachedSendPhase = true
    return CURL_PREREQFUNC_OK
}

nonisolated private let pixivCurlHeaderCallback: curl_write_callback = { ptr, size, nmemb, userdata in
    guard let ptr, let userdata else { return 0 }
    let (count, overflow) = size.multipliedReportingOverflow(by: nmemb)
    guard !overflow else { return 0 }
    return Unmanaged<PixivCurlTransfer>.fromOpaque(userdata).takeUnretainedValue().receiveHeader(ptr, count: count)
}

nonisolated private let pixivCurlBodyCallback: curl_write_callback = { ptr, size, nmemb, userdata in
    guard let ptr, let userdata else { return 0 }
    let (count, overflow) = size.multipliedReportingOverflow(by: nmemb)
    guard !overflow else { return 0 }
    return Unmanaged<PixivCurlTransfer>.fromOpaque(userdata).takeUnretainedValue().receiveBody(ptr, count: count)
}

nonisolated private let pixivCurlProgressCallback: curl_xferinfo_callback = { userdata, _, _, _, _ in
    guard let userdata else { return 1 }
    let transfer = Unmanaged<PixivCurlTransfer>.fromOpaque(userdata).takeUnretainedValue()
    return transfer.isCancelled || transfer.deadline.remainingTimeInterval <= 0 || transfer.headerTimedOut ? 1 : 0
}

nonisolated final class PixivDirectConnection: @unchecked Sendable {
    static let shared = PixivDirectConnection()
    private let pool = PixivCurlPool()
    private let endpointHealth = PixivDirectEndpointHealth()
    private let fallbackAddresses = ["104.18.42.239", "172.64.145.17"]
    private init() {}

    func data(for request: URLRequest, deadline: PixivRequestDeadline? = nil) async throws -> (Data, HTTPURLResponse) {
        let (transfer, response) = try await perform(request, deadline: deadline, tcp: false, onResponse: nil, onBody: nil)
        return (transfer.data, response)
    }

    func tcpData(for request: URLRequest, deadline: PixivRequestDeadline? = nil) async throws -> (Data, HTTPURLResponse) {
        let (transfer, response) = try await perform(request, deadline: deadline, tcp: true, onResponse: nil, onBody: nil)
        return (transfer.data, response)
    }

    func stream(for request: URLRequest, deadline: PixivRequestDeadline? = nil, onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void, onBody: @escaping @Sendable (Data) throws -> Void) async throws -> (HTTPURLResponse, Int64) {
        let (transfer, response) = try await perform(request, deadline: deadline, tcp: false, onResponse: onResponse, onBody: onBody)
        return (response, transfer.bodyBytes)
    }

    func tcpStream(for request: URLRequest, deadline: PixivRequestDeadline? = nil, onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void, onBody: @escaping @Sendable (Data) throws -> Void) async throws -> (HTTPURLResponse, Int64) {
        let (transfer, response) = try await perform(request, deadline: deadline, tcp: true, onResponse: onResponse, onBody: onBody)
        return (response, transfer.bodyBytes)
    }

    func networkPathChanged() async {
        pool.reset()
        await PixivDirectDNSResolver.shared.reset()
        await endpointHealth.reset()
    }

    private func perform(_ request: URLRequest, deadline requestedDeadline: PixivRequestDeadline?, tcp: Bool, onResponse: (@Sendable (HTTPURLResponse) throws -> Void)?, onBody: (@Sendable (Data) throws -> Void)?) async throws -> (PixivCurlTransfer, HTTPURLResponse) {
        let deadline = requestedDeadline ?? PixivRequestDeadline(timeoutInterval: request.timeoutInterval)
        guard let url = request.url, let host = url.host, url.scheme?.lowercased() == "https", (1...65535).contains(url.port ?? 443), request.httpBodyStream == nil else { throw PixivDirectConnectionError.invalidRequest }
        guard PixivNetworkConfiguration.supportsHTTP3DirectConnection(host: host) else { throw PixivDirectConnectionError.unsupportedHost }
        let headersSize = (request.allHTTPHeaderFields ?? [:]).reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 4 }
        guard (request.httpBody?.count ?? 0) + headersSize <= 32 * 1024 * 1024 else { throw PixivDirectConnectionError.requestTooLarge }
        try deadline.check()
        let candidates = await PixivDirectDNSResolver.shared.addresses(for: host, fallbackAddresses: fallbackAddresses, deadline: deadline)
        let addresses = await endpointHealth.ordered(candidates, host: host)
        guard !addresses.isEmpty else { throw PixivBeforeSendFailure(PixivDirectConnectionError.allEndpointsFailed) }
        let firstResponseDeadline = DispatchTime.now() + min(deadline.remainingTimeInterval, tcp ? 8 : 10)
        var lastError: Error?
        for address in addresses {
            try Task.checkCancellation()
            try deadline.check()
            guard DispatchTime.now() < firstResponseDeadline else { throw lastError ?? PixivDirectConnectionError.timedOut }
            let transfer = PixivCurlTransfer(request: request, deadline: deadline, firstResponseDeadline: firstResponseDeadline, onResponse: onResponse, onBody: onBody)
            let key = PixivCurlKey(host: host.lowercased(), port: url.port ?? 443, address: address, tcp: tcp)
            let started = Date()
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        DispatchQueue.global(qos: .utility).async {
                            do { try self.run(transfer, key: key); continuation.resume() } catch { continuation.resume(throwing: error) }
                        }
                    }
                } onCancel: { transfer.cancel() }
                try Task.checkCancellation()
                try deadline.check()
                guard let response = transfer.response else { throw PixivDirectConnectionError.invalidResponse }
                await endpointHealth.reportSuccess(address, host: host, latency: Date().timeIntervalSince(started))
                return (transfer, response)
            } catch is CancellationError { throw CancellationError() } catch {
                guard let failure = transfer.endpointRetryFailure(error) else { throw error }
                lastError = failure
                await endpointHealth.reportFailure(address, host: host)
            }
        }
        throw lastError ?? PixivDirectConnectionError.allEndpointsFailed
    }

    private func run(_ transfer: PixivCurlTransfer, key: PixivCurlKey) throws {
        let (handle, generation) = try pool.acquire(key)
        var headers: UnsafeMutablePointer<curl_slist>?
        var resolve: UnsafeMutablePointer<curl_slist>?
        defer {
            curl_easy_reset(handle)
            curl_slist_free_all(headers)
            curl_slist_free_all(resolve)
            pool.release(handle, key: key, generation: generation)
        }
        func check(_ code: CURLcode) throws {
            guard code == CURLE_OK else { throw PixivDirectConnectionError.transportFailure(String(cString: curl_easy_strerror(code)), isRetryable: false) }
        }
        func long(_ option: CURLoption, _ value: Int) throws { try check(native_curl_setopt_long(handle, option, value)) }
        func string(_ option: CURLoption, _ value: String) throws { try value.withCString { try check(native_curl_setopt_string(handle, option, $0)) } }
        let request = transfer.request
        guard let url = request.url else { throw PixivDirectConnectionError.invalidRequest }
        try string(CURLOPT_URL, url.absoluteString)
        try string(CURLOPT_PROXY, "")
        try long(CURLOPT_NOSIGNAL, 1)
        try long(CURLOPT_SSL_VERIFYPEER, 1)
        try long(CURLOPT_SSL_VERIFYHOST, 2)
        try long(CURLOPT_FOLLOWLOCATION, 0)
        try long(CURLOPT_HTTP_VERSION, key.tcp ? Int(CURL_HTTP_VERSION_1_1) : Int(CURL_HTTP_VERSION_3ONLY))
        let context = Unmanaged.passUnretained(transfer).toOpaque()
        if !pixivCanReplay(request) {
            try long(CURLOPT_FRESH_CONNECT, 1)
            try check(native_curl_setopt_prereq_callback(handle, CURLOPT_PREREQFUNCTION, pixivCurlPrereqCallback))
            try check(native_curl_setopt_pointer(handle, CURLOPT_PREREQDATA, context))
        }
        try long(CURLOPT_CONNECTTIMEOUT_MS, max(1, Int(min(3.5, transfer.deadline.remainingTimeInterval) * 1000)))
        try long(CURLOPT_TIMEOUT_MS, max(1, Int(transfer.deadline.remainingTimeInterval * 1000)))
        try long(CURLOPT_LOW_SPEED_LIMIT, 1)
        try long(CURLOPT_LOW_SPEED_TIME, 30)
        try long(CURLOPT_NOPROGRESS, 0)
        try check(native_curl_setopt_progress_callback(handle, CURLOPT_XFERINFOFUNCTION, pixivCurlProgressCallback))
        try check(native_curl_setopt_pointer(handle, CURLOPT_XFERINFODATA, context))
        try check(native_curl_setopt_write_callback(handle, CURLOPT_HEADERFUNCTION, pixivCurlHeaderCallback))
        try check(native_curl_setopt_pointer(handle, CURLOPT_HEADERDATA, context))
        try check(native_curl_setopt_write_callback(handle, CURLOPT_WRITEFUNCTION, pixivCurlBodyCallback))
        try check(native_curl_setopt_pointer(handle, CURLOPT_WRITEDATA, context))
        let address = key.address.contains(":") ? "[\(key.address)]" : key.address
        resolve = curl_slist_append(nil, "\(key.host):\(key.port):\(address)")
        guard let resolve else { throw PixivDirectConnectionError.allEndpointsFailed }
        try check(native_curl_setopt_pointer(handle, CURLOPT_RESOLVE, UnsafeMutableRawPointer(resolve)))
        let method = request.httpMethod?.uppercased() ?? "GET"
        try string(CURLOPT_CUSTOMREQUEST, method)
        if method == "HEAD" { try long(CURLOPT_NOBODY, 1) }
        let body = request.httpBody
        if let body {
            try check(native_curl_setopt_off_t(handle, CURLOPT_POSTFIELDSIZE_LARGE, curl_off_t(body.count)))
            try body.withUnsafeBytes { bytes in
                // COPYPOSTFIELDS copies exactly POSTFIELDSIZE bytes, including embedded NULs.
                if let base = bytes.baseAddress {
                    try check(native_curl_setopt_pointer(handle, CURLOPT_COPYPOSTFIELDS, UnsafeMutableRawPointer(mutating: base)))
                } else {
                    try "".withCString { try check(native_curl_setopt_pointer(handle, CURLOPT_COPYPOSTFIELDS, UnsafeMutableRawPointer(mutating: $0))) }
                }
            }
        }
        var fields = request.allHTTPHeaderFields ?? [:]
        let connectionTokens = fields.first { $0.key.lowercased() == "connection" }?.value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? []
        let excluded = Set(["host", "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "content-length", "accept-encoding"]).union(connectionTokens)
        let identity = fields.first { $0.key.lowercased() == "accept-encoding" }?.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "identity"
        if !fields.keys.contains(where: { $0.lowercased() == "user-agent" }) { fields["User-Agent"] = "PixivIOSApp/7.13.3 (iOS 14.6; iPhone13,2)" }
        // Aggregated responses are decoded by libcurl as bytes arrive, enforcing the limit on decoded data.
        try string(CURLOPT_ACCEPT_ENCODING, identity || transfer.onBody != nil ? "identity" : "gzip")
        if transfer.onBody != nil { try long(CURLOPT_HTTP_CONTENT_DECODING, 0) }
        for (name, value) in fields where !excluded.contains(name.lowercased()) {
            guard !name.contains("\r"), !name.contains("\n"), !value.contains("\r"), !value.contains("\n") else { throw PixivDirectConnectionError.invalidRequest }
            guard let next = curl_slist_append(headers, "\(name): \(value)") else { throw PixivDirectConnectionError.allEndpointsFailed }
            headers = next
        }
        if let headers { try check(native_curl_setopt_pointer(handle, CURLOPT_HTTPHEADER, UnsafeMutableRawPointer(headers))) }
        if transfer.isCancelled { throw CancellationError() }
        let code = curl_easy_perform(handle)
        if transfer.isCancelled { throw CancellationError() }
        if let error = transfer.error { throw error }
        if transfer.deadline.remainingTimeInterval <= 0 || transfer.headerTimedOut { throw PixivDirectConnectionError.timedOut }
        guard code == CURLE_OK else {
            if code == CURLE_BAD_CONTENT_ENCODING { throw PixivDirectConnectionError.contentDecodingFailed }
            let retryable = code == CURLE_OPERATION_TIMEDOUT || code == CURLE_COULDNT_CONNECT || code == CURLE_COULDNT_RESOLVE_HOST || code == CURLE_SEND_ERROR || code == CURLE_RECV_ERROR || code == CURLE_GOT_NOTHING || code == CURLE_HTTP3 || code == CURLE_QUIC_CONNECT_ERROR || code == CURLE_PARTIAL_FILE
            throw PixivDirectConnectionError.transportFailure(String(cString: curl_easy_strerror(code)), isRetryable: retryable)
        }
    }
}
