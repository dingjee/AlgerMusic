import AlgerKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SharedMusicFoldersView: View {
    var inChinese = false
    let play: ([SharedMusicFile], Int) -> Void

    @AppStorage("sharedMusicFolderBookmarks") private var storedFolders = Data()
    @State private var showingPicker = false
    @EnvironmentObject private var toasts: ToastCenter

    private var folders: [SharedMusicFolder] {
        (try? JSONDecoder().decode([SharedMusicFolder].self, from: storedFolders)) ?? []
    }

    var body: some View {
        List {
            Section {
                Button {
                    showingPicker = true
                } label: {
                    Label(text("Add Music Folder", "添加共享文件夹"), systemImage: "folder.badge.plus")
                        .frame(minHeight: 44)
                }
                ForEach(folders) { folder in
                    NavigationLink {
                        SharedMusicFolderDetail(folder: folder, inChinese: inChinese, play: play) { updated in
                            save(folders.map { $0.id == updated.id ? updated : $0 })
                        }
                    } label: {
                        Label(folder.name, systemImage: "folder")
                            .frame(minHeight: 44)
                    }
                    .miniRemoveAction(LocalizedStringKey(text("Unlink", "取消关联"))) {
                        save(folders.filter { $0.id != folder.id })
                    }
                }
            } footer: {
                Text(text("Choose a folder in Files, such as VLC. Songs play from that folder. Unlinking a folder keeps its files.",
                          "在「文件」里选择一个文件夹，例如 VLC。歌曲在原位置播放，取消关联会保留原文件。"))
            }
        }
        .modifier(MiniReadingColumn())
        .navigationTitle(text("Music Folders", "共享文件夹"))
        .sheet(isPresented: $showingPicker) {
            SharedMusicFolderPicker { result in
                showingPicker = false
                switch result {
                case .success(let folder):
                    if let existing = folders.firstIndex(where: { $0.pointsToSameFolder(as: folder) }) {
                        var updated = folders
                        updated[existing] = folder
                        save(updated)
                    } else {
                        save(folders + [folder])
                    }
                case .failure(let error): toasts.show(error, needsAttention: true)
                case .none: break
                }
            }
        }
    }

    private func save(_ folders: [SharedMusicFolder]) {
        do { storedFolders = try JSONEncoder().encode(folders) }
        catch { toasts.show(error, needsAttention: true) }
    }

    private func text(_ english: String, _ chinese: String) -> String {
        inChinese ? chinese : english
    }
}

private struct SharedMusicFolderDetail: View {
    let folder: SharedMusicFolder
    let inChinese: Bool
    let play: ([SharedMusicFile], Int) -> Void
    let update: (SharedMusicFolder) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var model: AppModel
    @State private var snapshot: SharedMusicSnapshot?
    @EnvironmentObject private var toasts: ToastCenter
    @State private var isWorking = false
    @State private var fileToRename: SharedMusicFile?
    @State private var fileToMove: SharedMusicFile?
    @State private var fileToDelete: SharedMusicFile?
    @State private var newName = ""

