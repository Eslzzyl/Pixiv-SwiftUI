import Observation
import Foundation
import zlib
import os.log
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum UgoiraStatus: Equatable {
    case idle
    case downloading(receivedBytes: Int64, totalBytes: Int64?)
    case unzipping
    case ready
    case playing
    case error(String)

    static func == (lhs: UgoiraStatus, rhs: UgoiraStatus) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle):
            return true
        case (.downloading(let receivedBytes1, let totalBytes1), .downloading(let receivedBytes2, let totalBytes2)):
            return receivedBytes1 == receivedBytes2 && totalBytes1 == totalBytes2
        case (.unzipping, .unzipping):
            return true
        case (.ready, .ready):
            return true
        case (.playing, .playing):
            return true
        case (.error(let s1), .error(let s2)):
            return s1 == s2
        default:
            return false
        }
    }
}

@MainActor
@Observable
final class UgoiraStore {
    let illustId: Int
    let expiration: CacheExpiration

    var status: UgoiraStatus = .idle
    var metadata: UgoiraMetadata?
    var frameURLs: [URL] = []
    var frameDelays: [TimeInterval] = []

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadRequested = false
    @ObservationIgnored private var loadGeneration = 0
    private let temporaryDir: URL
    private let frameRootDirectory: URL
    private let userSettingStore: UserSettingStore
    private var lastProgressUpdateTime = Date.distantPast
    private var lastProgressReceivedBytes: Int64 = 0
    private let progressUpdateInterval: TimeInterval = 0.15
    private let progressUpdateByteStep: Int64 = 256 * 1024

    init(illustId: Int, expiration: CacheExpiration = .hours(1)) {
        self.illustId = illustId
        self.expiration = expiration
        self.userSettingStore = UserSettingStore.shared
        let cachesDirectory = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        self.frameRootDirectory = cachesDirectory
            .appendingPathComponent("UgoiraFrames", isDirectory: true)
        self.temporaryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ugoira_\(illustId)_\(UUID().uuidString)", isDirectory: true)
    }

    private var frameDirectory: URL {
        frameRootDirectory.appendingPathComponent(
            "\(illustId)_\(userSettingStore.userSetting.downloadQuality)",
            isDirectory: true
        )
    }

    private func frameURL(for index: Int) -> URL {
        frameDirectory.appendingPathComponent(
            String(format: "frame_%05d.jpg", index)
        )
    }

    var isReady: Bool {
        status == .ready || status == .playing
    }

    func loadIfNeeded() async {
        guard status == .idle, !Task.isCancelled else { return }
        requestLoad(download: userSettingStore.userSetting.autoPlayUgoira)
        await downloadTask?.value
    }

    func startDownload() {
        requestLoad(download: true)
    }

    private func requestLoad(download: Bool) {
        guard !isReady else { return }
        if download { downloadRequested = true }
        guard downloadTask == nil else { return }
        loadGeneration += 1
        let generation = loadGeneration
        downloadTask = Task {
            defer {
                if generation == loadGeneration {
                    downloadTask = nil
                    downloadRequested = false
                }
            }
            guard !Task.isCancelled else { return }
            await LogContext.withContext(["ugoira": String(illustId)]) {
                if self.metadata == nil {
                    AppLog.ugoira.debug("没有 metadata，先调用 loadMetadata()")
                    await self.performLoadMetadata()
                } else {
                    AppLog.ugoira.debug("使用已有的 metadata")
                }
                guard !Task.isCancelled, self.downloadRequested, !self.isReady else { return }
                guard let metadata = self.metadata else {
                    AppLog.ugoira.debug("loadMetadata 后 metadata 仍为 nil，返回")
                    return
                }
                await self.performDownload(metadata: metadata)
            }
        }
    }

    private func performLoadMetadata() async {
        status = .idle
        AppLog.ugoira.debug("loadMetadata() 开始加载 illustId=\(self.illustId, privacy: .public)")

        do {
            let response = try await PixivAPI.shared.illustAPI.getUgoiraMetadata(illustId: self.illustId)
            try Task.checkCancellation()
            AppLog.ugoira.info("API 请求成功，frames.count=\(response.ugoiraMetadata.frames.count)")
            self.metadata = response.ugoiraMetadata
            self.frameDelays = response.ugoiraMetadata.frames.map { $0.delayTimeInterval }

            let framesExist = checkFramesExist()
            AppLog.ugoira.debug("checkFramesExist()=\(framesExist)，frameURLs.count=\(self.frameURLs.count)")

            if framesExist {
                status = .ready
                AppLog.ugoira.debug("状态设置为 .ready")
            } else {
                AppLog.ugoira.debug("帧不存在，需要下载")
            }
        } catch let error where error is CancellationError ||
                               (error as? URLError)?.code == .cancelled {
            AppLog.ugoira.info("加载元数据被取消")
            if !Task.isCancelled { status = .idle }
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.ugoira.error("API 请求失败: \(error.localizedDescription)")
            status = .error(error.localizedDescription)
        }
    }

