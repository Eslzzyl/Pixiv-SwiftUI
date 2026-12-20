import CoreText
import Foundation
import Observation
import os
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 已导入的本地字体元数据
struct ImportedReaderFont: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let postScriptName: String
    let fileName: String
    let fileSizeBytes: Int64
    let importedAt: Date
}

/// 单次字体解析的运行时诊断信息
struct FontResolutionDiagnostic: Sendable {
    let family: ReaderFontFamily
    let customFontId: String?
    let requestedName: String
    let actualFontName: String
    let actualFamilyName: String
    let didFallbackToSystem: Bool
    let size: CGFloat
    let weightDescription: String
}

/// 小说阅读器字体管理器：负责本地字体导入、CoreText 注册与运行时字体解析
@MainActor
@Observable
final class NovelFontManager {
    static let shared = NovelFontManager()

    private struct Manifest: Codable, Sendable {
        var importedFonts: [ImportedReaderFont] = []
    }

    private struct RegistryCache: Sendable {
        var importedPostScriptNames: [String: String] = [:]
    }

    private struct ParsedFontDescriptor: Sendable {
        let postScriptName: String
        let displayName: String
    }

    private nonisolated static let registryCache = OSAllocatedUnfairLock(initialState: RegistryCache())
    private nonisolated static let serifCandidatePostScriptNames = ["STSongti-SC-Regular", "Songti SC"]
    private nonisolated static let serifBoldPostScriptNames = ["STSongti-SC-Bold"]
    private static let supportedExtensions: Set<String> = ["ttf", "otf", "ttc"]

    /// 每次注册/导入/删除字体后自增，驱动所有正在渲染的阅读视图自动刷新
    var registrationRevision: Int = 0
    var importedFonts: [ImportedReaderFont] = []

    @ObservationIgnored
    private let fileManager = FileManager.default

    @ObservationIgnored
    private let rootDirectory: URL

    @ObservationIgnored
    private let importedDirectory: URL

    @ObservationIgnored
    private let manifestURL: URL

    private init() {
        let supportDir = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        rootDirectory = supportDir.appendingPathComponent("ReaderFonts", isDirectory: true)
        importedDirectory = rootDirectory.appendingPathComponent("Imported", isDirectory: true)
        manifestURL = rootDirectory.appendingPathComponent("manifest.json")

        ensureDirectoriesExist()
        loadManifestAndRegisterInstalledFonts()
    }

    // MARK: - 字体名称与解析

    /// 获取当前设置对应的可读字体显示名称
    func displayName(for settings: NovelReaderSettings) -> String {
        _ = registrationRevision
        if let customId = settings.customFontId,
           let imported = importedFonts.first(where: { $0.id == customId }) {
            return imported.displayName
        }
        return settings.fontFamily.displayName
    }

    /// 绑定 `@Observable` 依赖并返回当前设置对应的 SwiftUI `Font`
    func font(for settings: NovelReaderSettings, size: CGFloat, weight: Font.Weight = .regular) -> Font {
        _ = registrationRevision
        return Self.resolveSwiftUIFont(
            family: settings.fontFamily,
            customFontId: settings.customFontId,
            size: size,
            weight: weight
        )
    }

    /// 绑定 `@Observable` 依赖并返回指定字体的 SwiftUI `Font`
    func font(
        for family: ReaderFontFamily,
        customFontId: String? = nil,
        size: CGFloat,
        weight: Font.Weight = .regular
    ) -> Font {
        _ = registrationRevision
        return Self.resolveSwiftUIFont(
            family: family,
            customFontId: customFontId,
            size: size,
            weight: weight
        )
    }

    /// 用于列表预览单个已导入字体
    func font(forImportedFont imported: ImportedReaderFont, size: CGFloat) -> Font {
        _ = registrationRevision
        if Self.platformFontInfo(named: imported.postScriptName, size: size) != nil {
            return .custom(imported.postScriptName, fixedSize: size)
        }
        return .system(size: size)
    }

