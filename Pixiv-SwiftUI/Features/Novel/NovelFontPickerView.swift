import SwiftUI
import UniformTypeIdentifiers

struct NovelFontPickerView: View {
    @Bindable var store: NovelReaderStore
    private let fontStore: NovelFontStore
    @State private var showingImporter = false
    @State private var deletingFont: NovelImportedFont?
    @State private var errorMessage: String?

    init(store: NovelReaderStore, fontStore: NovelFontStore = .shared) {
        self.store = store
        self.fontStore = fontStore
    }

    var body: some View {
        List {
            Section("系统字体") {
                ForEach(ReaderFontFamily.allCases, id: \.self) { family in
                    Button {
                        selectBuiltin(family)
                    } label: {
                        fontRow(
                            name: family.displayName,
                            font: family.font(size: 16),
                            selected: store.settings.customFontPostScriptName == nil && store.settings.fontFamily == family
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            Section("导入字体") {
                if fontStore.isLoaded && fontStore.fonts.isEmpty {
                    Text("导入字体后将在此显示")
                        .foregroundStyle(.secondary)
                }
                ForEach(fontStore.fonts) { font in
                    HStack {
                        Button {
                            selectCustom(font)
                        } label: {
                            fontRow(
                                name: font.displayName,
                                font: .custom(font.postScriptName, fixedSize: 16),
                                selected: store.settings.customFontPostScriptName == font.postScriptName
                            )
                        }
                        .buttonStyle(.plain)
                        #if os(macOS)
                        Button(role: .destructive) {
                            deletingFont = font
                        } label: {
                            Label("删除", systemImage: "trash")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        #endif
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            deletingFont = font
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button("删除", role: .destructive) { deletingFont = font }
                    }
                }
                Button {
                    showingImporter = true
                } label: {
                    Label("导入字体…", systemImage: "plus")
                }
            }
            Section {
                Text("本地字体文件不会同步到其他设备。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(fontStore.isBusy)
        .overlay {
            if !fontStore.isLoaded { ProgressView() }
        }
        .navigationTitle("字体")
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.font, UTType(filenameExtension: "ttc") ?? .font],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do {
                        try await fontStore.importFont(from: url)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
        .alert(
            "字体操作失败",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog(
            "删除字体？",
            isPresented: Binding(get: { deletingFont != nil }, set: { if !$0 { deletingFont = nil } }),
            titleVisibility: .visible,
            presenting: deletingFont
        ) { font in
            Button("删除", role: .destructive) {
                Task {
                    do {
                        try await fontStore.removeFont(font)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("删除此字体文件及其中的所有字体？")
        }
        .task {
            await fontStore.load()
            if let error = fontStore.error { errorMessage = error.localizedDescription }
        }
    }

    private func fontRow(name: String, font: Font, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                Text(verbatim: "简体 繁體 日本語 Aa123")
                    .font(font)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if selected {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectBuiltin(_ family: ReaderFontFamily) {
        var settings = store.settings
        settings.fontFamily = family
        settings.customFontPostScriptName = nil
        settings.customFontDisplayName = nil
        store.settings = settings
    }

    private func selectCustom(_ font: NovelImportedFont) {
        var settings = store.settings
        settings.customFontPostScriptName = font.postScriptName
        settings.customFontDisplayName = font.displayName
        store.settings = settings
    }
}

#Preview {
    NavigationStack {
        NovelFontPickerView(
            store: NovelReaderStore(novelId: 12345),
            fontStore: NovelFontStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("ReaderFontPreview"))
        )
    }
}
