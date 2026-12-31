import Foundation
import os

enum TranslatorError: LocalizedError {
    case missingKey
    case badStatus(Int)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .missingKey: return "未配置 gateway key"
        case .badStatus(let code): return "网关返回 HTTP \(code)"
        case .emptyResponse: return "网关无返回"
        }
    }
}

/// v18 错误分类：决定一次失败能不能重试、按哪档退避。
/// - cancelled：任务被取消（新输入/关开关/句末都会走到这里），
///   不是错误——静默退出，绝不重试、绝不落失败态。
/// - rateLimited：HTTP 429，只许按长退避重试一次。
/// - retryableNetwork：瞬时网络类（TLS -1200 段、超时、连接
///   中断、连不上、DNS、无网络）与 HTTP 5xx，网关/链路抖动，
///   换新连接重试有意义。
/// - notRetryable：其余 4xx（key 无效、模型不存在等）、缺 key、
///   空返回（模型/内容类）——重试只会再错一次，直接走兜底。
enum FailureClass: Equatable {
    case cancelled
    case rateLimited
    case retryableNetwork
    case notRetryable
}

/// v18 重试状态机（纯逻辑、无副作用，Mac 侧脚手架可单测）：
/// - 无正文的网络失败：退避 0.5s / 1.2s，最多重试 2 次，
///   耗尽 -> 非流式兜底；
/// - 已收到部分正文后失败：只许再整单重试 1 次（退避 0.8s），
///   再失败 -> 定格部分结果（freezePartial）；
/// - 429：长退避 2.5s 只重试 1 次，耗尽 -> 非流式兜底；
/// - 不可重试的失败：直接非流式兜底（兜底也失败才算最终失败）。
struct RetryPlanner {
    private(set) var networkRetriesUsed = 0
    private(set) var partialRetryUsed = false
    private(set) var rateLimitRetryUsed = false

    enum Decision: Equatable {
        case retry(delay: TimeInterval)
        case freezePartial
        case fallback
    }

    static let backoffSteps: [TimeInterval] = [0.5, 1.2]
    static let partialRetryDelay: TimeInterval = 0.8
    static let rateLimitDelay: TimeInterval = 2.5

    mutating func decide(failureClass: FailureClass, hasPartial: Bool) -> Decision {
        switch failureClass {
        case .cancelled, .notRetryable:
            return .fallback
        case .rateLimited:
            if rateLimitRetryUsed { return .fallback }
            rateLimitRetryUsed = true
            return .retry(delay: Self.rateLimitDelay)
        case .retryableNetwork:
            if hasPartial {
                if partialRetryUsed { return .freezePartial }
                partialRetryUsed = true
                return .retry(delay: Self.partialRetryDelay)
            }
            if networkRetriesUsed < Self.backoffSteps.count {
                let delay = Self.backoffSteps[networkRetriesUsed]
                networkRetriesUsed += 1
                return .retry(delay: delay)
            }
            return .fallback
        }
    }
}

