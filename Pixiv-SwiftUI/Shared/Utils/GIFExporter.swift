import Foundation
import os.log
import UniformTypeIdentifiers
import ImageIO

nonisolated struct GIFExporter {
    @concurrent
    static func export(
        frameURLs: [URL],
        delays: [TimeInterval],
        outputURL: URL,
        loopCount: Int = 0
    ) async throws {
        guard frameURLs.count == delays.count else {
            throw GIFExportError.frameCountMismatch
        }

        guard !frameURLs.isEmpty else {
            throw GIFExportError.noFrames
        }

        let fileManager = FileManager.default
        let temporaryURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.lastPathComponent).\(UUID().uuidString).tmp")

        try fileManager.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        defer {
            try? fileManager.removeItem(at: temporaryURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(
            temporaryURL as CFURL,
            UTType.gif.identifier as CFString,
            frameURLs.count,
            nil
        ) else {
            throw GIFExportError.creationFailed
        }

        let gifProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: loopCount
            ]
        ]
        CGImageDestinationSetProperties(destination, gifProperties as CFDictionary)

        for (index, url) in frameURLs.enumerated() {
            try Task.checkCancellation()

            do {
                try autoreleasepool {
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                          CGImageSourceGetStatus(source) == .statusComplete,
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        throw GIFExportError.imageLoadFailed
                    }
                    let properties: [CFString: Any] = [
                        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delays[index]]
                    ]
                    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
                }
            } catch {
                AppLog.download.debug("帧 \(index) 处理失败: \(error)")
                throw GIFExportError.imageLoadFailed
            }
        }

        AppLog.download.info("成功处理 \(frameURLs.count) 帧")

        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else {
            throw GIFExportError.finalizationFailed
        }
        try Task.checkCancellation()

        if fileManager.fileExists(atPath: outputURL.path) {
            _ = try fileManager.replaceItemAt(
                outputURL,
                withItemAt: temporaryURL,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        } else {
            try fileManager.moveItem(at: temporaryURL, to: outputURL)
        }

        AppLog.download.info("GIF 导出成功: \(outputURL)")
    }
}

nonisolated enum GIFExportError: LocalizedError {
    case frameCountMismatch
    case noFrames
    case creationFailed
    case finalizationFailed
    case imageLoadFailed

    var errorDescription: String? {
        switch self {
        case .frameCountMismatch:
            return "帧数量不匹配"
        case .noFrames:
            return "没有可导出的帧"
        case .creationFailed:
            return "GIF 创建失败"
        case .finalizationFailed:
            return "GIF 生成失败"
        case .imageLoadFailed:
            return "图片加载失败"
        }
    }
}