    private func performDownload(metadata: UgoiraMetadata) async {
            AppLog.ugoira.debug("startDownload() illustId=\(self.illustId, privacy: .public)")

            do {
                resetProgressTracking()
                status = .downloading(receivedBytes: 0, totalBytes: nil)
                let quality = userSettingStore.userSetting.downloadQuality
                let zipURL = metadata.zipUrls.url(for: quality)
                AppLog.ugoira.debug("开始下载，quality=\(quality)，zipURL=\(zipURL, privacy: .public)")
                // 修改：将 zip 文件下载到系统临时目录，而不是解压目录，防止被 unzip 清理掉
                let zipFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("ugoira_\(self.illustId).zip")
                let tmpFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("ugoira_\(self.illustId).zip.tmp")

                defer {
                    // 清理 zip 文件
                    try? FileManager.default.removeItem(at: zipFileURL)
                }

                AppLog.ugoira.debug("调用 downloadZip...")
                try await downloadZip(from: zipURL, to: zipFileURL, tmpURL: tmpFileURL)
                try Task.checkCancellation()

                status = .unzipping
                AppLog.ugoira.info("下载完成，开始解压...")
                try await unzip(at: zipFileURL)
                try Task.checkCancellation()

                status = .ready
                AppLog.ugoira.info("解压并缓存完成，状态设置为 .ready，frameURLs.count=\(self.frameURLs.count)")
            } catch let error where error is CancellationError ||
                                   (error as? URLError)?.code == .cancelled {
                AppLog.ugoira.info("下载被取消")
                if !Task.isCancelled { status = .idle }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.ugoira.error("错误: \(error.localizedDescription)")
                status = .error(error.localizedDescription)
            }
    }

    func cancelDownload() {
        guard let task = downloadTask else { return }
        loadGeneration += 1
        task.cancel()
        downloadTask = nil
        downloadRequested = false
        if !isReady { status = .idle }
    }

    private func downloadZip(from remoteURL: String, to localURL: URL, tmpURL: URL) async throws {
        AppLog.ugoira.debug("downloadZip: remoteURL=\(remoteURL, privacy: .public)")
        guard let url = URL(string: remoteURL) else {
            AppLog.ugoira.error("无效的 URL")
            throw UgoiraError.invalidURL
        }

        try? FileManager.default.removeItem(at: localURL)
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        AppLog.ugoira.debug("开始下载...")

        var headers: [String: String] = [:]
        if let modifiedRequest = PixivImageLoader.shared.modified(for: URLRequest(url: url)) {
            headers = modifiedRequest.allHTTPHeaderFields ?? [:]
        }

        let concurrency = userSettingStore.userSetting.downloadConcurrency
        let generation = loadGeneration
        let (tempURL, response) = try await NetworkClient.shared.concurrentDownload(from: url, headers: headers, destinationURL: tmpURL, concurrency: concurrency) { receivedBytes, totalBytes in
            Task { @MainActor in
                guard self.loadGeneration == generation, case .downloading = self.status else { return }
                self.updateDownloadProgress(receivedBytes: receivedBytes, totalBytes: totalBytes)
            }
        }

        try Task.checkCancellation()
        let downloadedFileSize = ((try? FileManager.default.attributesOfItem(atPath: tempURL.path(percentEncoded: false))[.size]) as? NSNumber)?.int64Value ?? 0
        updateDownloadProgress(receivedBytes: downloadedFileSize, totalBytes: downloadedFileSize, force: true)

        AppLog.ugoira.debug("下载响应: \(response)")

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            AppLog.ugoira.error("HTTP 错误，statusCode=\((response as? HTTPURLResponse)?.statusCode ?? 0)")
            if (response as? HTTPURLResponse)?.statusCode == 416 {
                try? FileManager.default.removeItem(at: tmpURL)
            }
            throw UgoiraError.downloadFailed
        }

