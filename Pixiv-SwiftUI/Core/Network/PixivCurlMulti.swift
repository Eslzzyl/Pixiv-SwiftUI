import Foundation
import NativeCurl

nonisolated final class PixivCurlMulti: @unchecked Sendable {
    private typealias Handle = UnsafeMutableRawPointer
    private typealias Completion = CheckedContinuation<CURLcode, Error>

    private final class Request: @unchecked Sendable {
        let configure: @Sendable (Handle) throws -> Void
        let inspect: @Sendable (Handle, CURLcode?) -> Void
        var handle: Handle?
        var cancelled = false

        init(configure: @escaping @Sendable (Handle) throws -> Void, inspect: @escaping @Sendable (Handle, CURLcode?) -> Void) {
            self.configure = configure
            self.inspect = inspect
        }
    }

    private enum Command {
        case start(Request, Completion)
        case cancel(Request)
        case reset
    }

    private let queue = DispatchQueue(label: "com.pixiv.network.curl", qos: .utility)
    private let lock = NSLock()
    private var pending: [Command] = []
    private var scheduled = false
    private var polling = false
    private var multi: Handle?
    private var active: [Handle: (request: Request, completion: Completion)] = [:]
    private let initialization = curl_global_init(Int(CURL_GLOBAL_DEFAULT))

    deinit {
        if let multi { curl_multi_cleanup(multi) }
    }

    func perform(
        inspect: @escaping @Sendable (UnsafeMutableRawPointer, CURLcode?) -> Void,
        configure: @escaping @Sendable (UnsafeMutableRawPointer) throws -> Void
    ) async throws -> CURLcode {
        let request = Request(configure: configure, inspect: inspect)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(.start(request, continuation))
            }
        } onCancel: {
            self.enqueue(.cancel(request))
        }
    }

    func reset() {
        enqueue(.reset)
    }

    private func enqueue(_ command: Command) {
        lock.lock()
        pending.append(command)
        if scheduled {
            if polling, let multi { curl_multi_wakeup(multi) }
            lock.unlock()
        } else {
            scheduled = true
            lock.unlock()
            queue.async { self.run() }
        }
    }

    private func run() {
        var commands: [Command] = []
        while true {
            lock.lock()
            if pending.isEmpty && active.isEmpty {
                scheduled = false
                lock.unlock()
                return
            }
            swap(&commands, &pending)
            lock.unlock()

            for command in commands {
                switch command {
                case let .start(request, completion):
                    do { try start(request, completion: completion) } catch { completion.resume(throwing: error) }
                case let .cancel(request):
                    request.cancelled = true
                    if let handle = request.handle, let multi {
                        finish(handle, on: multi, result: .failure(CancellationError()))
                    }
                case .reset:
                    if let multi {
                        let flags = Int(CURLMNWC_CLEAR_CONNS | CURLMNWC_CLEAR_DNS)
                        let code = native_curl_multi_setopt_long(multi, CURLMOPT_NETWORK_CHANGED, flags)
                        if code != CURLM_OK { discard(multi, error: failure(code)) }
                    }
                }
            }
            commands.removeAll(keepingCapacity: true)
            guard let multi, !active.isEmpty else { continue }
            autoreleasepool { drive(multi) }
        }
    }

    private func makeMulti() throws -> Handle {
        if let multi { return multi }
        guard initialization == CURLE_OK, let handle = curl_multi_init() else {
            throw PixivDirectConnectionError.allEndpointsFailed
        }
        let limits = [
            (CURLMOPT_MAX_TOTAL_CONNECTIONS, 24),
            (CURLMOPT_MAX_HOST_CONNECTIONS, 6),
            (CURLMOPT_MAX_CONCURRENT_STREAMS, 6),
            (CURLMOPT_MAXCONNECTS, 16)
        ]
        for (option, value) in limits {
            let code = native_curl_multi_setopt_long(handle, option, value)
            guard code == CURLM_OK else {
                curl_multi_cleanup(handle)
                throw failure(code)
            }
        }
        lock.withLock { multi = handle }
        return handle
    }

    private func start(_ request: Request, completion: Completion) throws {
        guard !request.cancelled else { throw CancellationError() }
        let multi = try makeMulti()
        guard let handle = curl_easy_init() else { throw PixivDirectConnectionError.allEndpointsFailed }
        do {
            try request.configure(handle)
            let code = curl_multi_add_handle(multi, handle)
            guard code == CURLM_OK else { throw failure(code) }
        } catch {
            curl_easy_cleanup(handle)
            throw error
        }
        request.handle = handle
        active[handle] = (request, completion)
    }

    private func drive(_ multi: Handle) {
        var running: Int32 = 0
        let code = curl_multi_perform(multi, &running)
        guard code == CURLM_OK else { return discard(multi, error: failure(code)) }
        var remaining: Int32 = 0
        while let message = curl_multi_info_read(multi, &remaining) {
            if message.pointee.msg == CURLMSG_DONE, let handle = message.pointee.easy_handle {
                finish(handle, on: multi, result: .success(message.pointee.data.result))
            }
        }
        guard !active.isEmpty else { return }
        lock.lock()
        guard pending.isEmpty else {
            lock.unlock()
            return
        }
        polling = true
        lock.unlock()
        let poll = curl_multi_poll(multi, nil, 0, 250, nil)
        lock.withLock { polling = false }
        if poll != CURLM_OK { discard(multi, error: failure(poll)) }
    }

    private func finish(_ handle: Handle, on multi: Handle, result: Result<CURLcode, Error>) {
        guard let entry = active.removeValue(forKey: handle) else { return }
        entry.request.handle = nil
        entry.request.inspect(handle, try? result.get())
        curl_multi_remove_handle(multi, handle)
        curl_easy_cleanup(handle)
        entry.completion.resume(with: result)
    }

    private func failure(_ code: CURLMcode) -> PixivDirectConnectionError {
        .transportFailure(String(cString: curl_multi_strerror(code)), isRetryable: false)
    }

    private func discard(_ handle: Handle, error: Error) {
        lock.withLock { multi = nil }
        while let key = active.keys.first {
            finish(key, on: handle, result: .failure(error))
        }
        curl_multi_cleanup(handle)
    }
}
