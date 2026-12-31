import Foundation

/// 翻译目标语言。rawValue 用 ISO 639-1 代码，同时用于给 LLM 的提示词。
enum TargetLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case spanish = "es"
    case french = "fr"
    case german = "de"

    var id: String { rawValue }

    /// 设置页显示名
    var displayName: String {
        switch self {
        case .english: return "英语"
        case .japanese: return "日语"
        case .korean: return "韩语"
        case .spanish: return "西班牙语"
        case .french: return "法语"
        case .german: return "德语"
        }
    }

    /// 写进 LLM system prompt 的英文语言名
    var promptName: String {
        switch self {
        case .english: return "English"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .german: return "German"
        }
    }

    /// v13 键盘译文行语言标签用的单字短名（「→ 英」）
    var shortName: String {
        switch self {
        case .english: return "英"
        case .japanese: return "日"
        case .korean: return "韩"
        case .spanish: return "西"
        case .french: return "法"
        case .german: return "德"
        }
    }

    /// v19：写进 system prompt 的格式示例（A 直译 / B 口语），
    /// 必须是该目标语言本身的一对句子。v17 的示例写死英文
    /// （A: Thank you very much for your help. / B: Thanks a lot
    /// for your help!），实测证明它会把 A 行锚定成英文：目标
    /// 日/韩时返回「A 英文 + B 目标语」，而主译文取 A 行，于是
    /// 选什么语言都像在译英语。示例随目标语言本地化后 A/B
    /// 两行都回目标语（同口径回归验证）。
    var examplePair: (a: String, b: String) {
        switch self {
        case .english:
            return ("Thank you very much for your help.",
                    "Thanks a lot for your help!")
        case .japanese:
            return ("ご協力いただき、誠にありがとうございます。",
                    "手伝ってくれてありがとう！")
        case .korean:
            return ("도와주셔서 진심으로 감사합니다.",
                    "도와줘서 정말 고마워!")
        case .spanish:
            return ("Muchas gracias por su ayuda.",
                    "¡Muchas gracias por la ayuda!")
        case .french:
            return ("Merci beaucoup pour votre aide.",
                    "Merci beaucoup pour ton aide !")
        case .german:
            return ("Vielen Dank für Ihre Hilfe.",
                    "Danke für deine Hilfe!")
        }
    }
}

/// 翻译语气
enum TranslationTone: String, CaseIterable, Identifiable {
    case casual
    case formal

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .casual: return "日常"
        case .formal: return "正式"
        }
    }

    /// 写进 system prompt 的语气要求
    var promptInstruction: String {
        switch self {
        case .casual: return "Use a natural, casual, everyday tone."
        case .formal: return "Use a polite, formal tone suitable for business communication."
        }
    }
}

/// 容器 App 与键盘扩展共享的设置存储。
///
/// 通过 App Group 的 UserDefaults 共享，两边读写同一份。
/// 注意：原型阶段 gateway API key 也存放在这里方便调试；
/// 生产环境应改存 Keychain（kSecClassGenericPassword + access group 分组），
/// 不要长期放在 UserDefaults 里。
final class KeyboardSettings {

    static let appGroupID = "group.com.example.translatekeyboard"
    static let shared = KeyboardSettings()

    /// 默认网关与模型。网关是任意 OpenAI 兼容端点，客户端不感知 provider。
    /// 默认模型 gemini-2.5-flash-lite（多组配置实测 TTFT 最快、无推理开销）；
    /// gpt-oss-120b 保留为设置页可切换项（请求已加 reasoning_effort=low）。
    // TODO: Point this at your own OpenAI-compatible gateway endpoint,
    // or override it per-install in the container app's settings screen.
    static let defaultBaseURL = "https://your-gateway.example.com/v1"
    static let defaultModel = "gemini-2.5-flash-lite"
    static let availableModels = ["gemini-2.5-flash-lite", "gpt-oss-120b"]

    private enum Key {
        static let targetLanguage = "tk.targetLanguage"
        static let tone = "tk.tone"
        static let translationEnabled = "tk.translationEnabled"
        static let gatewayKey = "tk.gatewayKey"
        static let baseURL = "tk.baseURL"
        static let model = "tk.model"
        static let userWordFreq = "tk.userWordFreq"
        static let userPairFreq = "tk.userPairFreq"
        static let hapticsEnabled = "tk.hapticsEnabled"
    }

