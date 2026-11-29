import AlgerKit
import SwiftUI

/// 动态音源设置（数据式 manifest）：添加、刷新、启停、验证、删除与回退。
///
/// 能力边界（与桥接侧一致，不夸大）：
/// - 音源是 **数据**（generic 单端点 JSON / meting 服务端协议），固定协议
///   请求，绝不远程执行 JS，绝不发送网易云 Cookie 到外部源；
/// - 生产音源必须 HTTPS（仅本机回环允许明文，供自托管/调试）；
/// - “Download” 能力仅表示端点会返回可保存的音频字节，**不代表第三方
///   下载授权**；
/// - **未知来源默认可流播、不可下载**：新增来源的「Allow Downloads」默认
///   关闭，只有用户确认来源允许保存时才声明下载能力；
/// - 播放/下载走 `bestAvailable` 最佳候选时动态音源与内置源并行参与，
///   质量只信可核验探测（声称 bitrate 不作数）。
struct CustomSourcesSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var overview: CustomSourcesOverview?
    @State private var loading = false
    @State private var issue: String?
    @State private var manifestURL = ""
    @State private var showingAdd = false
    /// 每个音源的验证结果（key = 音源 id）。
    @State private var verification: [String: CustomSourceVerification] = [:]

    var body: some View {
        Form {
            Section {
                if let overview {
                    ForEach(overview.sources) { source in
                        sourceRow(source)
                    }
                    .onDelete { offsets in
                        Task { await remove(at: offsets) }
                    }
                } else if loading {
                    ProgressView()
                } else {
                    Text("Custom sources not loaded")
                        .foregroundStyle(.secondary)
                }
                Button {
                    showingAdd = true
                } label: {
                    Label("Add Custom Source", systemImage: "plus.circle")
                }
            } header: {
                Text("Custom Sources")
            } footer: {
                Text(
                    "Sources are data-only HTTPS JSON endpoints (Meting server or a custom single-endpoint protocol). " +
                        "Requests are fixed-protocol: no remote JavaScript, and your NetEase cookies are never sent to external sources. " +
                        "New sources are stream-only until you confirm \"Allow Downloads\". " +
                        "\"Download\" capability only means the endpoint returns savable audio bytes — it does not grant third-party download rights."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            Section("Manifest") {
                TextField("https://example.com/sources.json", text: $manifestURL)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Button {
                    Task { await refreshManifest() }
                } label: {
                    Label("Refresh from Manifest", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(manifestURL.trimmingCharacters(in: .whitespaces).isEmpty)
                Button {
                    Task { await rollback() }
                } label: {
                    Label("Roll Back to Last Working Config", systemImage: "arrow.uturn.backward")
                }
                .disabled(!(overview?.rollbackAvailable ?? false))
            }

            if let issue {
                Section {
                    Text(issue)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let loadIssue = overview?.loadIssue {
                Section("Data Issue") {
                    Text(loadIssue)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Music Sources")
        .sheet(isPresented: $showingAdd) {
            AddCustomSourceSheet { entry in
                showingAdd = false
                Task { await add(entry) }
            }
        }
        .task {
            await reload()
        }
    }

    @ViewBuilder
    private func sourceRow(_ source: CustomSourceEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(source.name.isEmpty ? source.id : source.name)
                Spacer()
                Toggle(
                    "Enabled",
                    isOn: Binding(
                        get: { source.enabled },
                        set: { newValue in
                            Task { await setEnabled(source, enabled: newValue) }
                        }
                    )
                )
                .labelsHidden()
            }
            Text(subtitle(for: source))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let result = verification[source.id] {
                Text(
                    result.ok
                        ? "Verified: \(result.format.isEmpty ? "audio" : result.format) \(result.br / 1000) kbps"
                        : "Verification failed: \(result.detail)"
                )
                .font(.caption)
                .foregroundStyle(result.ok ? Color.secondary : Color.red)
            }
            HStack(spacing: 12) {
                Button {
                    Task { await verify(source) }
                } label: {
                    Text("Verify")
                        .font(.caption)
                }
                .disabled(!source.enabled)
            }
        }
        .padding(.vertical, 2)
    }

    private func subtitle(for source: CustomSourceEntry) -> String {
        var parts: [String] = [source.proto]
        if !source.server.isEmpty { parts.append(source.server) }
        var caps: [String] = []
        if source.capabilities.resolve { caps.append("play") }
        if source.allowsDownload {
            caps.append("download")
        } else {
            // 未显式声明下载能力 → 只能流播。
            caps.append("no download")
        }
        if source.capabilities.search { caps.append("search") }
        parts.append(caps.joined(separator: "/"))
        return parts.joined(separator: " · ")
    }

    private func service() throws -> BridgeService {
        guard let service = model.service else {
            throw NSError(
                domain: "AlgerApp.CustomSources",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Music service is not connected."]
            )
        }
        return service
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            overview = try await service().customSources()
            issue = nil
        } catch {
            issue = describe(error)
        }
    }

    private func add(_ entry: CustomSourceEntry) async {
        do {
            _ = try await service().addCustomSource(entry)
            await reload()
        } catch {
            issue = describe(error)
        }
    }

    private func remove(at offsets: IndexSet) async {
        guard let sources = overview?.sources else { return }
        for index in offsets {
            let id = sources[index].id
            do {
                try await service().removeCustomSource(id: id)
                verification.removeValue(forKey: id)
            } catch {
                issue = describe(error)
            }
        }
        await reload()
    }

    private func setEnabled(_ source: CustomSourceEntry, enabled: Bool) async {
        do {
            try await service().setCustomSourceEnabled(id: source.id, enabled: enabled)
            if let i = overview?.sources.firstIndex(where: { $0.id == source.id }) {
                overview?.sources[i].enabled = enabled
            }
        } catch {
            issue = describe(error)
        }
    }

    private func refreshManifest() async {
        do {
            let count = try await service().refreshCustomSources(url: manifestURL.trimmingCharacters(in: .whitespaces))
            issue = nil
            manifestURL = ""
            await reload()
            _ = count
        } catch {
            issue = describe(error)
        }
    }

    private func rollback() async {
        do {
            _ = try await service().rollbackCustomSources()
            issue = nil
            await reload()
        } catch {
            issue = describe(error)
        }
    }

    private func verify(_ source: CustomSourceEntry) async {
        do {
            let result = try await service().verifyCustomSource(id: source.id)
            verification[source.id] = result
        } catch {
            verification[source.id] = CustomSourceVerification(
                id: source.id,
                ok: false,
                br: 0,
                size: 0,
                format: "",
                detail: describe(error)
            )
        }
    }

    private func describe(_ error: Error) -> String {
        // 与下载/桥接错误描述同口径：直接呈现桥接错误消息。
        let bridge = error as NSError
        if bridge.domain == "AlgerApp.CustomSources" {
            return bridge.localizedDescription
        }
        let text = String(describing: error)
        // 桥接错误行形如 { code = Business; message = ... }（NSError userInfo）。
        if let range = text.range(of: "message = \"") {
            let tail = text[range.upperBound...]
            if let end = tail.range(of: "\"") {
                return String(tail[..<end.lowerBound])
            }
        }
        return text
    }
}

/// 添加动态音源表单：Meting 服务端或 generic 单端点协议。
private struct AddCustomSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var proto: Proto = .meting
    @State private var id = ""
    @State private var name = ""
    @State private var baseUrl = ""
    @State private var server = "netease"
    @State private var responseUrlPath = "data.url"
    @State private var enableSearch = false
    /// 「允许下载」：**默认关闭**（未知来源默认可流播、不可下载）。
    @State private var allowDownloads = false
    let onSave: (CustomSourceEntry) -> Void

    enum Proto: String, CaseIterable, Identifiable {
        case meting = "meting"
        case generic = "generic"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .meting: return "Meting API Server"
            case .generic: return "Custom JSON Endpoint"
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Protocol", selection: $proto) {
                    ForEach(Proto.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                TextField("Source ID (letters, digits, -, _)", text: $id)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                TextField("Name", text: $name)
                TextField("Base URL (https required)", text: $baseUrl)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                if proto == .meting {
                    TextField("Server (e.g. netease)", text: $server)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Toggle("Allow Search", isOn: $enableSearch)
                } else {
                    TextField("Response URL path (e.g. data.url)", text: $responseUrlPath)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                Section {
                    Toggle("Allow Downloads", isOn: $allowDownloads)
                    Text(
                        "Off by default: a source you have not confirmed is stream-only. Turn this on only if the provider allows you to save the audio you receive."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                } header: {
                    Text("Downloads")
                }

                Section {
                    Text(
                        "Self-hosted endpoints only. Plain http is accepted for localhost (127.0.0.1) during setup; production sources must be https. URLs with embedded credentials are rejected."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Add Source")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(
                            CustomSourceEntry(
                                id: id.trimmingCharacters(in: .whitespaces),
                                name: name.trimmingCharacters(in: .whitespaces),
                                proto: proto.rawValue,
                                baseUrl: baseUrl.trimmingCharacters(in: .whitespaces),
                                server: server.trimmingCharacters(in: .whitespaces),
                                responseUrlPath: proto == .generic
                                    ? responseUrlPath.trimmingCharacters(in: .whitespaces)
                                    : "",
                                capabilities: CustomSourceCapabilities(
                                    search: proto == .meting && enableSearch,
                                    resolve: true,
                                    // 只有用户确认允许保存时才声明下载能力。
                                    download: allowDownloads
                                )
                            )
                        )
                    }
                    .disabled(!isValid)
                }
            }
        }
    }

    private var isValid: Bool {
        !id.trimmingCharacters(in: .whitespaces).isEmpty
            && !baseUrl.trimmingCharacters(in: .whitespaces).isEmpty
            && (proto == .meting || !responseUrlPath.trimmingCharacters(in: .whitespaces).isEmpty)
    }
}
