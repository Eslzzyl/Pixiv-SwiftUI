import Foundation
import NativeCurl
import os

nonisolated private struct PixivDirectEndpointKey: Hashable {
    let host: String
    let address: String
}

private actor PixivDirectEndpointHealth {
    private var scores: [PixivDirectEndpointKey: Double] = [:]
    private var latencySeconds: [PixivDirectEndpointKey: TimeInterval] = [:]
    private var unavailableUntil: [PixivDirectEndpointKey: Date] = [:]
    private var lastStall: [PixivDirectEndpointKey: ContinuousClock.Instant] = [:]

    func ordered(_ addresses: [String], host: String, allowReserve: Bool = false) -> [String] {
        let now = Date()
        var candidates = addresses
        if allowReserve, ["app-api.pixiv.net", "i.pximg.net", "s.pximg.net"].contains(host), !addresses.isEmpty,
           addresses.allSatisfy({ (unavailableUntil[PixivDirectEndpointKey(host: host, address: $0)] ?? .distantPast) > now }) {
            for extra in ["104.18.10.118", "104.18.11.118", "172.64.145.1"] where !candidates.contains(extra) {
                candidates.append(extra)
            }
        }
        return candidates.enumerated().sorted { lhs, rhs in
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

    func reportSlower(_ address: String, host: String) {
        let key = PixivDirectEndpointKey(host: host, address: address)
        scores[key] = max(0.1, scores[key, default: 1] - 0.1)
    }

    func maximumConnectionAge(_ address: String, host: String) -> Int? {
        let key = PixivDirectEndpointKey(host: host, address: address)
        guard let stall = lastStall[key] else { return nil }
        let seconds = stall.duration(to: .now).components.seconds
        guard seconds < 120 else {
            lastStall.removeValue(forKey: key)
            return nil
        }
        return max(1, Int(seconds))
    }

    func reportFailure(_ address: String, host: String, sent: Bool) {
        let key = PixivDirectEndpointKey(host: host, address: address)
        if sent { lastStall[key] = .now }
        scores[key] = max(0.1, scores[key, default: 1] - 0.2)
        unavailableUntil[key] = Date().addingTimeInterval(15)
    }

    func reset() {
        scores.removeAll()
        latencySeconds.removeAll()
        unavailableUntil.removeAll()
        lastStall.removeAll()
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

nonisolated private final class PixivCurlTransfer: @unchecked Sendable {
    var headers: UnsafeMutablePointer<curl_slist>?
    var connectTo: UnsafeMutablePointer<curl_slist>?
    let errorBuffer: UnsafeMutablePointer<CChar>
    let request: URLRequest
    let deadline: PixivRequestDeadline
    let firstResponseDeadline: DispatchTime
    let onResponse: (@Sendable (HTTPURLResponse) throws -> Void)?
    let onBody: (@Sendable (Data) throws -> Void)?
    var reachedSendPhase = false
    private(set) var error: Error?
    private(set) var response: HTTPURLResponse?
    private(set) var data = Data()
    private(set) var bodyBytes: Int64 = 0
    private var status = 0
    private var fields: [String: String] = [:]
    private var headerBytes = 0
    private var responseDelivered = false
    private let maxResponseBytes: Int

    init(request: URLRequest, deadline: PixivRequestDeadline, firstResponseDeadline: DispatchTime, onResponse: (@Sendable (HTTPURLResponse) throws -> Void)?, onBody: (@Sendable (Data) throws -> Void)?) {
        errorBuffer = .allocate(capacity: Int(CURL_ERROR_SIZE))
        errorBuffer.initialize(repeating: 0, count: Int(CURL_ERROR_SIZE))
        self.request = request
        maxResponseBytes = request.url?.path == "/dns-query" ? 65_535 : 128 * 1024 * 1024
        self.deadline = deadline
        self.firstResponseDeadline = firstResponseDeadline
        self.onResponse = onResponse
        self.onBody = onBody
    }

    deinit {
        curl_slist_free_all(headers)
        curl_slist_free_all(connectTo)
        errorBuffer.deinitialize(count: Int(CURL_ERROR_SIZE))
        errorBuffer.deallocate()
    }

    var headerTimedOut: Bool {
        response == nil && DispatchTime.now() >= firstResponseDeadline
    }

    func logMetrics(_ handle: UnsafeMutableRawPointer, id: UUID?, host: String, address: String, code: CURLcode?, fresh: Bool) {
        func value(_ info: CURLINFO) -> curl_off_t {
            var result: curl_off_t = 0
            return native_curl_getinfo_off_t(handle, info, &result) == CURLE_OK ? result : -1
        }
        var connections = 0
        var primary: UnsafeMutablePointer<CChar>?
        native_curl_getinfo_long(handle, CURLINFO_NUM_CONNECTS, &connections)
        native_curl_getinfo_string(handle, CURLINFO_PRIMARY_IP, &primary)
        let peer = primary.map { String(cString: $0) } ?? "-"
        let result = code.map { String($0.rawValue) } ?? "interrupted"
        AppLog.network.notice("direct timing id=\(id?.uuidString ?? "dns") host=\(host) address=\(address) peer=\(peer) curlCode=\(result) status=\(response?.statusCode ?? 0) connID=\(value(CURLINFO_CONN_ID)) newConnections=\(connections) fresh=\(fresh) reachedSendPhase=\(reachedSendPhase) queueUs=\(value(CURLINFO_QUEUE_TIME_T)) connectUs=\(value(CURLINFO_CONNECT_TIME_T)) tlsUs=\(value(CURLINFO_APPCONNECT_TIME_T)) firstByteUs=\(value(CURLINFO_STARTTRANSFER_TIME_T)) totalUs=\(value(CURLINFO_TOTAL_TIME_T))")
    }

    func endpointRetryFailure(_ cause: Error) -> Error? {
        guard error == nil, bodyBytes == 0, response == nil || onResponse == nil,
              let failure = cause as? PixivDirectConnectionError, failure.isRetryable else { return nil }
        if pixivCanReplay(request) { return failure }
        guard !reachedSendPhase else { return nil }
        return PixivBeforeSendFailure(failure)
    }

    func receiveHeader(_ bytes: UnsafeRawPointer, count: Int) -> Int {
        guard error == nil else { return 0 }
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
        guard error == nil else { return 0 }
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
    return transfer.deadline.remainingTimeInterval <= 0 || transfer.headerTimedOut ? 1 : 0
}

nonisolated final class PixivDirectConnection: @unchecked Sendable {
    static let shared = PixivDirectConnection(usesECH: false)
    static let encrypted = PixivDirectConnection(usesECH: true)
    private let usesECH: Bool
    private let multi = PixivCurlMulti()
    private let endpointHealth = PixivDirectEndpointHealth()
    private let competing = OSAllocatedUnfairLock(initialState: false)
    private let fallbackAddresses = ["104.18.42.239", "172.64.145.17"]
    private enum Route {
        case pixiv
        case dnsBootstrap(String)
        case echBootstrap
    }
    private init(usesECH: Bool) { self.usesECH = usesECH }

    func data(for request: URLRequest, deadline: PixivRequestDeadline, attempts: PixivDirectAttempts) async throws -> (Data, HTTPURLResponse) {
        let (transfer, response) = try await perform(request, deadline: deadline, onResponse: nil, onBody: nil, attempts: attempts)
        return (transfer.data, response)
    }

    func stream(for request: URLRequest, deadline: PixivRequestDeadline, attempts: PixivDirectAttempts, onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void, onBody: @escaping @Sendable (Data) throws -> Void) async throws -> (HTTPURLResponse, Int64) {
        let (transfer, response) = try await perform(request, deadline: deadline, onResponse: onResponse, onBody: onBody, attempts: attempts)
        return (response, transfer.bodyBytes)
    }

    func echBootstrap(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let deadline = PixivRequestDeadline(timeoutInterval: request.timeoutInterval)
        let (transfer, response) = try await perform(request, deadline: deadline, onResponse: nil, onBody: nil, route: .echBootstrap)
        return (transfer.data, response)
    }

    func dataForDNSQuery<Value: Sendable>(_ request: URLRequest, decode: @escaping @Sendable (Data, HTTPURLResponse) -> Value?) async throws -> Value {
        let deadline = PixivRequestDeadline(timeoutInterval: request.timeoutInterval)
        try deadline.check()
        let addresses = await endpointHealth.ordered(fallbackAddresses, host: "cloudflare-dns.com")
        return try await Self.performDNSRace(addresses: addresses, deadline: deadline) { address in
            let (transfer, response) = try await self.perform(request, deadline: deadline, onResponse: nil, onBody: nil, route: .dnsBootstrap(address))
            guard let value = decode(transfer.data, response) else { throw PixivDirectConnectionError.invalidResponse }
            return value
        }
    }

    private static func performDNSRace<Value: Sendable>(addresses: [String], deadline: PixivRequestDeadline, operation: @escaping @Sendable (String) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        try deadline.check()
        return try await withThrowingTaskGroup(of: Value.self) { group in
            defer { group.cancelAll() }
            for (index, address) in addresses.enumerated() {
                group.addTask {
                    if index > 0 {
                        let delay = min(0.25 * Double(index), deadline.remainingTimeInterval)
                        try await Task.sleep(for: .seconds(delay))
                    }
                    try Task.checkCancellation()
                    try deadline.check()
                    return try await operation(address)
                }
            }
            var lastError: any Error = PixivDirectConnectionError.allEndpointsFailed
            while let result = await group.nextResult() {
                try Task.checkCancellation()
                switch result {
                case let .success(value):
                    try deadline.check()
                    return value
                case let .failure(error):
                    lastError = error
                }
            }
            try deadline.check()
            throw lastError
        }
    }

    func networkPathChanged() async {
        multi.reset()
        Self.encrypted.multi.reset()
        await PixivDirectDNSResolver.shared.reset()
        await PixivECHResolver.shared.reset()
        await endpointHealth.reset()
        await Self.encrypted.endpointHealth.reset()
    }

    private typealias Response = (PixivCurlTransfer, HTTPURLResponse)

    private func perform(_ request: URLRequest, deadline: PixivRequestDeadline, onResponse: (@Sendable (HTTPURLResponse) throws -> Void)?, onBody: (@Sendable (Data) throws -> Void)?, attempts: PixivDirectAttempts? = nil, route: Route = .pixiv) async throws -> Response {
        guard let url = request.url, let host = url.host, url.scheme?.lowercased() == "https", (1...65535).contains(url.port ?? 443), request.httpBodyStream == nil else { throw PixivDirectConnectionError.invalidRequest }
        switch route {
        case .pixiv:
            guard PixivNetworkConfiguration.supportsHTTP3DirectConnection(host: host) else { throw PixivDirectConnectionError.unsupportedHost }
        case .dnsBootstrap:
            guard host == "cloudflare-dns.com", (url.port ?? 443) == 443 else { throw PixivDirectConnectionError.unsupportedHost }
        case .echBootstrap:
            guard url.absoluteString == "https://223.5.5.5/dns-query", request.httpMethod == "POST" else {
                throw PixivDirectConnectionError.unsupportedHost
            }
        }
        let headersSize = (request.allHTTPHeaderFields ?? [:]).reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 4 }
        guard (request.httpBody?.count ?? 0) + headersSize <= 32 * 1024 * 1024 else { throw PixivDirectConnectionError.requestTooLarge }
        try deadline.check()
        let addresses: [String]
        let ech: String?
        switch route {
        case .pixiv:
            let candidates: [String]
            if usesECH {
                ech = try await PixivECHResolver.shared.configuration()
                candidates = ["104.18.10.118", "104.18.11.118"]
            } else {
                ech = nil
                candidates = await PixivDirectDNSResolver.shared.addresses(for: host, fallbackAddresses: fallbackAddresses, deadline: deadline)
            }
            let ordered = await endpointHealth.ordered(candidates, host: host, allowReserve: !usesECH)
            addresses = attempts?.candidates(ordered) ?? ordered
        case let .dnsBootstrap(address):
            ech = nil
            addresses = [address]
        case .echBootstrap:
            ech = nil
            addresses = [host]
        }
        guard !addresses.isEmpty else { throw PixivBeforeSendFailure(PixivDirectConnectionError.allEndpointsFailed) }
        let firstResponseDeadline = DispatchTime.now() + min(deadline.remainingTimeInterval, 10)
        @Sendable func attempt(_ address: String) async throws -> Result<Response, Error> {
            try Task.checkCancellation()
            try deadline.check()
            let transfer = PixivCurlTransfer(request: request, deadline: deadline, firstResponseDeadline: firstResponseDeadline, onResponse: onResponse, onBody: onBody)
            let fresh = attempts?.begin(address) == true || !pixivCanReplay(request)
            let age = fresh ? nil : await self.endpointHealth.maximumConnectionAge(address, host: host)
            let started = Date()
            do {
                let code = try await self.multi.perform(inspect: { handle, code in
                    if code != CURLE_OK || fresh || attempts?.interactive == true || Date().timeIntervalSince(started) >= 1 {
                        transfer.logMetrics(handle, id: attempts?.id, host: host, address: address, code: code, fresh: fresh)
                    }
                }) { handle in
                    try self.configure(handle, transfer: transfer, address: address, fresh: fresh, maximumAge: age, ech: ech)
                }
                try Task.checkCancellation()
                if code != CURLE_OK {
                    let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
                    let rawDetail = String(cString: transfer.errorBuffer)
                    let detail = rawDetail.replacingOccurrences(of: url.absoluteString, with: host)
                    let protocolName = host == "223.5.5.5" ? "doh-tcp" : (ech == nil ? "http3-quic" : "ech-tcp")
                    AppLog.network.error("direct endpoint failed host=\(host, privacy: .public) address=\(address, privacy: .public) transport=\(protocolName) curlCode=\(code.rawValue) elapsedMs=\(elapsedMs) remainingMs=\(Int(deadline.remainingTimeInterval * 1000)) headerTimedOut=\(transfer.headerTimedOut) status=\(transfer.response?.statusCode ?? 0) bodyBytes=\(transfer.bodyBytes) message=\(String(cString: curl_easy_strerror(code)), privacy: .public) detail=\(detail, privacy: .public)")
                    if code == CURLE_ECH_REQUIRED, let ech {
                        await PixivECHResolver.shared.invalidate(ech)
                        throw PixivBeforeSendFailure(PixivDirectConnectionError.transportFailure("ECH configuration rejected", isRetryable: true))
                    }
                }
                try self.validate(code, transfer: transfer)
                guard let response = transfer.response else { throw PixivDirectConnectionError.invalidResponse }
                await self.endpointHealth.reportSuccess(address, host: host, latency: Date().timeIntervalSince(started))
                return .success((transfer, response))
            } catch is CancellationError { throw CancellationError() } catch {
                try Task.checkCancellation()
                guard let failure = transfer.endpointRetryFailure(error) else { throw error }
                attempts?.failed(address)
                await self.endpointHealth.reportFailure(address, host: host, sent: transfer.reachedSendPhase)
                return .failure(failure)
            }
        }
        if let attempts, attempts.canCompete, addresses.count > 1, deadline.remainingTimeInterval > 1,
           competing.withLock({ occupied in
               if occupied { return false }
               occupied = true
               return true
           }) {
            defer { competing.withLock { $0 = false } }
            return try await compete(primary: addresses[0], backup: addresses[1], host: host, attempts: attempts, attempt: attempt)
        }
        var lastError: Error?
        for address in addresses {
            guard DispatchTime.now() < firstResponseDeadline else { throw lastError ?? PixivDirectConnectionError.timedOut }
            guard attempts?.permitsRetry != false else { break }
            switch try await attempt(address) {
            case .success(let response): return response
            case .failure(let error): lastError = error
            }
        }
        throw lastError ?? PixivDirectConnectionError.allEndpointsFailed
    }

    private func compete(
        primary: String, backup: String, host: String, attempts: PixivDirectAttempts,
        attempt: @escaping @Sendable (String) async throws -> Result<Response, Error>
    ) async throws -> Response {
        try await withThrowingTaskGroup(of: (String, Result<Response, Error>).self) { group in
            defer { group.cancelAll() }
            group.addTask { (primary, try await attempt(primary)) }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                return (backup, try await attempt(backup))
            }
            var lastError: Error?
            var retryableResponse: Response?
            while let (address, result) = try await group.next() {
                try Task.checkCancellation()
                switch result {
                case .success(let response):
                    let status = response.1.statusCode
                    if !attempts.permitsRetry, status != 429, PixivTransferAttempt.isRetryableHTTPStatus(status),
                       response.1.value(forHTTPHeaderField: "Retry-After") == nil {
                        retryableResponse = response
                        continue
                    }
                    group.cancelAll()
                    if address == backup, lastError == nil, (200...299).contains(status) {
                        await endpointHealth.reportSlower(primary, host: host)
                    }
                    return response
                case .failure(let error): lastError = error
                }
            }
            if let retryableResponse { return retryableResponse }
            throw lastError ?? PixivDirectConnectionError.allEndpointsFailed
        }
    }

    private func configure(_ handle: UnsafeMutableRawPointer, transfer: PixivCurlTransfer, address: String, fresh: Bool, maximumAge: Int?, ech: String?) throws {
        try transfer.deadline.check()
        func check(_ code: CURLcode) throws {
            guard code == CURLE_OK else { throw PixivDirectConnectionError.transportFailure(String(cString: curl_easy_strerror(code)), isRetryable: false) }
        }
        func long(_ option: CURLoption, _ value: Int) throws { try check(native_curl_setopt_long(handle, option, value)) }
        func string(_ option: CURLoption, _ value: String) throws { try value.withCString { try check(native_curl_setopt_string(handle, option, $0)) } }
        let request = transfer.request
        guard let url = request.url else { throw PixivDirectConnectionError.invalidRequest }
        try check(native_curl_setopt_pointer(handle, CURLOPT_ERRORBUFFER, UnsafeMutableRawPointer(transfer.errorBuffer)))
        try string(CURLOPT_URL, url.absoluteString)
        try string(CURLOPT_PROXY, "")
        try long(CURLOPT_NOSIGNAL, 1)
        try long(CURLOPT_SSL_VERIFYPEER, 1)
        try long(CURLOPT_SSL_VERIFYHOST, 2)
        try long(CURLOPT_FOLLOWLOCATION, 0)
        if let ech {
            try long(CURLOPT_SSLVERSION, Int(CURL_SSLVERSION_TLSv1_3))
            try long(CURLOPT_HTTP_VERSION, Int(CURL_HTTP_VERSION_2TLS))
            try string(CURLOPT_ECH, "hard")
            try string(CURLOPT_ECH, "ecl:\(ech)")
        } else if url.host == "223.5.5.5" {
            try long(CURLOPT_HTTP_VERSION, Int(CURL_HTTP_VERSION_2TLS))
        } else {
            try long(CURLOPT_HTTP_VERSION, Int(CURL_HTTP_VERSION_3ONLY))
        }
        try long(CURLOPT_PIPEWAIT, 1)
        let context = Unmanaged.passUnretained(transfer).toOpaque()
        if fresh { try long(CURLOPT_FRESH_CONNECT, 1) }
        if let maximumAge { try long(CURLOPT_MAXLIFETIME_CONN, maximumAge) }
        try check(native_curl_setopt_prereq_callback(handle, CURLOPT_PREREQFUNCTION, pixivCurlPrereqCallback))
        try check(native_curl_setopt_pointer(handle, CURLOPT_PREREQDATA, context))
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
        let target = address.contains(":") ? "[\(address)]" : address
        transfer.connectTo = curl_slist_append(nil, "::\(target):")
        guard let connectTo = transfer.connectTo else { throw PixivDirectConnectionError.allEndpointsFailed }
        try check(native_curl_setopt_pointer(handle, CURLOPT_CONNECT_TO, UnsafeMutableRawPointer(connectTo)))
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
            guard let next = curl_slist_append(transfer.headers, "\(name): \(value)") else { throw PixivDirectConnectionError.allEndpointsFailed }
            transfer.headers = next
        }
        if let headers = transfer.headers { try check(native_curl_setopt_pointer(handle, CURLOPT_HTTPHEADER, UnsafeMutableRawPointer(headers))) }
    }

    private func validate(_ code: CURLcode, transfer: PixivCurlTransfer) throws {
        if let error = transfer.error { throw error }
        if transfer.deadline.remainingTimeInterval <= 0 || transfer.headerTimedOut { throw PixivDirectConnectionError.timedOut }
        guard code == CURLE_OK else {
            if code == CURLE_BAD_CONTENT_ENCODING { throw PixivDirectConnectionError.contentDecodingFailed }
            let retryable = code == CURLE_OPERATION_TIMEDOUT || code == CURLE_COULDNT_CONNECT || code == CURLE_COULDNT_RESOLVE_HOST || code == CURLE_SEND_ERROR || code == CURLE_RECV_ERROR || code == CURLE_GOT_NOTHING || code == CURLE_HTTP3 || code == CURLE_QUIC_CONNECT_ERROR || code == CURLE_PARTIAL_FILE || code == CURLE_HTTP2 || code == CURLE_HTTP2_STREAM
            throw PixivDirectConnectionError.transportFailure(String(cString: curl_easy_strerror(code)), isRetryable: retryable)
        }
    }
}