    let defaults: UserDefaults

    init() {
        // App Group 不可用时（例如未配签名）退回 standard，避免崩溃。
        self.defaults = UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    var targetLanguage: TargetLanguage {
        get {
            guard let raw = defaults.string(forKey: Key.targetLanguage),
                  let value = TargetLanguage(rawValue: raw) else { return .english }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: Key.targetLanguage) }
    }

    var tone: TranslationTone {
        get {
            guard let raw = defaults.string(forKey: Key.tone),
                  let value = TranslationTone(rawValue: raw) else { return .casual }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: Key.tone) }
    }

    /// 翻译总开关。默认关闭：涉及联网发送输入内容，必须由用户主动开启。
    var translationEnabled: Bool {
        get { defaults.bool(forKey: Key.translationEnabled) }
        set { defaults.set(newValue, forKey: Key.translationEnabled) }
    }

    /// Gateway API key。绝不硬编码、绝不写进代码仓库，只能由用户在设置页填入。
    /// 原型存 App Group UserDefaults；生产应换 Keychain 分组（见类注释）。
    var gatewayKey: String {
        get { defaults.string(forKey: Key.gatewayKey) ?? "" }
        set { defaults.set(newValue, forKey: Key.gatewayKey) }
    }

    var baseURL: String {
        get {
            let value = defaults.string(forKey: Key.baseURL) ?? ""
            return value.isEmpty ? Self.defaultBaseURL : value
        }
        set { defaults.set(newValue, forKey: Key.baseURL) }
    }

    var model: String {
        get {
            let value = defaults.string(forKey: Key.model) ?? ""
            return value.isEmpty ? Self.defaultModel : value
        }
        set { defaults.set(newValue, forKey: Key.model) }
    }

    /// 按键震动反馈开关（v13 手感包）。默认开启：UserDefaults 里
    /// 没有这个 key 时 bool(forKey:) 会给 false，所以用 object 判空
    /// 实现「未设置 = true」。容器 App 设置页与键盘扩展读写同一值。
    var hapticsEnabled: Bool {
        get {
            guard let value = defaults.object(forKey: Key.hapticsEnabled) as? Bool else { return true }
            return value
        }
        set { defaults.set(newValue, forKey: Key.hapticsEnabled) }
    }

    /// 用户选词频次（词 -> 次数），拼音引擎用它给候选提权。
    var userWordFreq: [String: Int] {
        get { defaults.dictionary(forKey: Key.userWordFreq) as? [String: Int] ?? [:] }
        set { defaults.set(newValue, forKey: Key.userWordFreq) }
    }

    func recordWordSelection(_ word: String) {
        guard !word.isEmpty else { return }
        var freq = userWordFreq
        freq[word, default: 0] += 1
        userWordFreq = freq
    }

    /// 用户组合频次（前词 -> 后词 -> 次数），v9 个人 bigram 覆盖层用：
    /// 用户连续上屏 A->B 时引擎记一笔，联想与 DP 转移分据此把用户
    /// 自己的搭配排到静态 bigram 之前。与 userWordFreq 同存 App Group
    /// UserDefaults（本类 init 即 suiteName: appGroupID），键盘扩展与
    /// 容器 App 读写同一份，重启键盘不丢。单对计数封顶 1000 防爆
    /// （bonus 公式里的生效上限另为 100，见 LightPinyinEngine）。
    var userPairFreq: [String: [String: Int]] {
        get { defaults.dictionary(forKey: Key.userPairFreq) as? [String: [String: Int]] ?? [:] }
        set { defaults.set(newValue, forKey: Key.userPairFreq) }
    }

    func recordPairSelection(prev: String, word: String) {
        guard !prev.isEmpty, !word.isEmpty, prev != word else { return }
        var all = userPairFreq
        var pairs = all[prev] ?? [:]
        pairs[word] = min((pairs[word] ?? 0) + 1, 1000)
        all[prev] = pairs
        userPairFreq = all
    }
}