/// LLM 实时翻译客户端，走一个 OpenAI 兼容网关：
/// POST {base}/chat/completions，model 在设置里选（默认 gemini-2.5-flash-lite，
/// 可切换 gpt-oss-120b），stream = true。
///
/// - 客户端不感知 provider，也不要在客户端写任何 provider 逻辑；
///   路由（哪个模型走哪个端点）全部是网关侧的事。
/// - API key 绝不硬编码：每次请求从 KeyboardSettings（App Group）读取。
/// - 防抖 400ms 与「新请求取消旧请求」在 scheduleTranslation 里实现，
///   调用方（键盘 VC）只管在文本变化时调用它。
/// - 最近 50 条结果做 LRU 缓存，相同句子不重复请求。
/// - v13 双向：待译文本拉丁字母占多数时自动译成简体中文，否则译成
///   设置里的目标语言（判定口径见 isLatinDominant）。
/// - v13 双候选：一次请求让模型返回两个版本（A 直译准确、
///   B 口语自然），流式解析拆成主/副两条；模型不按格式返回时
///   整体回退为单译文（副为空）。
/// - v17 契约与解析根治：v13 的 [[A]]/[[B]] 契约被真机击穿——
///   gemini-2.5-flash-lite 在标记段内又回显了提示词里的占位描述
///   （`<version A: accurate and faithful>` 整行），旧解析只切标记、
///   不剥段内标签，标签垃圾被当正文显示并上屏。v17 双管齐下：
///   (1) 输出契约换成行首前缀「A: / B: 」两行（模型最容易遵守，
///   提示词里不再出现任何尖括号占位符，免得被原样回显）；
///   (2) 解析器改成多格式兜底（新契约 + [[A]]/[[B]] +
///   <version A…> 回显标签 + Version A:/版本A 变体全认），
///   每段再过清洗层剥一切标签残留；上屏路径另有
///   sanitizeForCommit 最后一道清洗，剥完为空则不上屏。
/// - v18 调用健壮化 + 全程静默：真机偶发 TLS 错误（-1200）被旧
///   代码把系统英文原文直显到译文行。v18 起：(1) 瞬时错误按
///   FailureClass 分类自动重试（见 RetryPlanner），每次尝试新建
///   ephemeral session 甩掉坏的连接复用；(2) 流式最终失败再用
///   非流式请求兜底一次；(3) 彻底失败先回查缓存，命中当成功
///   返回；(4) 失败在 UI 上完全静默——没有任何错误文案通道，
///   scheduleTranslation 只回调 onFailure（无参数），由 VC 恢复
///   同文本上次成功译文或回中性占位；原始错误只进 os_log。
///   取消语义穿透整个重试循环（退避走 Task.sleep、每轮查
///   isCancelled），新输入/关开关/句末都能立刻停掉待重试请求。
/// - v19 目标语言不生效根因：设置链路（写入/读取/prompt 插值/
///   缓存键）全程无误，病灶在 v17 提示词里写死的英文格式示例
///   ——实测目标日/韩时 flash-lite 与 gpt-oss-120b 都返回
///   「A 英文 + B 目标语」，主译文取 A 行，于是选什么语言都
///   显示英语。修法：示例按目标语言本地化
///   （TargetLanguage.examplePair，简中方向另有中文示例），
///   回归验证 A/B 两行均为目标语；缓存键另补模型名、
///   契约代次 dual3 -> dual4。
final class GatewayTranslator {

    /// 一次翻译的结果：主译文 + 可选副译文（口语版）。
    /// isIncomplete（v18）：流式收到部分正文后反复失败、定格的
    /// 部分结果——照常显示，但不写入缓存（残缺版不许被下次
    /// 命中），日志里留痕。
    struct TranslationResult {
        var primary: String
        var secondary: String?
        var isIncomplete: Bool = false
    }

    /// 原始错误只进日志，绝不进 UI（v18 静默口径）。日志只记
    /// 错误域/码、分类与尝试序号，不记译文原文。
    private static let log = Logger(subsystem: "com.example.translatekeyboard",
                                    category: "GatewayTranslator")

    private let settings: KeyboardSettings
    private var inFlight: Task<Void, Never>?

    // LRU 缓存（值是双版本结果整体，v13 起）
    private var cache: [String: TranslationResult] = [:]
    private var cacheOrder: [String] = []
    private let cacheLimit = 50
    private let cacheLock = NSLock()

    init(settings: KeyboardSettings = .shared) {
        self.settings = settings
    }

    /// v18 错误分类器（纯函数，Mac 侧脚手架单测覆盖）：
    /// - NSURLError -1200 段（SecureConnectionFailed -1200 至
    ///   ClientCertificateRequired -1206）整段归可重试：真机偶发
    ///   的 TLS 失败多为链路抖动/连接复用坏死，换新 session 重试
    ///   能过；证书真有问题时重试两次也就落到静默失败，代价小。
    /// - -1003 CannotFindHost 与 -1006 同属 DNS 瞬时失败，一并
    ///   可重试；-1009 NotConnectedToInternet 是网络瞬断，配合
    ///   waitsForConnectivity 等连通恢复。
    /// - HTTP 5xx 是网关侧瞬时故障，归可重试；429 单独一档。
    static func classify(_ error: Error) -> FailureClass {
        if error is CancellationError { return .cancelled }
        if let translatorError = error as? TranslatorError {
            switch translatorError {
            case .badStatus(let code):
                if code == 429 { return .rateLimited }
                if (500...599).contains(code) { return .retryableNetwork }
                return .notRetryable
            case .missingKey, .emptyResponse:
                return .notRetryable
            }
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return .notRetryable }
        if nsError.code == NSURLErrorCancelled { return .cancelled }
        if (-1206 ... -1200).contains(nsError.code) { return .retryableNetwork }
        switch nsError.code {
        case NSURLErrorTimedOut, NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
             NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet:
            return .retryableNetwork
        default:
            return .notRetryable
        }
    }

