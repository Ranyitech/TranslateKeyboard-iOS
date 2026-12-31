import SwiftUI

/// 容器 App 主界面：启用引导 + 设置入口。
/// 键盘扩展本身没有独立 UI 入口，所有配置都在这里完成，
/// 通过 App Group 与扩展共享（见 Shared/KeyboardSettings.swift）。
struct ContentView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("启用键盘") {
                    GuideStepView(number: 1, title: "打开系统设置",
                                  detail: "设置 → 通用 → 键盘 → 键盘 → 添加新键盘，选择「TranslateKeyboard」。")
                    GuideStepView(number: 2, title: "切换到本键盘",
                                  detail: "在任意输入框长按地球键，选择 TranslateKeyboard。")
                    GuideStepView(number: 3, title: "开启完全访问（仅翻译需要）",
                                  detail: "设置 → 通用 → 键盘 → 键盘 → TranslateKeyboard → 打开「允许完全访问」。不开也能正常打字，但实时翻译无法联网。")
                    GuideStepView(number: 4, title: "填入 Gateway Key 并开启翻译",
                                  detail: "在本 App 的「翻译设置」里填入你的网关 API key，打开翻译开关。")
                }

                Section {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Label("翻译设置", systemImage: "globe")
                    }
                }

                Section("说明") {
                    Text("九宫格拼音与 QWERTY 英文均可离线使用。实时翻译开启后，你确认的中文句子会发送到你配置的网关调用 \(KeyboardSettings.defaultModel) 翻译；网关侧即译即弃，不落盘存储原文。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("TranslateKeyboard")
        }
    }
}

private struct GuideStepView: View {
    let number: Int
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.headline)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor.opacity(0.15)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 翻译设置页。所有字段直接读写 KeyboardSettings（App Group），扩展即时生效。
struct SettingsView: View {
    private let settings = KeyboardSettings.shared

    @State private var targetLanguage: TargetLanguage
    @State private var tone: TranslationTone
    @State private var translationEnabled: Bool
    @State private var hapticsEnabled: Bool
    @State private var gatewayKey: String
    @State private var baseURL: String
    @State private var model: String

    init() {
        let s = KeyboardSettings.shared
        _targetLanguage = State(initialValue: s.targetLanguage)
        _tone = State(initialValue: s.tone)
        _translationEnabled = State(initialValue: s.translationEnabled)
        _hapticsEnabled = State(initialValue: s.hapticsEnabled)
        _gatewayKey = State(initialValue: s.gatewayKey)
        _baseURL = State(initialValue: s.baseURL)
        _model = State(initialValue: s.model)
    }

    var body: some View {
        Form {
            Section("实时翻译") {
                Toggle("启用实时翻译", isOn: $translationEnabled)
                Picker("目标语言", selection: $targetLanguage) {
                    ForEach(TargetLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                Picker("语气", selection: $tone) {
                    ForEach(TranslationTone.allCases) { tone in
                        Text(tone.displayName).tag(tone)
                    }
                }
            }

            Section("键盘") {
                // v13 手感包：与扩展共享 tk.hapticsEnabled（默认开），
                // 扩展在 viewWillAppear 时读，改完切回键盘即生效。
                Toggle("按键震动反馈", isOn: $hapticsEnabled)
            }

            Section {
                // 原型阶段：key 存 App Group UserDefaults（KeyboardSettings 里已注释），
                // 生产应换 Keychain 分组存储。
                SecureField("Gateway API Key", text: $gatewayKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("网关地址", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Picker("模型", selection: $model) {
                    ForEach(KeyboardSettings.availableModels, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
            } header: {
                Text("网关")
            } footer: {
                Text("默认网关 \(KeyboardSettings.defaultBaseURL)。默认模型 gemini-2.5-flash-lite（实测最快），可切换 gpt-oss-120b。Key 只保存在本机，不会上传到任何第三方。")
            }
        }
        .navigationTitle("翻译设置")
        .onChange(of: targetLanguage) { _, new in settings.targetLanguage = new }
        .onChange(of: tone) { _, new in settings.tone = new }
        .onChange(of: translationEnabled) { _, new in settings.translationEnabled = new }
        .onChange(of: hapticsEnabled) { _, new in settings.hapticsEnabled = new }
        .onChange(of: gatewayKey) { _, new in settings.gatewayKey = new }
        .onChange(of: baseURL) { _, new in settings.baseURL = new }
        .onChange(of: model) { _, new in settings.model = new }
    }
}

#Preview {
    ContentView()
}
