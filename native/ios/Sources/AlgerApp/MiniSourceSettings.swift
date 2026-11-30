import AlgerKit
import SwiftUI

struct MiniSourceSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var custom: [CustomSourceEntry] = []
    @State private var busy = false
    @State private var adding = false

    var body: some View {
        Form {
            Section("内置音源") {
                ForEach(AppModel.builtInSources) { source in
                    Toggle(source.name, isOn: Binding(
                        get: { model.sourceEnabled(source) },
                        set: { model.setSource(source, enabled: $0) }
                    ))
                }
            }
            Section("自定义音源") {
                ForEach(custom) { source in
                    Toggle(source.name, isOn: Binding(
                        get: { custom.first(where: { $0.id == source.id })?.enabled ?? source.enabled },
                        set: { enabled in Task { await update { try await $0.setCustomSourceEnabled(id: source.id, enabled: enabled) } } }
                    ))
                }
                .onDelete { offsets in
                    let ids = offsets.map { custom[$0].id }
                    Task {
                        await update { service in
                            for id in ids { try await service.removeCustomSource(id: id) }
                        }
                    }
                }
                Button { adding = true } label: {
                    Label("添加音源", systemImage: "plus.circle")
                }
                .disabled(model.wifiService == nil || busy)
            }
            .disabled(busy)
        }
        .navigationTitle("音源")
        .navigationBarTitleDisplayMode(.inline)
        .task { await update { _ in } }
        .sheet(isPresented: $adding) {
            AddMiniSource { source in
                guard let service = model.wifiService else { throw URLError(.notConnectedToInternet) }
                try await service.addCustomSource(source)
                await update { _ in }
            }
        }
    }

    private func update(_ operation: (BridgeService) async throws -> Void) async {
        guard !busy, let service = model.wifiService else { return }
        busy = true
        defer { busy = false }
        do {
            try await operation(service)
            let overview = try await service.customSources()
            guard model.wifiService === service else { return }
            custom = overview.sources
            if let issue = overview.loadIssue { model.toasts.show(issue, level: .warning, needsAttention: true) }
        } catch { model.toasts.show(error) }
    }
}

private struct AddMiniSource: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var toasts: ToastCenter
    @State private var name = ""
    @State private var url = ""
    @State private var proto = "meting"
    @State private var server = "netease"
    @State private var idParameter = "id"
    @State private var responsePath = "url"
    @State private var allowDownload = false
    @State private var saving = false
    let save: (CustomSourceEntry) async throws -> Void

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $name)
                TextField("HTTPS 音源地址", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("协议", selection: $proto) {
                    Text("Meting").tag("meting")
                    Text("JSON 接口").tag("generic")
                }
                if proto == "meting" {
                    TextField("服务端（如 netease）", text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    TextField("曲目 ID 参数（如 id）", text: $idParameter)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("音频地址字段（如 data.url）", text: $responsePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Toggle("允许用于下载", isOn: $allowDownload)
                }
            .navigationTitle("添加音源")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(saving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await add() } }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || (proto == "generic" && (idParameter.isEmpty || responsePath.isEmpty)))
                }
            }
        }
        .topToast()
    }

    private func add() async {
        saving = true
        defer { saving = false }
        let source = CustomSourceEntry(
            id: UUID().uuidString.lowercased(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            proto: proto,
            baseUrl: url.trimmingCharacters(in: .whitespacesAndNewlines),
            server: proto == "meting" ? server.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            params: proto == "generic" ? [idParameter.trimmingCharacters(in: .whitespacesAndNewlines): "{songId}"] : [:],
            responseUrlPath: proto == "generic" ? responsePath.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            capabilities: CustomSourceCapabilities(download: allowDownload)
        )
        do {
            try await save(source)
            toasts.dismissOnFocusLoss()
            dismiss()
        } catch { toasts.show(error, needsAttention: true) }
    }
}