    // MARK: - 对外入口（带防抖 + 取消）

    /// v13 双向判定口径：统计待译文本里的汉字（U+3400–U+4DBF、
    /// U+4E00–U+9FFF）与拉丁字母（A–Z、a–z）个数，标点/数字/空格
    /// 一律忽略；拉丁严格多于汉字才算拉丁主导。混合短文本同理按
    /// 多数决；两者相等（含都为 0）时不算拉丁主导，走设置的目标
    /// 语言（即默认按中文原文处理）。
    static func isLatinDominant(_ text: String) -> Bool {
        var han = 0
        var latin = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF: han += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        return latin > han
    }

    /// 本次送译的实际目标：拉丁主导 -> 简体中文；否则用设置的目标语言。
    /// exampleA/exampleB 是写进 prompt 的格式示例，必须与目标
    /// 语言同语种（v19 根因：写死英文示例会把 A 行锚成英文）。
    private func resolvedTarget(for text: String)
        -> (code: String, promptName: String, exampleA: String, exampleB: String) {
        if Self.isLatinDominant(text) {
            return ("zh-Hans", "Simplified Chinese",
                    "非常感谢您的帮助。", "太感谢你帮忙了！")
        }
        let language = settings.targetLanguage
        return (language.rawValue, language.promptName,
                language.examplePair.a, language.examplePair.b)
    }

