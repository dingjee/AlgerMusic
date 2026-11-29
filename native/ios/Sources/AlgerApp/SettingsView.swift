import AlgerKit
import SwiftUI
import UniformTypeIdentifiers

/// 设置：账号状态、服务状态、**导入入口**（音频文件 / Spotify）、
/// **历史入口**、动态音源与版本。只放真实能力，不放占位开关。
///
/// 口径：
/// - **历史只放入口**：保留期与清理都在各自历史列表里（进入即见，
///   空态也看得到保留期）；
/// - **下载目录只读** → 不再单列「Downloads Folder / Location」；
///   用户找得到的路径口径（Files → On My iPhone / On My iPad → Alger Music
///   → Downloads）仍在 **媒体库空态** 里，与这里同一条口径；
/// - **导入流程无损迁移**：多选、安全作用域、重名安全、元数据落盘、
///   重扫与反馈都沿用原实现（`LocalFileImporter`），不改变存储位置。
///
/// **English-first**：界面文案默认英语。
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @State private var showingLogin = false
    @State private var confirmingSignOut = false
    @State private var showingImporter = false
    @State private var isImporting = false

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    ForEach(AppAppearance.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityValue(appearance.title)
                .accessibilityIdentifier("appearance-theme")
            }

            Section("Account") {
                if model.isLoggedIn, let account = model.account {
                    HStack {
                        Text(account.nickname)
                        Spacer()
                        Text("#\(account.userId)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button("Sign Out", role: .destructive) {
                        confirmingSignOut = true
                    }
                } else {
                    LabeledContent("NetEase Cloud Music") {
                        Text("Not signed in")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        showingLogin = true
                    } label: {
                        Label("Sign in to NetEase Cloud Music", systemImage: "person.circle")
                    }
                }
                if let issue = model.sessionIssue {
                    Text(issue)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Music Service") {
                LabeledContent("Status") {
                    Text(model.service == nil ? "Not connected" : "Connected")
                        .foregroundStyle(model.service == nil ? .secondary : .primary)
                }
                if let issue = model.bridgeIssue {
                    Text(issue)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Reconnect") {
                        Task { await model.connectBridge() }
                    }
                }
            }

            Section("Music Sources") {
                NavigationLink {
                    CustomSourcesSettingsView().environmentObject(model)
                } label: {
                    LabeledContent("Custom Sources") {
                        Text("Meting / custom JSON")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // 导入：系统选取器（音频文件，多选）+ Spotify 导入入口。
            Section {
                Button {
                    showingImporter = true
                } label: {
                    HStack {
                        Label("Import Audio Files", systemImage: "square.and.arrow.down")
                        Spacer()
                        if isImporting {
                            ProgressView()
                        }
                    }
                    .frame(minHeight: 44)
                }
                .disabled(isImporting)

                NavigationLink {
                    SpotifyImportView()
                } label: {
                    Label("Import from Spotify", systemImage: "music.note.list")
                }
            } header: {
                Text("Import Music")
            } footer: {
                Text("Imported audio files are copied into the app's Downloads folder, which stays visible in the Files app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                NavigationLink {
                    SharedMusicFoldersView { files, index in
                        model.player.playShared(files: files, startAt: index)
                    }
                } label: {
                    Label("Music Folders", systemImage: "folder")
                }
            }

            // 历史：只放入口（保留期与清理由各自历史列表承担）。
            Section("History") {
                NavigationLink {
                    DownloadHistoryView(history: model.downloadHistory)
                } label: {
                    LabeledContent("Download History") {
                        Text(AppStrings.entryCount(model.downloadHistory.entries.count))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    ListeningHistoryView(history: model.listeningHistory)
                } label: {
                    LabeledContent("Listening History") {
                        Text(AppStrings.entryCount(model.listeningHistory.entries.count))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("About") {
                LabeledContent("Version") { Text(Self.appVersion) }
            }
        }
        .navigationTitle("Settings")
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: LocalAudioTypes.all,
            allowsMultipleSelection: true
        ) { result in
            handleImport(result)
        }
        .sheet(isPresented: $showingLogin) {
            LoginView().environmentObject(model)
        }
        .confirmationDialog("Sign out of this account?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                Task { await model.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - 音频导入（从媒体库标题栏无损搬到这里）

    /// 处理系统选取器的结果（成功 / 失败分别如实反馈）。
    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task { await importFiles(urls) }
        case .failure(let error):
            model.alertMessage = "Could not open the file: \(error.localizedDescription)"
        }
    }

    /// 导入音频：复制进曲库目录 → 记元数据 → 重新扫描 → 汇报结果。
    ///
    /// **成功只在文件确实落位后**才提示（导入器内部保证）；
    /// 部分失败时如实说明「导入 N 个，失败 M 个」，不谎报全部成功。
    /// 存储位置与原实现一致（`Documents/Downloads/`），不做任何搬迁。
    private func importFiles(_ urls: [URL]) async {
        isImporting = true
        defer { isImporting = false }
        let toastID = model.beginOperation("Importing \(urls.count) file(s)…")
        let importer = LocalFileImporter(libraryDirectory: model.localLibrary.directory)
        let summary = await importer.importFiles(urls)
        // 导入成功的元数据落盘（曲库浏览 / 搜索立刻可见）。
        for file in summary.imported {
            model.localLibrary.recordImport(file)
        }
        // 新文件要能立刻看到、能播。
        await model.rescanLocalLibrary()
        model.endOperation(
            id: toastID,
            message: summary.summaryText,
            kind: summary.importedCount > 0 ? .success : .failure
        )
    }

    private static let appVersion: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }()
}

/// 系统选取器可选的音频类型（导入入口在设置页）。
enum LocalAudioTypes {
    static let all: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
}
