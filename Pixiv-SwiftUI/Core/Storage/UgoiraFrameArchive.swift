import Foundation
import ImageIO
import ZIPFoundation

nonisolated enum UgoiraFrameArchive {
    @concurrent static func diskStorageSize(at root: URL) async throws -> Int64 {
        try Task.checkCancellation()

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root.path) else { return 0 }

        let rootValues: URLResourceValues
        do {
            rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            guard !fileManager.fileExists(atPath: root.path) else { throw error }
            return 0
        }
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { return 0 }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return 0
        }

        var total: Int64 = 0
        while let item = enumerator.nextObject() {
            try Task.checkCancellation()
            guard let url = item as? URL else { continue }

            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch {
                guard !fileManager.fileExists(atPath: url.path) else { throw error }
                continue
            }

            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if values.isRegularFile == true, let fileSize = values.fileSize {
                total += Int64(fileSize)
            }
        }
        return total
    }

    @concurrent static func removeCache(at root: URL) async throws {
        try Task.checkCancellation()

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root.path) else { return }
        do {
            try fileManager.removeItem(at: root)
        } catch {
            guard !fileManager.fileExists(atPath: root.path) else { throw error }
        }
    }

    @concurrent static func cached(in directory: URL, names: [String]) async throws -> [URL]? {
        try Task.checkCancellation()
        let names = try validatedNames(names)
        let fileManager = FileManager.default

        guard isDirectory(directory) else { return nil }

        let directURLs = names.map { directory.appendingPathComponent($0, isDirectory: false) }
        if try await validCache(
            urls: directURLs,
            expectedNames: Set(names),
            in: directory,
            fileManager: fileManager
        ) {
            return directURLs
        }

        let legacyIndexByName = Dictionary(
            uniqueKeysWithValues: names.sorted().enumerated().map { ($1, $0) }
        )
        let legacyURLs = names.compactMap { name -> URL? in
            guard let index = legacyIndexByName[name] else { return nil }
            return directory.appendingPathComponent(
                String(format: "frame_%05d.jpg", index),
                isDirectory: false
            )
        }
        guard legacyURLs.count == names.count else { return nil }
        if try await validCache(
            urls: legacyURLs,
            expectedNames: Set(legacyIndexByName.values.map {
                String(format: "frame_%05d.jpg", $0)
            }),
            in: directory,
            fileManager: fileManager
        ) {
            return legacyURLs
        }

        return nil
    }

    @concurrent static func extract(
        zip: URL,
        into directory: URL,
        names: [String]
    ) async throws -> [URL] {
        try Task.checkCancellation()
        let names = try validatedNames(names)

        let fileManager = FileManager.default
        let parent = directory.deletingLastPathComponent()
        let stagingDirectory = parent.appendingPathComponent(
            ".ugoira-frames-\(UUID().uuidString)",
            isDirectory: true
        )
        var published = false
        defer {
            if !published {
                try? fileManager.removeItem(at: stagingDirectory)
            }
        }

        do {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

            let archive = try Archive(url: zip, accessMode: .read)
            var entries: [String: Entry] = [:]
            var entryKeys = Set<String>()
            for entry in archive {
                try Task.checkCancellation()
                guard entry.type == .file else { continue }
                let key = entry.path.lowercased()
                guard entryKeys.insert(key).inserted else { throw UgoiraError.frameNotFound }
                entries[entry.path] = entry
            }

            guard entries.count == names.count else { throw UgoiraError.frameNotFound }

            for name in names {
                try Task.checkCancellation()
                guard let entry = entries[name] else { throw UgoiraError.frameNotFound }
                let outputURL = stagingDirectory.appendingPathComponent(name, isDirectory: false)
                let checksum = try archive.extract(entry, to: outputURL)
                guard checksum == entry.checksum,
                      isRegularFile(outputURL),
                      try await isValidImage(at: outputURL) else {
                    throw UgoiraError.unzipFailed
                }
            }

            try Task.checkCancellation()
            if fileManager.fileExists(atPath: directory.path) {
                _ = try fileManager.replaceItemAt(
                    directory,
                    withItemAt: stagingDirectory,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: stagingDirectory, to: directory)
            }
            published = true
            return names.map { directory.appendingPathComponent($0, isDirectory: false) }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as UgoiraError {
            throw error
        } catch {
            throw UgoiraError.unzipFailed
        }
    }

    private static func validatedNames(_ names: [String]) throws -> [String] {
        guard !names.isEmpty else { throw UgoiraError.frameNotFound }
        var keys = Set<String>(minimumCapacity: names.count)
        for name in names {
            guard !name.isEmpty,
                  !name.contains("/"),
                  !name.contains("\\"),
                  name != ".",
                  name != "..",
                  isSupportedImageName(name),
                  keys.insert(name.lowercased()).inserted else {
                throw UgoiraError.frameNotFound
            }
        }
        return names
    }

    private static func validCache(
        urls: [URL],
        expectedNames: Set<String>,
        in directory: URL,
        fileManager: FileManager
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard urls.count == expectedNames.count else { return false }

        let contents: [URL]
        do {
            contents = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: []
            )
        } catch {
            return false
        }
        guard contents.count == urls.count else { return false }

        var regularNames = Set<String>(minimumCapacity: contents.count)
        for content in contents {
            try Task.checkCancellation()
            guard isRegularFile(content) else { return false }
            regularNames.insert(content.lastPathComponent)
        }
        guard regularNames == expectedNames else { return false }

        for url in urls {
            try Task.checkCancellation()
            guard isSupportedImageName(url.lastPathComponent),
                  try await isValidImage(at: url) else {
                return false
            }
        }
        return true
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            return false
        }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func isSupportedImageName(_ name: String) -> Bool {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg":
            return true
        default:
            return false
        }
    }

    private static func isValidImage(at url: URL) async throws -> Bool {
        try Task.checkCancellation()
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.intValue > 0,
              height.intValue > 0 else {
            return false
        }
        try Task.checkCancellation()
        return true
    }
}
