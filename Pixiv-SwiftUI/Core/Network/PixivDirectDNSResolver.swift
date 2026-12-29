import Foundation
import os.log

nonisolated private struct PixivDirectDNSResolution: Sendable {
    let addresses: [String]
    let ttl: TimeInterval
}

private struct PixivDirectDNSCacheEntry {
    let addresses: [String]
    let expiresAt: Date
    let staleUntil: Date
    var retryAfter: Date
    var lastAccessedAt: Date
}

private struct PixivDirectDNSLookup {
    let id: UUID
    let task: Task<PixivDirectDNSResolution?, Never>
}

actor PixivDirectDNSResolver {
    static let shared = PixivDirectDNSResolver()

    private let maximumCachedLifetime: TimeInterval = 300
    private let staleGracePeriod: TimeInterval = 300
    private let failedLookupCooldown: TimeInterval = 30
    private let lookupTimeout: TimeInterval = 3
    private let maximumCachedHosts = 16
    private let maximumAddressesPerHost = 4
    private var cache: [String: PixivDirectDNSCacheEntry] = [:]
    private var inFlightLookups: [String: PixivDirectDNSLookup] = [:]

    private init() {}

    func addresses(
        for host: String,
        fallbackAddresses: [String],
        deadline: PixivRequestDeadline
    ) async -> [String] {
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let fallback = unique(fallbackAddresses)
        guard !normalizedHost.isEmpty else { return fallback }

        let now = Date()
        if var entry = cache[normalizedHost] {
            entry.lastAccessedAt = now
            cache[normalizedHost] = entry
            if entry.expiresAt > now {
                return unique(fallback + entry.addresses)
            }
            if entry.retryAfter > now {
                let staleAddresses = entry.staleUntil > now ? entry.addresses : []
                return unique(fallback + staleAddresses)
            }
            // 缓存已过期：后台触发刷新，零等待返回已有结果
            startLookupIfNeeded(for: normalizedHost, timeout: lookupTimeout)
            let staleAddresses = entry.staleUntil > now ? entry.addresses : []
            return unique(fallback + staleAddresses)
        }

        let remainingTime = deadline.remainingTimeInterval
        let timeout = min(lookupTimeout, max(remainingTime, 0.5))
        let lookup = startLookupIfNeeded(for: normalizedHost, timeout: timeout)

        // 快速路径：若已有静态优选 IP，首屏无需等待 DoH 网络往返，直接瞬时返回建连
        if !fallback.isEmpty {
            return fallback
        }

        // 慢速路径：无静态 IP 兜底时才同步等待 DoH 返回
        guard remainingTime > 0.1 else {
            return fallback
        }

        let resolution = await lookup.task.value
        if let resolution, !resolution.addresses.isEmpty {
            return unique(resolution.addresses)
        }
        return fallback
    }

    @discardableResult
    private func startLookupIfNeeded(for host: String, timeout: TimeInterval) -> PixivDirectDNSLookup {
        if let existing = inFlightLookups[host] {
            return existing
        }
        let id = UUID()
        let maximumAddresses = maximumAddressesPerHost
        let task = Task {
            let resolution = await Self.performLookup(
                host: host,
                timeout: timeout,
                maximumAddresses: maximumAddresses
            )
            self.handleResolution(resolution, for: host, lookupID: id)
            return resolution
        }
        let lookup = PixivDirectDNSLookup(id: id, task: task)
        inFlightLookups[host] = lookup
        return lookup
    }

    func reset() {
        inFlightLookups.values.forEach { $0.task.cancel() }
        inFlightLookups.removeAll()
        cache.removeAll(keepingCapacity: true)
    }

    private func handleResolution(_ resolution: PixivDirectDNSResolution?, for host: String, lookupID: UUID) {
        guard inFlightLookups[host]?.id == lookupID else {
            return
        }
        inFlightLookups.removeValue(forKey: host)

        let now = Date()
        if let resolution, !resolution.addresses.isEmpty {
            if resolution.ttl > 0 {
                let cachedLifetime = min(resolution.ttl, maximumCachedLifetime)
                let expiresAt = now.addingTimeInterval(cachedLifetime)
                store(
                    PixivDirectDNSCacheEntry(
                        addresses: resolution.addresses,
                        expiresAt: expiresAt,
                        staleUntil: expiresAt.addingTimeInterval(staleGracePeriod),
                        retryAfter: expiresAt,
                        lastAccessedAt: now
                    ),
                    for: host
                )
            }
            AppLog.network.info(
                "HTTP/3 DoH lookup accepted host=\(host, privacy: .public) addresses=\(resolution.addresses.count) ttl=\(resolution.ttl)"
            )
        } else {
            let failureTime = now
            if var entry = cache[host] {
                entry.retryAfter = failureTime.addingTimeInterval(failedLookupCooldown)
                entry.lastAccessedAt = failureTime
                cache[host] = entry
            } else {
                store(
                    PixivDirectDNSCacheEntry(
                        addresses: [],
                        expiresAt: failureTime,
                        staleUntil: failureTime,
                        retryAfter: failureTime.addingTimeInterval(failedLookupCooldown),
                        lastAccessedAt: failureTime
                    ),
                    for: host
                )
            }
        }
    }

    private func store(_ entry: PixivDirectDNSCacheEntry, for host: String) {
        cache[host] = entry
        guard cache.count > maximumCachedHosts,
              let leastRecentlyUsedHost = cache.min(by: {
                  $0.value.lastAccessedAt < $1.value.lastAccessedAt
              })?.key else {
            return
        }
        cache.removeValue(forKey: leastRecentlyUsedHost)
    }

    private func unique(_ addresses: [String]) -> [String] {
        var seen = Set<String>()
        return addresses.filter { seen.insert($0).inserted }
    }

    private nonisolated static func performLookup(
        host: String,
        timeout: TimeInterval,
        maximumAddresses: Int
    ) async -> PixivDirectDNSResolution? {
        guard let query = PixivDirectDNSMessage.makeQuery(for: host),
              let endpoint = URL(string: "https://cloudflare-dns.com/dns-query") else {
            return nil
        }

        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "dns", value: query.message.base64URLEncodedString),
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")

        do {
            return try await PixivDirectConnection.shared.dataForDNSQuery(request) { data, httpResponse in
                Self.decodeResponse(data, response: httpResponse, host: host, queryID: query.id, maximumAddresses: maximumAddresses)
            }
        } catch {
            AppLog.network.debug(
                "HTTP/3 DoH lookup failed host=\(host, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private nonisolated static func decodeResponse(_ data: Data, response: HTTPURLResponse, host: String, queryID: UInt16, maximumAddresses: Int) -> PixivDirectDNSResolution? {
        guard (200...299).contains(response.statusCode),
              let contentType = response.value(forHTTPHeaderField: "Content-Type")?
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
              contentType == "application/dns-message" else {
            return nil
        }
        let resolution = PixivDirectDNSMessage.parseResponse(
            data,
            for: host,
            queryID: queryID,
            maximumAddresses: maximumAddresses
        )
        if resolution == nil {
            AppLog.network.notice(
                "HTTP/3 DoH response rejected host=\(host, privacy: .public) reason=no usable IPv4 answer"
            )
        }
        return resolution
    }
}

nonisolated private extension PixivDirectDNSMessage {
    private struct AliasRecord {
        let target: String
        let ttl: UInt32
    }

    private struct AddressRecord {
        let owner: String
        let address: String
        let ttl: UInt32
    }

    static func parseResponse(
        _ data: Data,
        for host: String,
        queryID: UInt16,
        maximumAddresses: Int
    ) -> PixivDirectDNSResolution? {
        guard let answers = answers(data, for: host, queryID: queryID, type: 1) else { return nil }
        var offset = answers.offset
        var aliases: [String: AliasRecord] = [:]
        var addresses: [AddressRecord] = []

        for _ in 0..<answers.count {
            guard let owner = readName(data, at: offset) else { return nil }
            offset = owner.nextOffset
            guard let type = readUInt16(data, at: offset),
                  let recordClass = readUInt16(data, at: offset + 2),
                  let ttl = readUInt32(data, at: offset + 4),
                  let recordLength = readUInt16(data, at: offset + 8) else {
                return nil
            }
            let dataStart = offset + 10
            let dataEnd = dataStart + Int(recordLength)
            guard dataEnd <= data.count else { return nil }

            if recordClass == 1, type == 1, recordLength == 4 {
                let octets = data[dataStart..<dataEnd]
                let address = octets.map(String.init).joined(separator: ".")
                addresses.append(AddressRecord(owner: owner.name, address: address, ttl: ttl))
            } else if recordClass == 1, type == 5,
                      let target = readName(data, at: dataStart), target.nextOffset <= dataEnd {
                aliases[owner.name] = AliasRecord(target: target.name, ttl: ttl)
            }
            offset = dataEnd
        }

        var currentName = normalizedName(host)
        var aliasTTL = UInt32.max
        var visitedNames: Set<String> = [currentName]
        for _ in 0..<8 {
            guard let alias = aliases[currentName] else { break }
            guard visitedNames.insert(alias.target).inserted else { return nil }
            aliasTTL = min(aliasTTL, alias.ttl)
            currentName = alias.target
        }

        var seenAddresses = Set<String>()
        let matchingRecords = addresses.filter { $0.owner == currentName }.filter {
            seenAddresses.insert($0.address).inserted
        }
        let selectedRecords = Array(matchingRecords.prefix(maximumAddresses))
        guard !selectedRecords.isEmpty else { return nil }

        let addressTTL = selectedRecords.map { min(aliasTTL, $0.ttl) }.min() ?? 0
        return PixivDirectDNSResolution(
            addresses: selectedRecords.map(\.address),
            ttl: TimeInterval(addressTTL)
        )
    }
}

nonisolated private extension Data {
    var base64URLEncodedString: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