        try FileManager.default.moveItem(at: tempURL, to: localURL)
        AppLog.ugoira.debug("ZIP 文件保存到: \(localURL, privacy: .public)")
    }

    private func resetProgressTracking() {
        lastProgressUpdateTime = .distantPast
        lastProgressReceivedBytes = 0
    }

    private func updateDownloadProgress(receivedBytes: Int64, totalBytes: Int64?, force: Bool = false) {
        let now = Date()
        let bytesDelta = max(0, receivedBytes - lastProgressReceivedBytes)
        let isCompleted = totalBytes.map { receivedBytes >= $0 } ?? false

        if !force,
           bytesDelta < progressUpdateByteStep,
           now.timeIntervalSince(lastProgressUpdateTime) < progressUpdateInterval,
           !isCompleted {
            return
        }

        status = .downloading(receivedBytes: receivedBytes, totalBytes: totalBytes)
        lastProgressReceivedBytes = receivedBytes
        lastProgressUpdateTime = now
    }

    private func unzip(at zipURL: URL) async throws {
        AppLog.ugoira.debug("unzip: zipURL=\(zipURL, privacy: .public)")
        let extractionURL = temporaryDir
        AppLog.ugoira.debug("解压目标目录: \(extractionURL, privacy: .public)")

        try? FileManager.default.removeItem(at: extractionURL)
        try FileManager.default.createDirectory(at: extractionURL, withIntermediateDirectories: true)

        #if os(macOS)
        AppLog.ugoira.debug("使用 macOS unzip 方式")
        try await unzipWithProcess(url: zipURL, to: extractionURL)
        #else
        AppLog.ugoira.debug("使用 iOS Data unzip 方式")
        try await unzipWithData(url: zipURL, to: extractionURL)
        #endif

        let fileManager = FileManager.default
        let contents = try fileManager.contentsOfDirectory(
            at: extractionURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: .skipsHiddenFiles
        )
        AppLog.ugoira.debug("解压后目录内容: \(contents.count) 个文件")

        let frameDirectory = self.frameDirectory
        try? fileManager.removeItem(at: frameDirectory)
        try fileManager.createDirectory(at: frameDirectory, withIntermediateDirectories: true)

        var frameURLs: [URL] = []
        let sortedContents = contents.filter {
            $0.pathExtension.lowercased() == "jpg" || $0.pathExtension.lowercased() == "jpeg"
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        AppLog.ugoira.debug("找到帧文件: \(sortedContents.count) 个，开始保存到帧缓存")

        for (index, fileURL) in sortedContents.enumerated() {
            try Task.checkCancellation()
            let destinationURL = frameURL(for: index)
            try fileManager.moveItem(at: fileURL, to: destinationURL)
            frameURLs.append(destinationURL)
        }

        self.frameURLs = frameURLs

        try? fileManager.removeItem(at: extractionURL)
        AppLog.ugoira.debug("已清理临时解压目录")
    }

    #if os(macOS)
    private func unzipWithProcess(url: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            let pipe = Pipe()

            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = ["-o", url.path, "-d", destination.path]
            process.standardOutput = pipe
            process.standardError = pipe

            do {
                try process.run()
                process.waitUntilExit()

                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: UgoiraError.unzipFailed)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
    #endif

    #if os(iOS)
    private func unzipWithData(url: URL, to destination: URL) async throws {
        AppLog.ugoira.debug("unzipWithData: url=\(url, privacy: .public)")
        let zipData = try Data(contentsOf: url)
        AppLog.ugoira.debug("ZIP 数据大小: \(zipData.count) bytes")
        try extractZipData(zipData, to: destination)
    }

    private func extractZipData(_ data: Data, to destination: URL) throws {
        AppLog.ugoira.debug("开始解析 ZIP 数据")
        var offset = 0
        var extractedCount = 0
        var errorCount = 0

        while offset < data.count {
            try Task.checkCancellation()

            guard offset + 30 <= data.count else {
                AppLog.ugoira.error("ZIP 数据不完整，无法读取本地文件头，offset=\(offset)")
                throw UgoiraError.unzipFailed
            }

            let header = data.subdata(in: offset..<(offset + 30))
            let headerBytes = [UInt8](header)

            guard headerBytes[0] == 0x50 && headerBytes[1] == 0x4B &&
                  (headerBytes[2] == 0x03 || headerBytes[2] == 0x05) else {
                AppLog.ugoira.error("ZIP 解析在 offset=\(offset) 处遇到无效头部")
                break
            }

            let compressionMethod = UInt16(headerBytes[8..<10].reversed().reduce(0) { ($0 << 8) + Int($1) })
            let compressedSize = UInt32(headerBytes[18..<22].reversed().reduce(0) { ($0 << 8) + Int($1) })
            let uncompressedSize = UInt32(headerBytes[22..<26].reversed().reduce(0) { ($0 << 8) + Int($1) })
            let fileNameLength = UInt16(headerBytes[26..<28].reversed().reduce(0) { ($0 << 8) + Int($1) })
            let extraFieldLength = UInt16(headerBytes[28..<30].reversed().reduce(0) { ($0 << 8) + Int($1) })

            let fileNameStart = offset + 30
            let fileNameEnd = fileNameStart + Int(fileNameLength)
            let extraStart = fileNameEnd
            let extraEnd = extraStart + Int(extraFieldLength)
            let dataStart = extraEnd
            let dataEnd = dataStart + Int(compressedSize)

                        guard fileNameEnd <= data.count,
                                    extraEnd <= data.count,
                                    dataEnd <= data.count else {
                                AppLog.ugoira.error("ZIP 数据不完整，文件边界越界: fileNameEnd=\(fileNameEnd), extraEnd=\(extraEnd), dataEnd=\(dataEnd), total=\(data.count)")
                                throw UgoiraError.unzipFailed
                        }

            let fileNameData = data.subdata(in: fileNameStart..<fileNameEnd)
            let fileName = String(data: fileNameData, encoding: .utf8) ?? ""

            guard !fileName.isEmpty else {
                AppLog.ugoira.debug("文件名为空，停止解析")
                break
            }

            AppLog.ugoira.debug("解析文件: \(fileName, privacy: .public), compression=\(compressionMethod), size=\(compressedSize)")

            let fileURL = destination.appendingPathComponent(fileName)
            let fileDir = fileURL.deletingLastPathComponent()

            if !FileManager.default.fileExists(atPath: fileDir.path) {
                try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true)
            }

            if compressionMethod == 0 {
                let fileData = data.subdata(in: dataStart..<dataEnd)
                try fileData.write(to: fileURL)
                extractedCount += 1
                AppLog.ugoira.info("成功提取: \(fileName, privacy: .public)")
            } else if compressionMethod == 8 {
                AppLog.ugoira.debug("使用 Deflate 解压: \(fileName, privacy: .public)")
                let compressedData = data.subdata(in: dataStart..<dataEnd)
                if let decompressedData = try? decompressDeflate(compressedData, size: Int(uncompressedSize)) {
                    try decompressedData.write(to: fileURL)
                    extractedCount += 1
                    AppLog.ugoira.info("成功提取 (Deflate): \(fileName, privacy: .public)")
                } else {
                    errorCount += 1
                    AppLog.ugoira.error("Deflate 解压失败: \(fileName, privacy: .public)")
                }
            } else {
                errorCount += 1
                AppLog.ugoira.debug("不支持的压缩方法: \(compressionMethod)")
            }

            offset = dataEnd
        }

        AppLog.ugoira.info("ZIP 解析完成，共提取 \(extractedCount) 个文件，失败 \(errorCount) 个")
    }

    private func decompressDeflate(_ data: Data, size: Int) throws -> Data {
        var stream = z_stream()
        stream.zalloc = nil
        stream.zfree = nil
        stream.opaque = nil

        let status = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        if status != Z_OK {
            throw UgoiraError.unzipFailed
        }

        defer { inflateEnd(&stream) }

        let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
        defer { inputBuffer.deallocate() }
        data.copyBytes(to: inputBuffer, count: data.count)

        stream.next_in = inputBuffer
        stream.avail_in = UInt32(data.count)

        let outputBuffer = UnsafeMutablePointer<Bytef>.allocate(capacity: size)
        defer { outputBuffer.deallocate() }

        stream.next_out = outputBuffer
        stream.avail_out = UInt32(size)

        let inflateStatus = inflate(&stream, Z_NO_FLUSH)

        if inflateStatus == Z_OK || inflateStatus == Z_STREAM_END {
            let actualSize = Int(stream.total_out)
            return Data(bytes: outputBuffer, count: actualSize)
        } else {
            throw UgoiraError.unzipFailed
        }
    }
    #endif

    private func checkFramesExist() -> Bool {
        guard let frameCount = metadata?.frames.count, frameCount > 0 else {
            return false
        }

        let fileManager = FileManager.default
        let existingFrames = (0..<frameCount).map { frameURL(for: $0) }
        guard existingFrames.allSatisfy({ fileManager.fileExists(atPath: $0.path) }) else {
            return false
        }

        self.frameURLs = existingFrames
        return true
    }

    func cleanup() {
        Task {
            await clearCache()
        }
        status = .idle
    }

    func clearCache() async {
        try? FileManager.default.removeItem(at: frameDirectory)
        try? FileManager.default.removeItem(at: temporaryDir)
        frameURLs.removeAll()
    }

    static func cleanupLegacyCache() {
        Task.detached(priority: .background) {
            let legacyCacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ugoira", isDirectory: true)
            if FileManager.default.fileExists(atPath: legacyCacheDir.path) {
                try? FileManager.default.removeItem(at: legacyCacheDir)
            }
        }
    }
}

enum UgoiraError: LocalizedError {
    case invalidURL
    case downloadFailed
    case unzipFailed
    case frameNotFound

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无效的 URL"
        case .downloadFailed:
            return "下载失败"
        case .unzipFailed:
            return "解压失败"
        case .frameNotFound:
            return "帧文件不存在"
        }
    }
}