    /// 无锁线程安全的静态字体解析方法，供模型层与非隔离上下文调用
    nonisolated static func resolveSwiftUIFont(
        family: ReaderFontFamily,
        customFontId: String?,
        size: CGFloat,
        weight: Font.Weight = .regular
    ) -> Font {
        let clampedSize = max(6, size)
        if let customFontId,
           let postScriptName = registryCache.withLock({ $0.importedPostScriptNames[customFontId] }),
           !postScriptName.isEmpty,
           platformFontInfo(named: postScriptName, size: clampedSize) != nil {
            // 单字重自定义字体不链式调用 .weight(...)，避免 iOS 静默回退到系统苹方
            return .custom(postScriptName, fixedSize: clampedSize)
        }

        switch family {
        case .default:
            return .system(size: clampedSize, weight: weight, design: .default)
        case .serif:
            #if os(iOS)
            if let matchedName = matchedSerifPostScriptName(preferBold: isBoldWeight(weight), size: clampedSize) {
                return .custom(matchedName, fixedSize: clampedSize)
            }
            return .system(size: clampedSize, weight: weight, design: .serif)
            #else
            return .system(size: clampedSize, weight: weight, design: .serif)
            #endif
        }
    }

    /// 生成当前设置下字体解析的运行时诊断信息
    func diagnostic(for settings: NovelReaderSettings, weight: Font.Weight = .regular) -> FontResolutionDiagnostic {
        _ = registrationRevision
        let size = settings.fontSize
        let systemDefault = Self.systemPlatformFontInfo(size: size)

        if let customId = settings.customFontId {
            let imported = importedFonts.first(where: { $0.id == customId })
            let requestedName = imported?.postScriptName ?? customId
            if let imported, let info = Self.platformFontInfo(named: imported.postScriptName, size: size) {
                return FontResolutionDiagnostic(
                    family: settings.fontFamily,
                    customFontId: customId,
                    requestedName: requestedName,
                    actualFontName: info.fontName,
                    actualFamilyName: info.familyName,
                    didFallbackToSystem: false,
                    size: size,
                    weightDescription: Self.describe(weight: weight)
                )
            }
            return FontResolutionDiagnostic(
                family: settings.fontFamily,
                customFontId: customId,
                requestedName: requestedName,
                actualFontName: systemDefault.fontName,
                actualFamilyName: systemDefault.familyName,
                didFallbackToSystem: true,
                size: size,
                weightDescription: Self.describe(weight: weight)
            )
        }

        switch settings.fontFamily {
        case .default:
            return FontResolutionDiagnostic(
                family: .default,
                customFontId: nil,
                requestedName: systemDefault.fontName,
                actualFontName: systemDefault.fontName,
                actualFamilyName: systemDefault.familyName,
                didFallbackToSystem: false,
                size: size,
                weightDescription: Self.describe(weight: weight)
            )
        case .serif:
            #if os(iOS)
            let matched = Self.matchedSerifPostScriptName(preferBold: Self.isBoldWeight(weight), size: size)
            let requestedName = matched ?? "STSongti-SC-Regular"
            if let matched, let info = Self.platformFontInfo(named: matched, size: size) {
                return FontResolutionDiagnostic(
                    family: .serif,
                    customFontId: nil,
                    requestedName: requestedName,
                    actualFontName: info.fontName,
                    actualFamilyName: info.familyName,
                    didFallbackToSystem: false,
                    size: size,
                    weightDescription: Self.describe(weight: weight)
                )
            }
            return FontResolutionDiagnostic(
                family: .serif,
                customFontId: nil,
                requestedName: requestedName,
                actualFontName: systemDefault.fontName,
                actualFamilyName: systemDefault.familyName,
                didFallbackToSystem: true,
                size: size,
                weightDescription: Self.describe(weight: weight)
            )
            #else
            return FontResolutionDiagnostic(
                family: .serif,
                customFontId: nil,
                requestedName: "system-serif",
                actualFontName: systemDefault.fontName,
                actualFamilyName: systemDefault.familyName,
                didFallbackToSystem: false,
                size: size,
                weightDescription: Self.describe(weight: weight)
            )
            #endif
        }
    }

    /// 跨平台查询指定字体名在运行时的实际字形信息
    nonisolated static func platformFontInfo(named name: String, size: CGFloat) -> (fontName: String, familyName: String)? {
        #if canImport(UIKit)
        guard let font = UIFont(name: name, size: size) else { return nil }
        return (font.fontName, font.familyName)
        #elseif canImport(AppKit)
        guard let font = NSFont(name: name, size: size) else { return nil }
        return (font.fontName, font.familyName ?? "")
        #else
        return nil
        #endif
    }

