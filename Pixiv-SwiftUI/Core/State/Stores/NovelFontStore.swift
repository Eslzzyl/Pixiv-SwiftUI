import CoreText
import Foundation
import Observation
import os.log

struct NovelImportedFont: Identifiable, Equatable, Sendable {
    var id: String { postScriptName }
    let postScriptName: String
    let displayName: String
    let fileName: String
}

@MainActor
@Observable
final class NovelFontStore {
    static let shared = NovelFontStore()

    private(set) var fonts: [NovelImportedFont] = []
    private(set) var isLoaded = false
    private(set) var isBusy = false
    private(set) var error: AppError?
    private(set) var downloadingFamily: ReaderFontFamily?
    private(set) var downloadProgress: Double = 0
    private var systemFontNames: Set<String> = []
    private var availableNames: Set<String> = []
    private let directory: URL
    @ObservationIgnored private var loadingTask: Task<Void, Never>?
    @ObservationIgnored private var retiredFiles: [FontFile] = []

    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory
            .appendingPathComponent("ReaderFonts", isDirectory: true)
    }

    func load() async {
        if let loadingTask {
            await loadingTask.value
            return
        }
        guard !isLoaded else { return }
        isBusy = true
        let directory = directory
        let task = Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Self.scan(directory: directory)
            }.value
            setFonts(result.fonts)
            refreshSystemFonts()
            retiredFiles = result.retiredFiles
            if !result.errors.isEmpty {
                error = .decodingError(result.errors.joined(separator: "\n"))
            }
            isLoaded = true
            isBusy = false
            loadingTask = nil
        }
        loadingTask = task
        await task.value
    }

    func importFont(from source: URL) async throws {
        await load()
        try beginOperation()
        defer { isBusy = false }
        let directory = directory
        let retiredFiles = retiredFiles
        do {
            let file = try await Task.detached(priority: .userInitiated) {
                try Self.copyAndRegister(source: source, directory: directory, retiredFiles: retiredFiles)
            }.value
            self.retiredFiles.removeAll { $0.url == file.url }
            setFonts(fonts + file.fonts)
            error = nil
        } catch {
            let appError = (error as? AppError) ?? .unknown(error)
            self.error = appError
            throw appError
        }
    }

    func removeFont(_ font: NovelImportedFont) async throws {
        await load()
        try beginOperation()
        defer { isBusy = false }
        let faces = fonts.filter { $0.fileName == font.fileName }
        guard !faces.isEmpty else { return }
        let file = FontFile(url: directory.appendingPathComponent(font.fileName), fonts: faces)
        do {
            let retained = try await Task.detached(priority: .userInitiated) {
                try Self.markAndRemove(file.url)
            }.value
            if retained { retiredFiles.append(file) }
            setFonts(fonts.filter { $0.fileName != font.fileName })
            var settings = NovelReaderSettingsCenter.shared.settings
            if faces.contains(where: { $0.postScriptName == settings.customFontPostScriptName }) {
                settings.customFontPostScriptName = nil
                settings.customFontDisplayName = nil
                NovelReaderSettingsCenter.shared.settings = settings
            }
            error = nil
        } catch {
            let appError = (error as? AppError) ?? .unknown(error)
            self.error = appError
            throw appError
        }
    }

    func font(named name: String) -> NovelImportedFont? {
        fonts.first { $0.postScriptName == name }
    }

    func contains(_ name: String) -> Bool {
        availableNames.contains(name)
    }

    func isAvailable(_ family: ReaderFontFamily) -> Bool {
        guard let name = family.postScriptName else { return true }
        return systemFontNames.contains(name)
    }

    func refreshSystemFonts() {
        systemFontNames = Set(ReaderFontFamily.allCases.compactMap(\.postScriptName).filter { name in
            let font = CTFontCreateWithName(name as CFString, 12, nil)
            return CTFontCopyPostScriptName(font) as String == name
        })
    }

    func download(_ family: ReaderFontFamily) async throws {
        await load()
        refreshSystemFonts()
        guard !isAvailable(family), let name = family.postScriptName else { return }
        guard downloadingFamily == nil else {
            throw AppError.decodingError(String(localized: "字体正在下载，请稍后重试。"))
        }
        downloadingFamily = family
        downloadProgress = 0
        defer {
            refreshSystemFonts()
            downloadingFamily = nil
            downloadProgress = 0
        }
        var failure: String?
        for await event in Self.downloadEvents(name: name) {
            switch event {
            case .progress(let progress): downloadProgress = progress
            case .failure(let message): failure = message
            }
        }
        refreshSystemFonts()
        guard isAvailable(family) else {
            throw AppError.decodingError(failure ?? String(localized: "字体下载未完成，请重试。"))
        }
    }

    private enum DownloadEvent: Sendable {
        case progress(Double)
        case failure(String)
    }

    private nonisolated static func downloadEvents(name: String) -> AsyncStream<DownloadEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: name] as CFDictionary)
            let started = CTFontDescriptorMatchFontDescriptorsWithProgressHandler([descriptor] as CFArray, nil) { state, info in
                let info = info as NSDictionary
                switch state {
                case .downloading:
                    let percentage = (info[kCTFontDescriptorMatchingPercentage] as? NSNumber)?.doubleValue ?? 0
                    continuation.yield(.progress(min(max(percentage / 100, 0), 1)))
                case .didFailWithError:
                    let error = info[kCTFontDescriptorMatchingError] as? NSError
                    continuation.yield(.failure(error?.localizedDescription ?? String(localized: "字体下载失败，请重试。")))
                    continuation.finish()
                    return false
                case .didFinish:
                    continuation.finish()
                default:
                    break
                }
                return true
            }
            if !started {
                continuation.yield(.failure(String(localized: "字体下载启动失败，请重试。")))
                continuation.finish()
            }
        }
    }

    private func beginOperation() throws {
        guard !isBusy else {
            let appError = AppError.decodingError(String(localized: "字体操作正在进行，请稍后重试。"))
            error = appError
            throw appError
        }
        isBusy = true
    }

    private func setFonts(_ fonts: [NovelImportedFont]) {
        self.fonts = fonts.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        availableNames = Set(fonts.map(\.postScriptName))
    }

    private struct FontFile: Sendable {
        let url: URL
        let fonts: [NovelImportedFont]
    }

    private struct ScanResult: Sendable {
        var fonts: [NovelImportedFont] = []
        var retiredFiles: [FontFile] = []
        var errors: [String] = []
    }

    private nonisolated static func scan(directory: URL) -> ScanResult {
        var result = ScanResult()
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let urls = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            var names: Set<String> = []
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where isFontFile(url) {
                do {
                    if manager.fileExists(atPath: removalMarker(url).path) {
                        if try markAndRemove(url) {
                            result.retiredFiles.append(FontFile(url: url, fonts: try descriptors(url)))
                        }
                        continue
                    }
                    let faces = try descriptors(url)
                    if let duplicate = faces.first(where: { names.contains($0.postScriptName) }) {
                        throw duplicateError(duplicate.postScriptName)
                    }
                    try register(url)
                    result.fonts.append(contentsOf: faces)
                    names.formUnion(faces.map(\.postScriptName))
                } catch {
                    result.errors.append(error.localizedDescription)
                    AppLog.novel.error("字体加载失败: \(url.lastPathComponent), \(error.localizedDescription)")
                }
            }
        } catch {
            result.errors.append(error.localizedDescription)
            AppLog.novel.error("字体目录读取失败: \(error.localizedDescription)")
        }
        return result
    }

    private nonisolated static func isFontFile(_ url: URL) -> Bool {
        ["ttf", "otf", "ttc"].contains(url.pathExtension.lowercased())
    }

    private nonisolated static func descriptors(_ url: URL) throws -> [NovelImportedFont] {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              !descriptors.isEmpty else {
            throw AppError.decodingError(String(localized: "字体文件不包含可用字体。"))
        }
        var names: Set<String> = []
        return try descriptors.compactMap { descriptor in
            guard let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String,
                  !name.isEmpty else {
                throw AppError.decodingError(String(localized: "字体缺少 PostScript 名称。"))
            }
            guard names.insert(name).inserted else { return nil }
            let displayName = (CTFontDescriptorCopyAttribute(descriptor, kCTFontDisplayNameAttribute) as? String) ?? name
            return NovelImportedFont(postScriptName: name, displayName: displayName, fileName: url.lastPathComponent)
        }
    }

    private nonisolated static func copyAndRegister(source: URL, directory: URL, retiredFiles: [FontFile]) throws -> FontFile {
        guard isFontFile(source) else {
            throw AppError.decodingError(String(localized: "仅支持 TTF、OTF 和 TTC 字体文件。"))
        }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(source.pathExtension.lowercased())
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var committed = false
        defer {
            if !committed { removeUncommitted(destination) }
        }
        try manager.copyItem(at: source, to: destination)
        let faces = try descriptors(destination)
        let names = Set(faces.map(\.postScriptName))
        for retired in retiredFiles where retired.fonts.contains(where: { names.contains($0.postScriptName) }) {
            guard names == Set(retired.fonts.map(\.postScriptName)),
                  manager.contentsEqual(atPath: destination.path, andPath: retired.url.path) else {
                throw AppError.decodingError(String(localized: "字体已删除，重新导入其他版本前请重启应用。"))
            }
            try manager.removeItem(at: removalMarker(retired.url))
            return retired
        }
        for name in names {
            let font = CTFontCreateWithName(name as CFString, 12, nil)
            if CTFontCopyPostScriptName(font) as String == name { throw duplicateError(name) }
        }
        try register(destination)
        committed = true
        return FontFile(url: destination, fonts: faces)
    }

    private nonisolated static func duplicateError(_ name: String) -> AppError {
        .decodingError(String(localized: "字体「\(name)」已存在或与系统字体重名。"))
    }

    private nonisolated static func register(_ url: URL) throws {
        var registrationError: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &registrationError) { return }
        let error = registrationError?.takeRetainedValue()
        if error.map({ CFErrorGetCode($0) }) == CTFontManagerError.alreadyRegistered.rawValue { return }
        var cleanupError: Unmanaged<CFError>?
        if !CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &cleanupError),
           let cleanupError = cleanupError?.takeRetainedValue(),
           CFErrorGetCode(cleanupError) != CTFontManagerError.notRegistered.rawValue {
            AppLog.novel.error("字体注册清理失败: \(String(describing: cleanupError))")
        }
        let detail = error.map { CFErrorCopyDescription($0) as String } ?? url.lastPathComponent
        throw AppError.decodingError(String(localized: "字体注册失败：\(detail)"))
    }

    private nonisolated static func removalMarker(_ url: URL) -> URL {
        url.appendingPathExtension("removed")
    }

    private nonisolated static func markAndRemove(_ url: URL) throws -> Bool {
        let marker = removalMarker(url)
        try Data().write(to: marker, options: .atomic)
        var unregistrationError: Unmanaged<CFError>?
        let unregistered = CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &unregistrationError)
        if !unregistered, let error = unregistrationError?.takeRetainedValue() {
            let code = CFErrorGetCode(error)
            if code == CTFontManagerError.inUse.rawValue { return true }
            if code != CTFontManagerError.notRegistered.rawValue {
                try FileManager.default.removeItem(at: marker)
                let detail = CFErrorCopyDescription(error) as String
                throw AppError.decodingError(String(localized: "字体注销失败：\(detail)"))
            }
        }
        do {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.removeItem(at: marker)
        } catch {
            AppLog.novel.error("已删除字体的文件清理失败: \(error.localizedDescription)")
        }
        return false
    }

    private nonisolated static func removeUncommitted(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            AppLog.novel.error("字体导入清理失败: \(error.localizedDescription)")
            do {
                try Data().write(to: removalMarker(url), options: .atomic)
            } catch {
                AppLog.novel.error("字体清理标记写入失败: \(error.localizedDescription)")
            }
        }
    }
}
