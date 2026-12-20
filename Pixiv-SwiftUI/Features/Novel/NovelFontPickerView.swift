import SwiftUI
import UniformTypeIdentifiers

struct NovelFontPickerView: View {
    @Bindable var store: NovelReaderStore
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.dismiss) private var dismiss

    @State private var showFileImporter = false
    @State private var alertMessage: String?

    private let fontManager = NovelFontManager.shared

    private var allowedFontTypes: [UTType] {
        var types: [UTType] = [.font]
        for ext in ["ttf", "otf", "ttc"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }

    var body: some View {
        let _ = fontManager.registrationRevision

        Form {
            previewSection
            systemFontsSection
            importedFontsSection
        }
        #if os(macOS)
        .formStyle(.grouped)
        .frame(minWidth: 400, minHeight: 460)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        #else
        .navigationTitle("阅读字体")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: allowedFontTypes,
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
        .alert("字体导入失败", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("确定", role: .cancel) {
                alertMessage = nil
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Preview

    private var previewSection: some View {
        Section("预览") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(fontManager.displayName(for: store.settings))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(store.settings.fontSize))pt")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                Text("月色真美，风也温柔。文字在屏幕上舒展开来，适合安静地读完一个长篇故事。")
                    .font(fontManager.font(for: store.settings, size: store.settings.fontSize))
                    .lineSpacing(store.settings.fontSize * max(0.2, store.settings.lineHeight - 1))
                Text("「今日もいい一日になりますように。」 0123456789 ABC abc")
                    .font(fontManager.font(for: store.settings, size: max(8, store.settings.fontSize - 1)))
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - System Fonts

    private var systemFontsSection: some View {
        Section("系统字体") {
            ForEach(ReaderFontFamily.allCases, id: \.self) { family in
                let isSelected = store.settings.customFontId == nil && store.settings.fontFamily == family
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(family.displayName)
                            .font(fontManager.font(for: family, size: 16))
                            .foregroundColor(.primary)
                        Text(family.subtitle)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundColor(themeManager.currentColor)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    store.settings.fontFamily = family
                    store.settings.customFontId = nil
                }
            }
        }
    }

    // MARK: - Imported Fonts

    private var importedFontsSection: some View {
        Section {
            ForEach(fontManager.importedFonts) { imported in
                let isSelected = store.settings.customFontId == imported.id
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(imported.displayName)
                            .font(fontManager.font(forImportedFont: imported, size: 16))
                            .foregroundColor(.primary)
                        Text("\(imported.postScriptName) · \(NovelFontManager.formatByteCount(imported.fileSizeBytes))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundColor(themeManager.currentColor)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    // 保持 fontFamily 为原有枚举值（default / serif），确保旧版 WebDAV 恢复兼容
                    store.settings.customFontId = imported.id
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        fontManager.deleteImportedFont(id: imported.id)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
                .contextMenu {
                    Button(role: .destructive) {
                        fontManager.deleteImportedFont(id: imported.id)
                    } label: {
                        Label("删除字体", systemImage: "trash")
                    }
                }
            }

            Button {
                showFileImporter = true
            } label: {
                Label("导入本地字体 (.ttf / .otf / .ttc)", systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("本地导入字体")
        } footer: {
            Text("可从「文件」导入自己喜欢的开源或个人字体文件，仅保存在本机应用目录中。")
        }
    }

    // MARK: - Actions

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let imported = try fontManager.importLocalFont(from: url)
                store.settings.customFontId = imported.id
            } catch {
                alertMessage = error.localizedDescription
                AppLog.novel.error("[NovelFont] 导入本地字体失败 error=\(error.localizedDescription)")
            }
        case .failure(let error):
            alertMessage = error.localizedDescription
            AppLog.novel.error("[NovelFont] 打开文件选择器失败 error=\(error.localizedDescription)")
        }
    }
}

#Preview {
    NavigationStack {
        NovelFontPickerView(store: NovelReaderStore(novelId: 12345))
            .environment(ThemeManager.shared)
    }
}