    nonisolated static func systemPlatformFontInfo(size: CGFloat) -> (fontName: String, familyName: String) {
        #if canImport(UIKit)
        let font = UIFont.systemFont(ofSize: size)
        return (font.fontName, font.familyName)
        #elseif canImport(AppKit)
        let font = NSFont.systemFont(ofSize: size)
        return (font.fontName, font.familyName ?? "")
        #else
        return ("system", "system")
        #endif
    }

    private nonisolated static func isBoldWeight(_ weight: Font.Weight) -> Bool {
        weight == .semibold || weight == .bold || weight == .heavy || weight == .black
    }

    private nonisolated static func describe(weight: Font.Weight) -> String {
        if weight == .ultraLight { return "ultraLight" }
        if weight == .thin { return "thin" }
        if weight == .light { return "light" }
        if weight == .medium { return "medium" }
        if weight == .semibold { return "semibold" }
        if weight == .bold { return "bold" }
        if weight == .heavy { return "heavy" }
        if weight == .black { return "black" }
        return "regular"
    }

    private nonisolated static func matchedSerifPostScriptName(preferBold: Bool, size: CGFloat) -> String? {
        if preferBold {
            for candidate in serifBoldPostScriptNames where platformFontInfo(named: candidate, size: size) != nil {
                return candidate
            }
        }
        for candidate in serifCandidatePostScriptNames where platformFontInfo(named: candidate, size: size) != nil {
            return candidate
        }
        return nil
    }

    // MARK: - 本地字体导入与删除