    /// 文本变化时调用：取消上一个未完成请求，防抖 400ms 后发起流式翻译。
    /// onUpdate 在主线程回调，参数是 (主译文, 副译文?)——流式累积的
    /// 当前解析结果；副译文在流里解析到 B 段之后才非空。
    /// onFailure（v18）：重试与兜底全部失败、且缓存也无此句时回调
    /// 一次——**不带任何文案**，UI 侧据此静默恢复（同文本旧译文
    /// 或中性占位），不许拼任何错误提示。
    func scheduleTranslation(
        of text: String,
        onUpdate: @escaping @MainActor (String, String?) -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) {
        inFlight?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Task { @MainActor in onUpdate("", nil) }
            return
        }
        let key = cacheKey(text: trimmed)
        if let cached = cacheValue(for: key) {
            Task { @MainActor in onUpdate(cached.primary, cached.secondary) }
            return
        }
        inFlight = Task { [weak self] in
            // 防抖：400ms 内文本再变，这个任务会被 cancel，直接退出
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !Task.isCancelled else { return }
            do {
                let result = try await self.translateResiliently(trimmed) { partial in
                    Task { @MainActor in onUpdate(partial.primary, partial.secondary) }
                }
                if !Task.isCancelled {
                    // 定格的部分结果（isIncomplete）不入缓存，免得
                    // 残缺版被下次同句直接命中（v18）
                    if !result.isIncomplete {
                        self.storeCache(key: key, value: result)
                    }
                    await MainActor.run { onUpdate(result.primary, result.secondary) }
                }
            } catch is CancellationError {
                // 被新请求取代，静默
            } catch {
                if !Task.isCancelled {
                    let nsError = error as NSError
                    Self.log.error("translate finally failed: domain=\(nsError.domain, privacy: .public) code=\(nsError.code)")
                    // 缓存兜底（v18）：飞行期间同键若已被写入
                    // （竞态/并发路径），直接当成功回显，不落失败
                    if let cached = self.cacheValue(for: key) {
                        await MainActor.run { onUpdate(cached.primary, cached.secondary) }
                    } else {
                        await MainActor.run { onFailure() }
                    }
                }
            }
        }
    }

    func cancelPending() {
        inFlight?.cancel()
        inFlight = nil
    }

    // MARK: - 健壮请求执行（v18）

    /// 流式尝试期间已解析出的部分结果（引用盒：抛错时循环外要
    /// 能读到「已经收到多少正文」来决定定格还是整单重试）。
    private final class PartialBox {
        var result: TranslationResult?
    }

    /// 带重试的主流程：流式尝试 -> 按 RetryPlanner 决策重试/定格
    /// -> 非流式兜底。任何一步被取消都立刻以 CancellationError
    /// 退出（Task.sleep 退避与 URLSession 请求都响应 Task 取消）。
    private func translateResiliently(
        _ text: String,
        onPartial: @escaping (TranslationResult) -> Void
    ) async throws -> TranslationResult {
        var planner = RetryPlanner()
        var attempt = 0
        while true {
            if Task.isCancelled { throw CancellationError() }
            attempt += 1
            let partialBox = PartialBox()
            do {
                return try await performStreamingAttempt(text, partialBox: partialBox, onPartial: onPartial)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let failureClass = Self.classify(error)
                if failureClass == .cancelled { throw CancellationError() }
                let nsError = error as NSError
                let partial = partialBox.result.flatMap { $0.primary.isEmpty ? nil : $0 }
                Self.log.error("translate attempt \(attempt) failed: domain=\(nsError.domain, privacy: .public) code=\(nsError.code) class=\(String(describing: failureClass), privacy: .public) hasPartial=\(partial != nil)")
                switch planner.decide(failureClass: failureClass, hasPartial: partial != nil) {
                case .retry(let delay):
                    Self.log.notice("translate retry scheduled in \(delay)s")
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                case .freezePartial:
                    if let partial {
                        var frozen = partial
                        frozen.isIncomplete = true
                        Self.log.notice("translate froze partial result as incomplete")
                        return frozen
                    }
                    return try await performNonStreamingAttempt(text)
                case .fallback:
                    Self.log.notice("translate falling back to non-streaming request")
                    return try await performNonStreamingAttempt(text)
                }
            }
        }
    }

    /// 每次尝试新建一个 ephemeral session：旧代码全程共用
    /// .shared，连接池里一条坏死的 TLS 连接会被反复复用——
    /// 真机「有时 TLS 错误」的一个典型成因。新 session = 全新
    /// 连接池，甩掉坏连接；尝试结束立即 invalidate，不留状态。
    /// 配置体检（与键盘扩展环境相容）：
    /// - waitsForConnectivity = true：网络瞬断时请求等连通恢复
    ///   而不是立刻失败；等待期间 Task 取消照样能停掉它，
    ///   timeoutIntervalForResource 45s 兜底防无限挂；
    /// - timeoutIntervalForRequest 20s 与请求级设置对齐；
    /// - reloadIgnoringLocalCacheData + urlCache = nil：翻译
    ///   请求不走 HTTP 缓存，也省扩展内存。
    private static func makeAttemptSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    /// 流式与非流式共用的请求构造（同参数，只差 stream 标记）。
    private func makeRequest(text: String, stream: Bool) throws -> URLRequest {
        let key = settings.gatewayKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TranslatorError.missingKey }

        let base = settings.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base + "/chat/completions") else {
            throw TranslatorError.badStatus(-1)
        }

        // v13：目标语言按文本方向解析（拉丁主导 -> 简体中文），
        // 不再写死「中文 -> 设置语言」。
        let target = resolvedTarget(for: text)
        let tone = settings.tone
        // v17 输出契约：行首前缀两行（A: 直译 / B: 口语）。v13 的
        // [[A]]/[[B]] + 尖括号占位描述被 flash-lite 击穿（占位描述
        // 被原样回显成 <version A: …> 标签行混进正文），所以新提示词
        // 里不出现任何尖括号占位符，改用纯文字说明 + 一个与当前
        // 输入无关的格式示例锚定格式。
        // v19：示例必须用目标语言写（target.exampleA/B）——写死
        // 英文示例会把 A 行锚成英文、目标语言形同虚设（见类头
        // v19 根因），示例内容仍与当前输入无关、只锚格式与语种。
        let systemPrompt = """
        You are a translation engine inside a keyboard. Translate the user's text into \(target.promptName). \
        \(tone.promptInstruction) Answer with exactly two lines and nothing else.
        Line 1 starts with "A: " followed by the accurate, faithful translation.
        Line 2 starts with "B: " followed by the natural, colloquial translation, as a native speaker would phrase it.
        Example of the required format:
        A: \(target.exampleA)
        B: \(target.exampleB)
        No explanations, no other labels or tags, no markdown, no quotation marks around the translations, and never repeat the original text.
        """
        var body: [String: Any] = [
            "model": settings.model,
            "stream": stream,
            "temperature": 0.2,
            "max_tokens": 2000,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ]
        ]
        // 推理型模型（如 gpt-oss）默认会先输出一段 reasoning 才给译文，
        // 键盘实时翻译等不起：显式压到 low。只对 gpt-oss 系加这个参数，
        // 其他模型（Gemini 等）不发，避免网关侧因未知参数报错。
        if settings.model.hasPrefix("gpt-oss") {
            body["reasoning_effort"] = "low"
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20
        return request
    }

    /// 一次流式尝试：独立 session，SSE 逐行解析、逐段回调部分
    /// 结果（同时写入 partialBox 供失败决策读）。成功返回完整
    /// 结果；失败抛错（partialBox 里留着已收到的部分结果）。
    private func performStreamingAttempt(
        _ text: String,
        partialBox: PartialBox,
        onPartial: @escaping (TranslationResult) -> Void
    ) async throws -> TranslationResult {
        let request = try makeRequest(text: text, stream: true)
        let session = Self.makeAttemptSession()
        var succeeded = false
        defer {
            if succeeded { session.finishTasksAndInvalidate() }
            else { session.invalidateAndCancel() }
        }

        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TranslatorError.badStatus(http.statusCode)
        }

        // SSE 解析：逐行读 "data: {...}"，取 choices[0].delta.content 累积；
        // 累积原文每来一段就重跑一次双版本解析，流式期间先出主译文，
        // B 段到达后副译文才出现。
        var accumulated = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else { continue }
            accumulated += content
            let parsed = Self.parseDual(accumulated)
            partialBox.result = parsed
            onPartial(parsed)
        }
        let result = Self.parseDual(accumulated)
        guard !result.primary.isEmpty else { throw TranslatorError.emptyResponse }
        succeeded = true
        return result
    }

    /// 非流式兜底（v18）：流式路径最终失败后用同参数发一次普通
    /// 请求（stream=false），成功就当正常结果返回。只发一次——
    /// 它本身已是最后手段，再失败由 scheduleTranslation 落
    /// 缓存兜底/静默失败。
    private func performNonStreamingAttempt(_ text: String) async throws -> TranslationResult {
        let request = try makeRequest(text: text, stream: false)
        let session = Self.makeAttemptSession()
        var succeeded = false
        defer {
            if succeeded { session.finishTasksAndInvalidate() }
            else { session.invalidateAndCancel() }
        }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TranslatorError.badStatus(http.statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw TranslatorError.emptyResponse
        }
        let result = Self.parseDual(content)
        guard !result.primary.isEmpty else { throw TranslatorError.emptyResponse }
        succeeded = true
        return result
    }

    // MARK: - 双版本解析与清洗（v17 重写）

    /// 版本段头部的全部已知形态（A/B 各一套正则）：
    /// - 新契约（v17）：行首前缀 `A: ` / `B: `（全角冒号也认）
    /// - v13 旧契约：`[[A]]` / `[[B]]`
    /// - 提示词回显形态：`<version A: 任意描述>` / `<version B: 任意描述>`
    ///   ——尖括号标签整段都是垃圾，标签里写什么都整段剥掉
    /// - 其他常见变体：行首 `Version A:` / `版本A：`
    private static func headerRegex(_ version: String) -> NSRegularExpression {
        let pattern = "(?:\\[\\[\\s*\(version)\\s*\\]\\]"
            + "|<\\s*version\\s*\(version)\\b[^>]*>"
            + "|^[ \\t]*(?:\(version)|Version\\s*\(version)|版本\\s*\(version))\\s*[:：])"
        // 模式是写死的常量，编译失败只会是开发期错误，直接 try!
        return try! NSRegularExpression(pattern: pattern,
                                        options: [.caseInsensitive, .anchorsMatchLines])
    }
    private static let headerRegexA = headerRegex("A")
    private static let headerRegexB = headerRegex("B")

    /// 找第一个段头部，返回（整个头部范围，头部结束位置）。
    private static func firstHeader(in text: String, regex: NSRegularExpression)
        -> (range: Range<String.Index>, end: String.Index)? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: nsRange),
              let range = Range(match.range, in: text) else { return nil }
        return (range, range.upperBound)
    }

    /// 双版本解析：按段头部把模型输出拆成主/副译文，再逐段清洗。
    /// - 有 B 头：主 = A 头之后（无 A 头则 B 头之前）、B 头之前；
    ///   副 = B 头之后。A 头之前的杂质前言（如 "Here is…"）直接丢弃。
    /// - 只有 A 头：主 = A 头之后，副为空（流式中间态或 B 段缺失）。
    /// - 两个头都没有：模型完全没按格式返回，整体回退为单译文
    ///   （主 = 全文过清洗，副为空）——v12 及以前的行为。
    /// - 只有 B 段能剥出内容（A 段缺失/被剥空）时把 B 提升为主译文，
    ///   否则主译文为空、译文行会一直停在「翻译中…」。
    static func parseDual(_ raw: String) -> TranslationResult {
        let aHeader = firstHeader(in: raw, regex: headerRegexA)
        let bHeader = firstHeader(in: raw, regex: headerRegexB)
        var primaryRaw: String
        var secondaryRaw: String?
        if let b = bHeader {
            if let a = aHeader, a.range.lowerBound < b.range.lowerBound {
                primaryRaw = String(raw[a.end..<b.range.lowerBound])
            } else {
                // 无 A 头、或 A 头乱序出现在 B 头之后：B 头之前的内容
                // 整体按主译文处理（段内标签由清洗层剥掉）
                primaryRaw = String(raw[..<b.range.lowerBound])
            }
            secondaryRaw = String(raw[b.end...])
        } else if let a = aHeader {
            primaryRaw = String(raw[a.end...])
        } else {
            primaryRaw = raw
        }
        var primary = sanitizeSection(primaryRaw)
        var secondary = secondaryRaw.map { sanitizeSection($0) }
        if let value = secondary, value.isEmpty { secondary = nil }
        if primary.isEmpty, let value = secondary {
            primary = value
            secondary = nil
        }
        return TranslationResult(primary: primary, secondary: secondary)
    }

    /// 段内清洗（显示与上屏的文本都必须过这一层）：
    /// 1. 尖括号版本标签整段剥除——`<version A: accurate and faithful>`
    ///    这类回显标签里写什么都剥掉（v17 真机事故的元凶）；
    /// 2. `[[A]]` / `[[B]]` 标记残留剥除；
    /// 3. 行首版本标签（A: / B: / Version A: / 版本A： 等）只剥标签
    ///    本身、同行正文保留——段内若再出现一遍标签行（真机证据里
    ///    [[A]] 段内就跟了一行 <version A…>），靠 1+3 双保险剥净；
    /// 4. 修剪首尾空白；
    /// 5. 剥流式中间态的尾部半截头部（见 stripPartialHeaderTail）。
    private static func sanitizeSection(_ text: String) -> String {
        var result = text
        result = replacingAll(in: result,
                              pattern: "<\\s*version\\s*[AB]\\b[^>]*>",
                              options: [.caseInsensitive])
        result = replacingAll(in: result,
                              pattern: "\\[\\[\\s*[AB]\\s*\\]\\]")
        result = replacingAll(in: result,
                              pattern: "^[ \\t]*(?:[AB]|Version\\s*[AB]|版本\\s*[AB])\\s*[:：][ \\t]*",
                              options: [.caseInsensitive, .anchorsMatchLines])
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        result = stripPartialHeaderTail(result)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 上屏前的最后一道清洗（VC 的 commitTranslation 调用）：与段内
    /// 清洗同一套规则。返回空串 = 这条文本全是标签垃圾，调用方
    /// 必须放弃上屏——任何情况下都不许把版本标签塞进用户输入框。
    static func sanitizeForCommit(_ text: String) -> String {
        sanitizeSection(text)
    }

    private static func replacingAll(in text: String, pattern: String,
                                     options: NSRegularExpression.Options = []) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    /// 流式中间态的尾部处理：累积文本末尾可能正卡在某个版本头部的
    /// 半截上，先剥掉再展示，免得半截标签闪进译文行：
    /// - "[[A" / "[[B" 等标记真前缀（v13 已有口径，见 stripPartialMarker）
    /// - "<ver" / "<version B: nat" 等没闭合的尖括号标签半截：最后一个
    ///   "<" 之后没有 ">"、且其后内容是 "<version" 的前缀或以它开头时，
    ///   从 "<" 起整段剥掉。正文里的 "<"（如 "a < b"、"<3"）不满足
    ///   这个形态，不受影响
    /// - 最后一行只写了一半的行首标签（刚流到 "\nB"、"\nVer…"）：
    ///   归一化（小写、去空白）后是 "version a"/"version b"/"版本a"/
    ///   "版本b" 的真前缀（≥3 字符）、或就是单独的 "a"/"b"/"a:"/"b:"
    ///   时整行剥掉。完整译文最后一行恰好是这种形态的概率可忽略
    ///   （与 v13 剥半截标记同一取舍）
    private static func stripPartialHeaderTail(_ text: String) -> String {
        var result = stripPartialMarker(text)
        if let ltIndex = result.lastIndex(of: "<") {
            let fragment = result[ltIndex...]
            if !fragment.contains(">") {
                let lowered = fragment.lowercased()
                if "<version".hasPrefix(lowered) || lowered.hasPrefix("<version") {
                    result = String(result[..<ltIndex])
                }
            }
        }
        if let newlineIndex = result.lastIndex(of: "\n") {
            let lastLine = result[result.index(after: newlineIndex)...]
            let normalized = lastLine.lowercased().filter { $0 != " " && $0 != "\t" }
            let exactForms = ["a", "b", "a:", "b:", "a：", "b："]
            let versionTargets = ["versiona", "versionb", "版本a", "版本b"]
            let isPartial = exactForms.contains(normalized)
                || versionTargets.contains { $0.hasPrefix(normalized) && $0 != normalized && normalized.count >= 3 }
            if isPartial {
                result = String(result[..<newlineIndex])
            }
        }
        return result
    }

    /// 剥掉字符串末尾「某个标记的真前缀」（如 "["、"[[B"），只在流式
    /// 中间态会出现；完整文本末尾恰好是这种形态的概率可忽略。
    private static func stripPartialMarker(_ text: String) -> String {
        var result = text
        for marker in ["[[A]]", "[[B]]"] {
            for length in stride(from: marker.count - 1, through: 1, by: -1) {
                let prefix = String(marker.prefix(length))
                if result.hasSuffix(prefix) {
                    result = String(result.dropLast(length))
                    return result
                }
            }
        }
        return result
    }

    // MARK: - LRU 缓存

    /// 缓存键含实际目标语言代码（双向解析后的结果，拉丁主导时是
    /// zh-Hans）+ 语气 + 模型 + 双版本契约代次 + 原文：同一句在
    /// 不同方向/语气/模型下不许串味；值是双版本结果整体
    /// （见 TranslationResult）。v19 起键里补上模型名（此前同句
    /// 切换模型会命中旧模型缓存）；v17 契约从 [[A]]/[[B]] 换成
    /// A:/B: 行首前缀时代次 dual2 -> dual3，v19 示例本地化再
    /// dual3 -> dual4，免得同进程内旧契约的缓存结果被新代码
    /// 读出来。
    private func cacheKey(text: String) -> String {
        "\(resolvedTarget(for: text).code)|\(settings.tone.rawValue)|\(settings.model)|dual4|\(text)"
    }

    private func cacheValue(for key: String) -> TranslationResult? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let value = cache[key] else { return nil }
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        return value
    }

    private func storeCache(key: String, value: TranslationResult) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache[key] = value
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > cacheLimit {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }
}
