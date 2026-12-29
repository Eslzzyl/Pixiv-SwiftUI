import Foundation
import Network
import os.log

@MainActor
final class PixivTransferCoordinator {
    private struct ActiveTransfer {
        let task: Task<PixivTransportResult, Error>
        let image: Bool
    }

    private var system = PixivURLSessionTransport(officialImages: false)
    private var officialImages = PixivURLSessionTransport(officialImages: true)
    private var active: [UUID: ActiveTransfer] = [:]
    private let monitor = NWPathMonitor()
    private var lastPath: NWPath?
    private(set) var generation: UInt64 = 0

    init() {
        for notification in [Notification.Name.networkModeDidChange, .imageDomainDidChange] {
            NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.configurationChanged(imagesOnly: notification == .imageDomainDidChange)
                }
            }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let previous = self.lastPath
                self.lastPath = path
                guard let previous, previous != path else { return }
                self.resetPath()
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.pixiv.network.path"))
    }

    private func resetPath() {
        Task { await PixivDirectConnection.shared.networkPathChanged() }
    }

    private func configurationChanged(imagesOnly: Bool) {
        generation &+= 1
        var cancelled = 0
        for transfer in active.values where !imagesOnly || transfer.image {
            transfer.task.cancel()
            cancelled += 1
        }
        if !imagesOnly {
            system.session.invalidateAndCancel()
            officialImages.session.invalidateAndCancel()
            system = PixivURLSessionTransport(officialImages: false)
            officialImages = PixivURLSessionTransport(officialImages: true)
        }
        resetPath()
        AppLog.network.debug("网络配置切换: 已取消 \(cancelled) 个进行中的请求 imagesOnly=\(imagesOnly)")
    }

    func send(
        _ request: URLRequest,
        destination: PixivTransferDestination = .api,
        deadline: PixivRequestDeadline? = nil,
        maxRetries: Int = 1
    ) async throws -> PixivTransportResult {
        try Task.checkCancellation()
        let deadline = deadline ?? PixivRequestDeadline(timeoutInterval: request.timeoutInterval)
        if let expected = deadline.generation, expected != generation { throw CancellationError() }
        try deadline.check()
        let route = try PixivTransferRoute(request, direct: NetworkModeStore.shared.useDirectConnection)
        let id = UUID()
        let host = request.url?.host ?? ""
        let image = PixivNetworkConfiguration.isPixivImageHost(host) || PixivNetworkConfiguration.isHTTP3ImageRelayHost(host)
        let transport: any PixivTransport
        switch route.backend {
        case .system:
            transport = system
        case .officialImages:
            transport = officialImages
        case .direct:
            let allowCompetition: Bool
            if case .api = destination { allowCompetition = maxRetries > 0 } else { allowCompetition = false }
            let attempts = PixivDirectAttempts(id: id, request: route.request, allowCompetition: allowCompetition)
            let useECH = !image && NetworkModeStore.shared.currentMode == .ech
            transport = PixivNativeDirectTransport(connection: useECH ? .encrypted : .shared, attempts: attempts)
        }
        let task = Task {
            try await self.run(route, transport: transport, destination: destination, deadline: deadline, maxRetries: maxRetries)
        }
        active[id] = ActiveTransfer(task: task, image: image)
        let timeout = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timeout.schedule(deadline: .now() + deadline.remainingTimeInterval)
        timeout.setEventHandler { @Sendable in task.cancel() }
        timeout.activate()
        defer {
            timeout.cancel()
            active[id] = nil
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        try deadline.check()
        guard !task.isCancelled else { throw CancellationError() }
        return try result.get()
    }

    private func run(
        _ route: PixivTransferRoute,
        transport: any PixivTransport,
        destination: PixivTransferDestination,
        deadline: PixivRequestDeadline,
        maxRetries: Int
    ) async throws -> PixivTransportResult {
        var transfer = PixivTransferAttempt(route: route, destination: destination, maxRetries: maxRetries)
        while true {
            try Task.checkCancellation()
            try deadline.check()
            var request = route.request
            let body = try transfer.makeBody(request: &request)
            do {
                let result = try await transport.send(request, body: body, deadline: deadline)
                try Task.checkCancellation()
                if transport.permitsRetry && transfer.shouldRetry(status: result.1.statusCode) {
                    throw PixivHTTPFailure(response: result.1)
                }
                return result
            } catch {
                try body?.close()
                try Task.checkCancellation()
                try deadline.check()
                guard transport.permitsRetry else { throw error }
                try await transfer.recover(from: error, deadline: deadline)
            }
        }
    }
}
