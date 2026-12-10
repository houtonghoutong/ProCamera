import SwiftUI

// MARK: - Test state

enum APITestState {
    case idle
    case testing
    case success(ms: Int)
    case failure(msg: String)

    var buttonLabel: String {
        if case .testing = self { return "测试中…" }
        return "测试 API 连接"
    }
    var isTesting: Bool {
        if case .testing = self { return true }
        return false
    }
}

// MARK: - SettingsView

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var camera: CameraManager
    @Binding var isLevelEnabled: Bool

    @State private var baseURL   = APIConfig.baseURL
    @State private var apiKey    = APIConfig.apiKey
    @State private var modelName = APIConfig.modelName
    @State private var useMock   = APIConfig.useMock
    @State private var saved     = false
    @State private var testState: APITestState = .idle
    @State private var confirmClearMemory = false

    @AppStorage(AestheticProfile.portraitKey) private var portraitPreference = AestheticProfile.defaultPortrait
    @AppStorage(AestheticProfile.landscapeKey) private var landscapePreference = AestheticProfile.defaultLandscape
    @AppStorage(AestheticProfile.foodKey) private var foodPreference = AestheticProfile.defaultFood
    @ObservedObject private var memory = RetouchMemoryStore.shared

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("多模态 API 配置")) {
                    TextField("API Base URL", text: $baseURL)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    // Real-time ATS / protocol warning — shown as soon as user types
                    if let warn = URLBuilder.atsWarning(for: baseURL) {
                        Label(warn, systemImage: "exclamationmark.shield")
                            .font(.caption)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SecureField("API Key（保存至 Keychain）", text: $apiKey)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    TextField("Model Name", text: $modelName)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                }

                Section(header: Text("API 连接测试")) {
                    if useMock {
                        Label("当前已开启本地 Mock 模式，测试将跳过真实网络。请先关闭 Mock 再测试。",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }

                    Button(action: runConnectionTest) {
                        HStack {
                            if testState.isTesting {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                            }
                            Text(testState.buttonLabel)
                        }
                    }
                    .disabled(testState.isTesting)

                    switch testState {
                    case .success(let ms):
                        Label("✅ 连接成功（耗时 \(ms) ms）", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green).font(.caption)
                    case .failure(let msg):
                        Text("❌ \(msg)")
                            .foregroundColor(.red).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    default:
                        EmptyView()
                    }
                }

                Section(header: Text("调试")) {
                    Toggle("使用本地 Mock 模式（无需 Key）", isOn: $useMock)
                }

                Section(header: Text("拍摄格式")) {
                    Toggle("开启 Apple ProRAW", isOn: $camera.useProRAW)
                    if let warning = camera.proRAWUnsupportedWarning {
                        Text(warning).font(.caption).foregroundColor(.orange)
                    }
                }

                Section(header: Text("取景辅助")) {
                    Toggle("水平仪", isOn: $isLevelEnabled)
                }

                Section {
                    preferenceEditor(title: "人像审美偏好", text: $portraitPreference,
                                     defaultText: AestheticProfile.defaultPortrait)
                    preferenceEditor(title: "风景/静物审美偏好", text: $landscapePreference,
                                     defaultText: AestheticProfile.defaultLandscape)
                    preferenceEditor(title: "美食审美偏好", text: $foodPreference,
                                     defaultText: AestheticProfile.defaultFood)
                } header: {
                    Text("分场景审美档案")
                } footer: {
                    Text("用大白话描述你喜欢的成片效果。「AI 智能调参」会按照片的场景模式带上对应偏好，三种场景的偏好和修图记忆互相隔离。修改后自动保存。")
                }

                Section {
                    LabeledContent("已记录") {
                        Text("\(memory.records.count) / \(RetouchMemoryStore.capacity) 条")
                            .monospacedDigit()
                    }
                    if !memory.records.isEmpty {
                        LabeledContent("人像 / 风景 / 美食") {
                            Text("\(memory.count(for: .portrait)) / \(memory.count(for: .landscape)) / \(memory.count(for: .food))")
                                .monospacedDigit()
                        }
                    }
                    Button("清空修图记忆", role: .destructive) { confirmClearMemory = true }
                        .disabled(memory.records.isEmpty)
                } header: {
                    Text("修图记忆")
                } footer: {
                    Text("每次点精修页的「保存」都会在本机记下这张成片的参数（最多 30 条）。AI 调参时会参考同场景最近 3 条，只作为审美倾向，不会照搬。")
                }

                Section {
                    Button(action: saveConfig) {
                        Label("保存", systemImage: "checkmark.circle")
                    }
                    if saved {
                        Text("✅ 已保存").foregroundColor(.green)
                    }
                }
            }
            .navigationTitle("设置")
            // 以前只有点「保存」才会写入，点「完成」或下滑关闭会把刚填的 Key 丢掉。现在关闭时自动保存。
            .onDisappear(perform: persistConfig)
            .onChange(of: useMock) { _, value in APIConfig.useMock = value }
            .confirmationDialog("清空全部修图记忆？", isPresented: $confirmClearMemory, titleVisibility: .visible) {
                Button("清空 \(memory.records.count) 条记忆", role: .destructive) { memory.clear() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("清空后 AI 调参将不再参考你以往保存的成片参数，审美偏好文本不受影响。此操作无法撤销。")
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    // MARK: - Aesthetic profile editor

    private func preferenceEditor(title: String, text: Binding<String>, defaultText: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                if text.wrappedValue != defaultText {
                    Button("恢复示例") { text.wrappedValue = defaultText }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
            TextField(defaultText, text: text, axis: .vertical)
                .lineLimit(3...6)
                .font(.callout)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Save

    private func persistConfig() {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if APIConfig.baseURL != trimmedURL { APIConfig.baseURL = trimmedURL }
        if APIConfig.modelName != trimmedModel { APIConfig.modelName = trimmedModel }
        if APIConfig.apiKey != trimmedKey { APIConfig.apiKey = trimmedKey }
        APIConfig.useMock = useMock
    }

    private func saveConfig() {
        persistConfig()
        saved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { saved = false }
    }

    // MARK: - Connection test

    private func runConnectionTest() {
        persistConfig()
        testState = .testing
        Task {
            let start = Date()
            // APIConnectivityTest.run now throws PlacementAPIError — same type used everywhere
            let result = await APIConnectivityTest.run(
                baseURL: APIConfig.baseURL, apiKey: APIConfig.apiKey, modelName: APIConfig.modelName, useMock: useMock)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            switch result {
            case .success:
                testState = .success(ms: ms)
            case .failure(let err):
                // PlacementAPIError.localizedDescription already formats the message correctly
                testState = .failure(msg: err.localizedDescription)
            }
        }
    }
}

// MARK: - Lightweight connectivity tester
// Uses PlacementAPIError (shared with PlacementAPIClient) so HTTP status-code
// mappings live in exactly one place: URLBuilder.httpErrorSuffix(_:).

enum APIConnectivityTest {
    static func run(baseURL: String, apiKey: String,
                    modelName: String, useMock: Bool) async -> Result<Void, PlacementAPIError> {
        if useMock {
            try? await Task.sleep(nanoseconds: 200_000_000)
            return .success(())
        }
        guard !apiKey.isEmpty else {
            return .failure(.networkError("未填写 API Key"))
        }

        let url = URLBuilder.chatCompletionsURL(base: baseURL)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 15

        let body: [String: Any] = [
            "model": modelName, "max_tokens": 10,
            "enable_thinking": false,
            "messages": [["role": "user", "content": "hi"]]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure(.networkError("请求构建失败"))
        }
        req.httpBody = bodyData

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.networkError("非 HTTP 响应"))
            }
            if (200..<300).contains(http.statusCode) { return .success(()) }
            let snippet = String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? ""
            // .httpError formats via URLBuilder.httpErrorSuffix — single source of truth
            return .failure(.httpError(http.statusCode, snippet))
        } catch let e as URLError {
            return .failure(.networkError(URLBuilder.networkErrorMessage(from: e)))
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }
    }
}
