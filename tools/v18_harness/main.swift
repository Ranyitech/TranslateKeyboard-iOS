import Foundation

// v18 测试脚手架（只在 Mac 侧手动编译运行，不进 App bundle）：
//   swiftc -o /tmp/v18_harness Shared/GatewayTranslator.swift \
//          Shared/KeyboardSettings.swift tools/v18_harness/main.swift
//   /tmp/v18_harness          -> 纯逻辑自检（分类器/状态机/解析）
//   /tmp/v18_harness tls      -> 追加 badssl TLS 必失败端点实链验证
// badssl 只出现在本脚手架里，生产代码没有任何测试端点。

var failures = 0
func check(_ name: String, _ cond: Bool) {
    print("\(cond ? "PASS" : "FAIL")  \(name)")
    if !cond { failures += 1 }
}

// MARK: - ①a 错误分类表

func testClassify() {
    func urlErr(_ code: Int) -> NSError {
        NSError(domain: NSURLErrorDomain, code: code, userInfo: nil)
    }
    let cases: [(String, Error, FailureClass)] = [
        ("TLS -1200 SecureConnectionFailed", urlErr(-1200), .retryableNetwork),
        ("TLS -1201 BadDate", urlErr(-1201), .retryableNetwork),
        ("TLS -1202 Untrusted", urlErr(-1202), .retryableNetwork),
        ("TLS -1203 UnknownRoot", urlErr(-1203), .retryableNetwork),
        ("TLS -1204 NotYetValid", urlErr(-1204), .retryableNetwork),
        ("TLS -1205 ClientCertRejected", urlErr(-1205), .retryableNetwork),
        ("TLS -1206 ClientCertRequired", urlErr(-1206), .retryableNetwork),
        ("TLS -1207 out of range", urlErr(-1207), .notRetryable),
        ("timeout -1001", urlErr(-1001), .retryableNetwork),
        ("cannotFindHost -1003", urlErr(-1003), .retryableNetwork),
        ("cannotConnectToHost -1004", urlErr(-1004), .retryableNetwork),
        ("networkConnectionLost -1005", urlErr(-1005), .retryableNetwork),
        ("dnsLookupFailed -1006", urlErr(-1006), .retryableNetwork),
        ("notConnectedToInternet -1009", urlErr(-1009), .retryableNetwork),
        ("cancelled -999", urlErr(-999), .cancelled),
        ("badURL -1000", urlErr(-1000), .notRetryable),
        ("roamingOff -1018", urlErr(-1018), .notRetryable),
        ("http 429", TranslatorError.badStatus(429), .rateLimited),
        ("http 500", TranslatorError.badStatus(500), .retryableNetwork),
        ("http 503", TranslatorError.badStatus(503), .retryableNetwork),
        ("http 401", TranslatorError.badStatus(401), .notRetryable),
        ("http 404", TranslatorError.badStatus(404), .notRetryable),
        ("http -1 bad url sentinel", TranslatorError.badStatus(-1), .notRetryable),
        ("missingKey", TranslatorError.missingKey, .notRetryable),
        ("emptyResponse", TranslatorError.emptyResponse, .notRetryable),
        ("CancellationError", CancellationError(), .cancelled),
        ("other domain", NSError(domain: "com.example", code: 42, userInfo: nil), .notRetryable),
    ]
    for (name, err, expected) in cases {
        check("classify \(name)", GatewayTranslator.classify(err) == expected)
    }
}

// MARK: - ①b RetryPlanner 状态机场景表