    /// 从用户选择的文件导入本地字体（.ttf / .otf / .ttc）
    func importLocalFont(from sourceURL: URL) throws -> ImportedReaderFont {
        ensureDirectoriesExist()

        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fileExtension = sourceURL.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(fileExtension) else {
            throw NSError(
                domain: "NovelFontManager.Import",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "仅支持导入 .ttf、.otf 或 .ttc 字体文件")]
            )
        }

        let fontId = UUID().uuidString.lowercased()
        let fileName = "\(fontId).\(fileExtension)"
        let destinationURL = importedDirectory.appendingPathComponent(fileName)
        let tempURL = importedDirectory.appendingPathComponent(".import-\(fontId).\(fileExtension)")
        defer {
            try? fileManager.removeItem(at: tempURL)
        }

        try fileManager.copyItem(at: sourceURL, to: tempURL)

        guard let descriptor = Self.extractFontDescriptor(from: tempURL) else {
            throw NSError(
                domain: "NovelFontManager.Import",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "无法解析该字体文件，请确认文件未损坏")]
            )
        }

        if let existing = importedFonts.first(where: { $0.postScriptName == descriptor.postScriptName }) {
            AppLog.novel.info("[NovelFont] 导入字体已存在，复用既有条目 postScript=\(existing.postScriptName) id=\(existing.id)")
            return existing
        }

        let bytes = fileSize(at: tempURL) ?? 0
        try fileManager.moveItem(at: tempURL, to: destinationURL)

        do {
            try registerFont(at: destinationURL)
        } catch {
            try? fileManager.removeItem(at: destinationURL)
            throw error
        }

        let fallbackName = sourceURL.deletingPathExtension().lastPathComponent
        let displayName = descriptor.displayName.isEmpty ? fallbackName : descriptor.displayName
        let imported = ImportedReaderFont(
            id: fontId,
            displayName: displayName,
            postScriptName: descriptor.postScriptName,
            fileName: fileName,
            fileSizeBytes: bytes,
            importedAt: Date()
        )

        importedFonts.append(imported)
        syncRegistryCache()
        saveManifest()
        registrationRevision += 1

        let runtimeInfo = Self.platformFontInfo(named: imported.postScriptName, size: 16)
        AppLog.novel.info("[NovelFont] 本地字体导入成功 id=\(imported.id) displayName=\(imported.displayName) postScript=\(imported.postScriptName) bytes=\(bytes) runtimeFont=\(runtimeInfo?.fontName ?? "nil") runtimeFamily=\(runtimeInfo?.familyName ?? "nil")")
        return imported
    }

    /// 删除已导入的本地字体
    func deleteImportedFont(id: String) {
        guard let index = importedFonts.firstIndex(where: { $0.id == id }) else { return }
        let removed = importedFonts.remove(at: index)
        let fileURL = importedDirectory.appendingPathComponent(removed.fileName)

        if fileManager.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            unregisterFont(at: fileURL)
            try? fileManager.removeItem(at: fileURL)
        }

        syncRegistryCache()
        saveManifest()
        registrationRevision += 1

        if NovelReaderSettingsCenter.shared.settings.customFontId == id {
            NovelReaderSettingsCenter.shared.settings.customFontId = nil
        }

        AppLog.novel.info("[NovelFont] 已删除本地字体 id=\(id) postScript=\(removed.postScriptName)")
    }

    // MARK: - 持久化与 CoreText 注册

    private func ensureDirectoriesExist() {
        try? fileManager.createDirectory(at: importedDirectory, withIntermediateDirectories: true)
    }

    private func loadManifestAndRegisterInstalledFonts() {
        var manifest = Manifest()
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode(Manifest.self, from: data) {
            manifest = decoded
        }

        var manifestDirty = false
        var validImported: [ImportedReaderFont] = []
        for font in manifest.importedFonts {
            let fileURL = importedDirectory.appendingPathComponent(font.fileName)
            guard fileManager.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
                manifestDirty = true
                AppLog.novel.warning("[NovelFont] 清理缺失文件的本地字体记录 id=\(font.id) file=\(font.fileName)")
                continue
            }

            do {
                try registerFont(at: fileURL)
                validImported.append(font)
                let runtimeInfo = Self.platformFontInfo(named: font.postScriptName, size: 16)
                AppLog.novel.info("[NovelFont] 启动注册本地字体 id=\(font.id) postScript=\(font.postScriptName) runtimeFont=\(runtimeInfo?.fontName ?? "nil")")
            } catch {
                AppLog.novel.error("[NovelFont] 启动注册本地字体失败 id=\(font.id) error=\(error.localizedDescription)")
            }
        }

        importedFonts = validImported
        syncRegistryCache()

        if manifestDirty {
            saveManifest()
        }

        AppLog.novel.info("[NovelFont] 初始化完成 imported=\(validImported.count)")
    }

    private func syncRegistryCache() {
        let importedSnapshot = Dictionary(
            uniqueKeysWithValues: importedFonts.map { ($0.id, $0.postScriptName) }
        )
        Self.registryCache.withLock { cache in
            cache.importedPostScriptNames = importedSnapshot
        }
    }

    private func saveManifest() {
        let manifest = Manifest(importedFonts: importedFonts)
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    private func registerFont(at url: URL) throws {
        var cfError: Unmanaged<CFError>?
        let success = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &cfError)
        if success {
            return
        }
        if let error = cfError?.takeRetainedValue() {
            let domain = CFErrorGetDomain(error)
            let code = CFErrorGetCode(error)
            if domain == kCTFontManagerErrorDomain && code == CTFontManagerError.alreadyRegistered.rawValue {
                return
            }
            throw error as Error
        }
        throw NSError(
            domain: "NovelFontManager.Register",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "CoreText 注册字体失败")]
        )
    }

    private func unregisterFont(at url: URL) {
        var cfError: Unmanaged<CFError>?
        let success = CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &cfError)
        if !success, let error = cfError?.takeRetainedValue() {
            AppLog.novel.warning("[NovelFont] 注销字体警告 file=\(url.lastPathComponent) error=\((error as Error).localizedDescription)")
        }
    }

    private nonisolated static func extractFontDescriptor(from url: URL) -> ParsedFontDescriptor? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first,
              let postScriptName = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
              !postScriptName.isEmpty else {
            return nil
        }
        let displayName = (CTFontDescriptorCopyAttribute(first, kCTFontDisplayNameAttribute) as? String)
            ?? (CTFontDescriptorCopyAttribute(first, kCTFontFamilyNameAttribute) as? String)
            ?? postScriptName
        return ParsedFontDescriptor(postScriptName: postScriptName, displayName: displayName)
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let sizeNumber = attributes[.size] as? NSNumber else {
            return nil
        }
        return sizeNumber.int64Value
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