    var body: some View {
        List {
            if isWorking && snapshot == nil {
                ProgressView()
            } else if let snapshot, snapshot.files.isEmpty {
                Text(text("No supported audio files", "没有支持的音频文件"))
                    .foregroundStyle(.secondary)
            }
            if let snapshot {
                ForEach(Array(snapshot.files.enumerated()), id: \.element.id) { index, file in
                    HStack {
                        Button {
                            play(snapshot.files, index)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(file.title, systemImage: "play.circle")
                                if !file.directory.isEmpty {
                                    Text(file.directory.joined(separator: " / "))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Menu {
                            fileActions(file, canMove: snapshot.directories.count >= 2)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(text("Manage \(file.title)", "管理 \(file.title)"))
                    }
                    .contentShape(Rectangle())
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        deleteAction(file)
                    }
                    .contextMenu {
                        fileActions(file, canMove: snapshot.directories.count >= 2)
                    }
                    .disabled(isWorking)
                }
            }
        }
        .modifier(MiniReadingColumn())
        .navigationTitle(snapshot?.folder.name ?? folder.name)
        .task(id: scenePhase) {
            if scenePhase == .active { await reload() }
        }
        .refreshable { await reload() }
        .alert(text("Rename File", "改名"), isPresented: showing($fileToRename), presenting: fileToRename) { file in
            TextField(text("File name", "文件名"), text: $newName)
            Button(text("Save", "保存")) {
                let name = newName
                change { try file.folder.rename(file, to: name) }
            }
            Button(text("Cancel", "取消"), role: .cancel) {}
        }
        .alert(text("Delete Original File?", "删除原文件？"), isPresented: showing($fileToDelete), presenting: fileToDelete) { file in
            Button(text("Delete Original", "删除原文件"), role: .destructive) {
                change { try file.folder.delete(file) }
            }
            Button(text("Cancel", "取消"), role: .cancel) {}
        } message: { file in
            Text(text("\(file.filename) will be deleted from Files and will disappear in other apps that use it.",
                      "「\(file.filename)」会从「文件」中删除，使用这份文件的其他 App 也会失去它。"))
        }
        .sheet(item: $fileToMove) { file in
            NavigationStack {
                List((snapshot?.directories ?? []).filter { $0 != file.directory }, id: \.self) { directory in
                    Button(directory.isEmpty ? file.folder.name : directory.joined(separator: " / ")) {
                        fileToMove = nil
                        change { try file.folder.move(file, to: directory) }
                    }
                    .frame(minHeight: 44)
                }
                .navigationTitle(text("Move to Folder", "移到文件夹"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(text("Cancel", "取消")) { fileToMove = nil }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func fileActions(_ file: SharedMusicFile, canMove: Bool) -> some View {
        if model.canUseNetwork {
            Button {
                model.artistSelection = ArtistSelection(songID: 0, artists: [], sharedFile: file)
            } label: {
                Label("查看艺人", systemImage: "person.crop.circle")
            }
        }
        Button {
            newName = file.title
            fileToRename = file
        } label: {
            Label(text("Rename", "改名"), systemImage: "pencil")
        }
        Button {
            fileToMove = file
        } label: {
            Label(text("Move", "移动"), systemImage: "folder")
        }
        .disabled(!canMove)
        deleteAction(file)
    }

    private func deleteAction(_ file: SharedMusicFile) -> some View {
        Button(role: .destructive) {
            fileToDelete = file
        } label: {
            Label(text("Delete Original", "删除原文件"), systemImage: "trash")
        }
    }

    @MainActor private func reload() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        await scan()
    }

    @MainActor private func scan() async {
        let source = snapshot?.folder ?? folder
        let task = Task.detached(priority: .userInitiated) { try source.scan() }
        do {
            let refreshed = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            snapshot = refreshed
            if refreshed.folder != source { update(refreshed.folder) }
        } catch is CancellationError {
            // A foreground refresh will restart a scan cancelled in the background.
        } catch {
            snapshot = nil
            toasts.show(text("Check the folder permissions in Files.", "请检查「文件」中的文件夹权限。"),
                        level: .warning, needsAttention: true)
        }
    }

    @MainActor private func change(_ perform: @escaping @Sendable () throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await Task.detached(priority: .userInitiated, operation: perform).value
                model.refreshLocalQueue()
            } catch {
                toasts.show(error, needsAttention: true)
            }
            await scan()
        }
    }

    private func showing<T>(_ binding: Binding<T?>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { if !$0 { binding.wrappedValue = nil } })
    }

    private func text(_ english: String, _ chinese: String) -> String {
        inChinese ? chinese : english
    }
}

private struct SharedMusicFolderPicker: UIViewControllerRepresentable {
    let finish: (Result<SharedMusicFolder, Error>?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: (Result<SharedMusicFolder, Error>?) -> Void

        init(finish: @escaping (Result<SharedMusicFolder, Error>?) -> Void) {
            self.finish = finish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first.map { url in Result { try SharedMusicFolder(selectedURL: url) } })
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
    }
}