func testPlanner() {
    // 无正文网络失败：0.5 -> 1.2 -> 兜底（共 3 次流式尝试）
    var p1 = RetryPlanner()
    check("planner noPartial #1", p1.decide(failureClass: .retryableNetwork, hasPartial: false) == .retry(delay: 0.5))
    check("planner noPartial #2", p1.decide(failureClass: .retryableNetwork, hasPartial: false) == .retry(delay: 1.2))
    check("planner noPartial #3", p1.decide(failureClass: .retryableNetwork, hasPartial: false) == .fallback)

    // 有部分正文：只再整单重试一次（0.8），再失败定格
    var p2 = RetryPlanner()
    check("planner partial #1", p2.decide(failureClass: .retryableNetwork, hasPartial: true) == .retry(delay: 0.8))
    check("planner partial #2", p2.decide(failureClass: .retryableNetwork, hasPartial: true) == .freezePartial)

    // 混合：先无正文重试一次，后续尝试收到正文再失败 -> 走正文预算，再定格
    var p3 = RetryPlanner()
    check("planner mixed #1", p3.decide(failureClass: .retryableNetwork, hasPartial: false) == .retry(delay: 0.5))
    check("planner mixed #2", p3.decide(failureClass: .retryableNetwork, hasPartial: true) == .retry(delay: 0.8))
    check("planner mixed #3", p3.decide(failureClass: .retryableNetwork, hasPartial: true) == .freezePartial)

    // 429：长退避只重试一次，然后兜底
    var p4 = RetryPlanner()
    check("planner 429 #1", p4.decide(failureClass: .rateLimited, hasPartial: false) == .retry(delay: 2.5))
    check("planner 429 #2", p4.decide(failureClass: .rateLimited, hasPartial: false) == .fallback)

    // 不可重试：立即兜底（有无正文都一样，兜底是最后手段）
    var p5 = RetryPlanner()
    check("planner notRetryable", p5.decide(failureClass: .notRetryable, hasPartial: false) == .fallback)
    check("planner notRetryable+partial", p5.decide(failureClass: .notRetryable, hasPartial: true) == .fallback)

    // 取消：决策层也不许给出 retry（主循环在调 decide 前已拦截，这里防回归）
    var p6 = RetryPlanner()
    check("planner cancelled", p6.decide(failureClass: .cancelled, hasPartial: false) == .fallback)
}

// MARK: - parseDual 回归点检（v17 行为不许被 v18 改动波及）

func testParseDual() {
    let r1 = GatewayTranslator.parseDual("A: Hello.\nB: Hi there!")
    check("parseDual A/B", r1.primary == "Hello." && r1.secondary == "Hi there!")

    let toxic = "[[A]]\n<version A: accurate and faithful>\nThe weather is fine.\n[[B]]\n<version B: natural and colloquial, as a native speaker would phrase it>\nNice weather!"
    let r2 = GatewayTranslator.parseDual(toxic)
    check("parseDual toxic strip", r2.primary == "The weather is fine." && r2.secondary == "Nice weather!")

    let r3 = GatewayTranslator.parseDual("Just a plain translation.")
    check("parseDual plain fallback", r3.primary == "Just a plain translation." && r3.secondary == nil)

    let r4 = GatewayTranslator.parseDual("A: a < b and c > d")
    check("parseDual legit angle kept", r4.primary == "a < b and c > d")
}

// MARK: - ② TLS 必失败端点实链（badssl 自签证书）

/// 期望：流式 3 次尝试（退避 0.5+1.2）+ 非流式兜底 1 次全部 TLS
/// 失败后，回调恰好落一次 onFailure（静默，无任何文案通道），
/// onUpdate 从不带出非空译文，进程不崩。settings 里被临时改掉
/// 的 gatewayKey/baseURL 在测后恢复原值（只记有无，不打印值）。
func testTLSFailureChain() async {
    let settings = KeyboardSettings()
    let oldKey = settings.gatewayKey
    let oldBase = settings.baseURL
    settings.gatewayKey = "dummy-key-for-tls-failure-test"
    settings.baseURL = "https://self-signed.badssl.com"
    defer {
        settings.gatewayKey = oldKey
        settings.baseURL = oldBase
    }
    print("tls setup: hadKey=\(!oldKey.isEmpty) hadCustomBase=\(oldBase != KeyboardSettings.defaultBaseURL)")

    let translator = GatewayTranslator(settings: settings)
    let start = Date()
    let outcome: String = await withCheckedContinuation { cont in
        final class Box { var resumed = false }
        let box = Box()
        func resume(_ value: String) {
            if !box.resumed { box.resumed = true; cont.resume(returning: value) }
        }
        Task {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            resume("timeout")
        }
        translator.scheduleTranslation(of: "今天天气真好啊", onUpdate: { primary, _ in
            if !primary.isEmpty { resume("unexpected-update") }
        }, onFailure: {
            resume("silent-failure")
        })
    }
    let elapsed = Date().timeIntervalSince(start)
    print("tls chain outcome=\(outcome) elapsed=\(String(format: "%.2f", elapsed))s")
    check("tls outcome is silent-failure", outcome == "silent-failure")
    check("tls backoffs ran (elapsed >= 1.7s)", elapsed >= 1.7)
    check("tls chain bounded (elapsed < 60s)", elapsed < 60)
}

@main
struct V18Harness {
    static func main() async {
        testClassify()
        testPlanner()
        testParseDual()
        if CommandLine.arguments.contains("tls") {
            await testTLSFailureChain()
        }
        print(failures == 0 ? "HARNESS ALL PASS" : "HARNESS \(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }
}
