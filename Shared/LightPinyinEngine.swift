import Foundation

/// 轻量拼音引擎（纯 Swift、零依赖）。
///
/// v2（正式词库版）：
/// - 词库由 tools/build_full_dict.py 从 jieba 词频 + mozillazg 注音数据生成
///   （约 8.5 万条，见 THIRD_PARTY_NOTICES.md），在后台队列异步解析，
///   键盘首屏先出、词库好了再刷候选。
/// - 拼句不再先切分音节：直接在输入串上做词级 K-best DP——
///   26 键按拼音拼接串查词、T9 按数字编码查词，天然处理跨音节边界歧义。
/// - 打分用 log 概率口径：log10(有效词频+1) - 3.2 + 0.15*(音节数-1)，
///   高频词约 -0.2、罕用字约 -2，词越多总分越低，抑制单字碎片拼接；
///   整句候选做「最后两词分组」多样性去重，避免同尾变体挤满候选栏。
/// - 候选 = 整句候选（≤5）+ 首段词 + 未打完时的词组补全（编码/拼音前缀、
///   以及以整句解码文本开头的更长词组）；用户选词频次加权（+800/次）。
/// - associations(after:) 给上屏联想：词库前缀检索 + 常用虚词。
///
/// v3（bigram 版）：
/// - 新增轻量 bigram 语言模型（bigrams.json，tools/build_bigrams.py 从 CLUE
///   公开语料统计，约 28 万对，见 THIRD_PARTY_NOTICES.md），与词库同路异步加载。
/// - 整句 DP 打分加入转移项：相邻两词 A→B 的转移分 =
///   bigramCoef * (log10 P(B|A) - 转移基线)（似然比口径：真搭配加分、
///   弱搭配减分，整句总分不随词数下沉；未命中按 B 的一元概率 Katz 回退，
///   口语搭配缺失不整段拖垮、垃圾路径拐生僻词重罚），
///   同音歧义（向/想、前/钱、把/吧）靠搭配拉正。
/// - 上屏联想改排序：bigram 后继词（按联想分 sW）> 词库前缀词组 > 虚词补位。
///
/// v7（T9 读法保底）：
/// - T9 且整串最佳解码是单个词条时（打单字/短词），候选块改走读法保底：
///   全码的每个单音节读法（gao/hao、xian/zhan 等同码多读）各贡献其最优
///   单字与最优补全词（全范围前缀扫描、纯词频取最优），轮转进入候选
///   前列，其余 DP 路径按分补满。多词整句仍走 v3 分组逻辑，26 键不变。
///   （v3 分组会把所有单字路径并成一个幸存者：426 只剩「好」系、
///   9426 连「先」都打不出来——本轮修的就是这个。）
///
/// v8（短码单字 + 词库音节表修复）：
/// - 词库侧：tools/generate_dict.py 的 SYLLABLES 白名单（build_full_dict.py
///   的单一事实来源）此前系统性缺失 25 个标准音节（ne/she/liu/bo/po/lei/
///   pei/nei/ze/zei/dei/miu/zhei/kei/tei/den/cei/len/lo/nun/nia/rua/fiao/
///   biang/bong），注音校验把这些读音整段丢弃——呢 被错注 ni（63 下无 ne
///   读法）、刘/社/设/流 等高频字根本不在词库、波/内/蛇/累 被错注。已补齐
///   音节表并重建 dict.json（84,737 -> 86,884 条）。
/// - 引擎侧：单字/短词保底块改为 T9 与 26 键共用（26 键此前不走保底块，
///   输入 ba 时 吧 被把X补全词淹没、24 个候选内缺失），块内顺序改三段：
///   合并单字池（全部精确读法的单字按 wordScore 统一排序，不再逐读法
///   只出最优一个——吧 是 ba 的次优字，v7 只能靠 DP 补满、名次脆弱）->
///   每读法最优补全词 -> 其余 DP 路径 -> 单字池余项。T9 另设「音节补全
///   字」：输入码是更长音节编码的前缀时（74 是 shi=744 的前缀），取全部
///   补全音节中得分最高的单字、扣 completionPenalty 后并入单字池——
///   是 这类高频字由此进候选，不为任何单字做特判。
///
/// v9（候选全量可达 + 用户动态调频强化）：
/// - 全量可达：候选头部保持 v8 的 24 个不变，其后追加该输入的全部
///   精确匹配条目（编码/全拼与输入完全一致的词和字，同词多条目取
///   最高分，按有效分降序、同分按词字典序）；26 键再追加前缀补全
///   全量（通道分 wordScore-0.5，与精确项合并排序）。总量硬顶
///   maxTotalCandidates=5000。UI 侧对全量列表做 60 个一批的横滑
///   懒加载（KeyboardViewController），不一次性建几百个按钮。
/// - 动态调频补齐全部通道：选词加权（+800/次、生效封顶 25 次）
///   此前只进 DP/单字块/补全/联想前缀词；v9 起精确匹配全量列表与
///   单字块本就按有效分排序，联想的 bigram 后继排序也新增用户项。
/// - 组合学习（个人 bigram 覆盖层）：recordSelection 记录相邻上屏
///   词对 A->B 的计数（userPairFreq，存 App Group UserDefaults，
///   重启不丢；联想里点选的后继词同样计数）。DP 转移分在静态分
///   之上叠加 pairTransitionBonus*log10(1+min(c,100))；联想后继
///   有效分 = 静态 sW + assocPairBonus*log10(1+min(c,100))
///   + assocWordBonus*log10(1+min(词选次,25))，个人后继（静态表
///   里没有的）以 sW=0 进并集。个人项只按被查词本身查（不做后缀
///   回退），静态后继仍按原规则解析，两层叠加不互相替换。
///   冷启动（无用户数据）时所有 bonus 恒 0，排序与 v8 逐字一致。
///
/// v15（A 的一半：bigram 扩表 + 紧凑二进制）：
/// - 数据换 tkdata.tkb（tools/build_tkb.py 打包，格式见该脚本）：词库/
///   剪枝表/一元表与新增「原始计数层」同装一个二进制，加载走偏移读
///   数组，不再解析 11MB JSON（bundle 里三份 JSON 退出，tkb 缺失时
///   仍回退旧 JSON 路径）。原始计数层 = 与 build_bigrams.count_texts
///   同口径的语料原始词对计数，只收 count>=2（129.6 万对；v3 剪枝表
///   只剩 30.4 万——评估消融证明瓶颈是剪枝丢了 88% 词对，不是阶数）。
/// - 转移分分层：原始计数 c(A,B)>=rawMinCount 且 uniRaw[A]>0 时
///   score = bigramCoef*(log10(c/uniRaw[A]) - bigramLpBase)（与评估
///   消融原型同一公式同一数据，实测口语 26 键 Top1 53.4%->67.8%、
///   T9 33.4%->50.0%，生产评测逐项复现）；否则走 v3 剪枝表命中/Katz
///   回退原逻辑。个人组合覆盖层（v9）在两条路径都叠加。联想后继仍
///   只用剪枝表（消融未动联想）。原始层在内存里是排序平坦数组
///   （UInt64 复合键 + UInt32 计数，二分查找），不建百万级字典。
///
/// 不做什么（产品化缺口，见 README）：模糊音、简拼、云候选。
final class LightPinyinEngine: PinyinEngine {

    struct Entry: Decodable {
        let word: String
        let pinyin: [String]   // 与 word 逐字对齐的无声调音节
        let freq: Int          // 归一化权重 1...1000（由 jieba 词频 log 换算）
    }

    /// bigrams.json 的一条后继：JSON 里是 [词, lpW, sW] 三元数组。
    /// lpW = 条件 log 概率 log10 P(B|A) 的映射权重（DP 转移分用）；
    /// sW = logDice 搭配分（上屏联想排序用）。见 build_bigrams.py。
    private struct BigramPair: Decodable {
        let word: String
        let lpWeight: Int
        let sWeight: Int
        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            word = try container.decode(String.self)
            lpWeight = try container.decode(Int.self)
            sWeight = try container.decode(Int.self)
        }
    }

    /// 一条 bigram 的两个权重（DP 用 lp、联想用 s）。
    private struct BigramValue {
        let lp: Int
        let s: Int
    }

    /// v15 原始计数层：排序平坦数组 + 二分查找（129.6 万对不建字典，
    /// 内存约 16MB）。keys = aId<<32 | bId（词 id 与 tkb 词池同序），
    /// counts 与 keys 同下标；uniRaw 按词 id 稠密存原始一元计数。
    private struct RawLayer {
        let keys: [UInt64]
        let counts: [UInt32]
        let wordIds: [String: Int]
        let uniRaw: [UInt32]

        func count(_ prev: String, _ next: String) -> Int? {
            guard let a = wordIds[prev], let b = wordIds[next] else { return nil }
            let key = UInt64(a) << 32 | UInt64(b)
            var lo = 0, hi = keys.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if keys[mid] < key { lo = mid + 1 } else { hi = mid }
            }
            guard lo < keys.count, keys[lo] == key else { return nil }
            return Int(counts[lo])
        }

        func uniCount(_ word: String) -> Int? {
            guard let a = wordIds[word], a < uniRaw.count else { return nil }
            let v = uniRaw[a]
            return v > 0 ? Int(v) : nil
        }
    }

    /// tkdata.tkb 解析（格式见 tools/build_tkb.py 的 docstring，与
    /// simulate_engine.py 的 load_tkb 逐项一致）。任一越界/校验失败
    /// 返回 nil，调用方回退 JSON 路径。
    private enum TkbLoader {
        struct Parsed {
            let entries: [Entry]
            let bigrams: [String: [String: BigramValue]]
            let unigrams: [String: Int]
            let raw: RawLayer?
            let charPairs: [UInt32: UInt32]   // Sec7 字级层：(前字码点*100000+后字码点) -> 计数；空段为空
        }

        static func parse(_ data: Data) -> Parsed? {
            let b = [UInt8](data)
            guard b.count >= 80,
                  b[0] == 0x54, b[1] == 0x4B, b[2] == 0x42, b[3] == 0x44  // "TKBD"
            else { return nil }
            func u16(_ off: Int) -> Int { Int(b[off]) | Int(b[off + 1]) << 8 }
            func u32(_ off: Int) -> Int {
                Int(b[off]) | Int(b[off + 1]) << 8 | Int(b[off + 2]) << 16 | Int(b[off + 3]) << 24
            }
            guard u16(4) == 1, u16(6) == 8 else { return nil }
            var secs: [(off: Int, len: Int)] = []
            for i in 0..<8 {
                let off = u32(8 + 8 * i), len = u32(12 + 8 * i)
                guard off + len <= b.count else { return nil }
                secs.append((off, len))
            }
            func pool(_ sec: Int) -> [String]? {
                let base = secs[sec].off
                guard base + 4 <= b.count else { return nil }
                let n = u32(base)
                guard base + 4 + 4 * (n + 1) <= b.count else { return nil }
                var offsets: [Int] = []
                offsets.reserveCapacity(n + 1)
                for i in 0...n { offsets.append(u32(base + 4 + 4 * i)) }
                let blob = base + 4 + 4 * (n + 1)
                var out: [String] = []
                out.reserveCapacity(n)
                for i in 0..<n {
                    let s = blob + offsets[i], e = blob + offsets[i + 1]
                    guard s <= e, e <= b.count else { return nil }
                    out.append(String(decoding: b[s..<e], as: UTF8.self))
                }
                return out
            }
            guard let words = pool(0), let syllables = pool(1) else { return nil }
            var wordIds: [String: Int] = [:]
            wordIds.reserveCapacity(words.count)
            for (i, w) in words.enumerated() { wordIds[w] = i }

            // Sec2 DICT（条目序与 dict.json 原序一致）
            var entries: [Entry] = []
            do {
                let base = secs[2].off
                let n = u32(base)
                var pos = base + 4
                entries.reserveCapacity(n)
                for _ in 0..<n {
                    guard pos + 9 <= b.count else { return nil }
                    let wid = u32(pos), freq = u32(pos + 4), nsyl = Int(b[pos + 8])
                    pos += 9
                    guard wid < words.count, pos + 2 * nsyl <= b.count else { return nil }
                    var syl: [String] = []
                    syl.reserveCapacity(nsyl)
                    for _ in 0..<nsyl {
                        let s = u16(pos); pos += 2
                        guard s < syllables.count else { return nil }
                        syl.append(syllables[s])
                    }
                    entries.append(Entry(word: words[wid], pinyin: syl, freq: freq))
                }
            }
            // Sec3 UNI_LPW
            var unigrams: [String: Int] = [:]
            do {
                let base = secs[3].off
                guard base + 2 * words.count <= b.count else { return nil }
                for i in 0..<words.count {
                    let v = u16(base + 2 * i)
                    if v > 0 { unigrams[words[i]] = v }
                }
            }
            // Sec4 UNI_RAW（稠密）
            var uniRawArr = [UInt32](repeating: 0, count: words.count)
            do {
                let base = secs[4].off
                guard base + 4 * words.count <= b.count else { return nil }
                for i in 0..<words.count { uniRawArr[i] = UInt32(u32(base + 4 * i)) }
            }
            // Sec5 BIG_L2 剪枝表
            var bigrams: [String: [String: BigramValue]] = [:]
            do {
                let base = secs[5].off
                let na = u32(base)
                let recBase = base + 4 + 12 * na
                guard recBase <= b.count else { return nil }
                for i in 0..<na {
                    let io = base + 4 + 12 * i
                    let aid = u32(io), roff = u32(io + 4), cnt = u32(io + 8)
                    guard aid < words.count else { return nil }
                    var pairs: [String: BigramValue] = [:]
                    pairs.reserveCapacity(cnt)
                    for k in 0..<cnt {
                        let ro = recBase + 8 * (roff + k)
                        guard ro + 8 <= b.count else { return nil }
                        let bid = u32(ro), lpw = u16(ro + 4), sw = u16(ro + 6)
                        guard bid < words.count else { return nil }
                        pairs[words[bid]] = BigramValue(lp: lpw, s: sw)
                    }
                    bigrams[words[aid]] = pairs
                }
            }
            // Sec6 BIG_L1 原始计数层：varint 流解成排序平坦数组
            var raw: RawLayer?
            do {
                let base = secs[6].off
                let na = u32(base)
                let blobBase = base + 4 + 12 * na
                var total = 0
                for i in 0..<na { total += u32(base + 4 + 12 * i + 8) }
                var keys: [UInt64] = []
                var counts: [UInt32] = []
                keys.reserveCapacity(total)
                counts.reserveCapacity(total)
                func readVarint(_ pos: inout Int) -> Int? {
                    var result = 0, shift = 0
                    while true {
                        guard pos < b.count else { return nil }
                        let byte = b[pos]; pos += 1
                        result |= Int(byte & 0x7F) << shift
                        if byte & 0x80 == 0 { return result }
                        shift += 7
                    }
                }
                for i in 0..<na {
                    let io = base + 4 + 12 * i
                    let aid = u32(io), roff = u32(io + 4), cnt = u32(io + 8)
                    guard aid < words.count else { return nil }
                    var pos = blobBase + roff
                    var prev = 0
                    for _ in 0..<cnt {
                        guard let delta = readVarint(&pos),
                              let c = readVarint(&pos) else { return nil }
                        prev += delta
                        guard prev < words.count else { return nil }
                        keys.append(UInt64(aid) << 32 | UInt64(prev))
                        counts.append(UInt32(c))
                    }
                }
                raw = RawLayer(keys: keys, counts: counts, wordIds: wordIds, uniRaw: uniRawArr)
            }
            // Sec7 CHAR 字级层（可空）
            var charPairs: [UInt32: UInt32] = [:]
            if secs[7].len > 0 {
                let base = secs[7].off
                let n = u32(base)
                charPairs.reserveCapacity(n)
                for i in 0..<n {
                    let ro = base + 4 + 8 * i
                    guard ro + 8 <= b.count else { return nil }
                    charPairs[UInt32(u32(ro))] = UInt32(u32(ro + 4))
                }
            }
            return Parsed(entries: entries, bigrams: bigrams, unigrams: unigrams,
                          raw: raw, charPairs: charPairs)
        }
    }

    /// 加载完成后不可变的索引快照，查询只读、无锁竞争（换快照时短暂加锁）。
    private final class Snapshot {
        let byConcat: [String: [Entry]]   // 拼音拼接串 -> 词条（26 键）
        let byCode: [String: [Entry]]     // T9 数字编码 -> 词条
        let concatKeys: [String]          // byConcat 的 key 排序数组（前缀检索用）
        let codeKeys: [String]
        let byFirstChar: [Character: [Entry]]  // 多字词按首字分组（联想/文本补全用）
        let bigrams: [String: [String: BigramValue]]   // 词A -> [词B: (lpW, sW)]
        let unigrams: [String: Int]   // 词 -> lpW（真实语料一元 log 概率，未命中回退用）
        let raw: RawLayer?            // v15 原始计数层（tkb 才有；JSON 路径为 nil）
        let charPairs: [UInt32: UInt32]  // v15 字级转移层（Sec7；实验未过门时为空）

        init(entries: [Entry], bigrams: [String: [String: BigramValue]] = [:],
             unigrams: [String: Int] = [:], raw: RawLayer? = nil,
             charPairs: [UInt32: UInt32] = [:]) {
            var byConcat: [String: [Entry]] = [:]
            var byCode: [String: [Entry]] = [:]
            var byFirstChar: [Character: [Entry]] = [:]
            byConcat.reserveCapacity(entries.count * 2)
            for entry in entries {
                byConcat[entry.pinyin.joined(), default: []].append(entry)
                byCode[entry.pinyin.map { PinyinSyllables.t9Code(of: $0) }.joined(), default: []].append(entry)
                if entry.word.count >= 2, let first = entry.word.first {
                    byFirstChar[first, default: []].append(entry)
                }
            }
            self.byConcat = byConcat
            self.byCode = byCode
            self.concatKeys = byConcat.keys.sorted()
            self.codeKeys = byCode.keys.sorted()
            self.byFirstChar = byFirstChar
            self.bigrams = bigrams
            self.unigrams = unigrams
            self.raw = raw
            self.charPairs = charPairs
        }
    }

    private let settings: KeyboardSettings
    private let lock = NSLock()
    private var snapshot: Snapshot?
    private var readyHandlers: [() -> Void] = []
    /// 用户选词频次缓存（recordSelection 时同步更新，避免 DP 里反复读 UserDefaults）
    private var userFreqCache: [String: Int]
    /// v9 用户组合频次缓存（前词 -> 后词 -> 次数），个人 bigram 覆盖层用
    private var userPairCache: [String: [String: Int]]
    /// v9 上一个上屏词：recordSelection 时与新词构成词对记组合计数
    private var lastCommittedWord: String?

    // 打分常数（与 tools/simulate_engine.py 保持一致，改一处须同步另一处）
    private static let freqOffset = 3.2
    private static let lengthBonus = 0.15
    private static let sentenceBonus = 3.0   // v3 定版：补偿整句转移拖拽，保整句候选居前
    private static let bigramCoef = 0.25  // 转移分系数（模拟调参定版，见 simulate_engine.py）
    private static let bigramLpBase = -2.0     // 背景转移基线（似然比口径，防整句总分随词数下沉）
    private static let bigramBackoffAlpha = -0.2  // 未命中回退：lp_bo = max(-5, alpha + log10 P_unigram(B))
    private static let rawMinCount = 2     // v15 原始计数层生效阈值（与 simulate_engine.py RAW_MIN_COUNT 一致）
    private static let userBoostPerSelection = 800.0
    private static let userBoostCountCap = 25  // v9 词频加权生效次数上限（防单个词被点爆顶穿排序）
    private static let pairCountCap = 100      // v9 组合计数在 bonus 公式里的生效上限
    private static let pairStoredCap = 1000    // v9 组合计数存储上限（与 KeyboardSettings 一致）
    private static let pairTransitionBonus = 0.6  // v9 DP 转移个人项：+0.6*log10(1+min(c,100))，最高约 +1.20
    private static let assocPairBonus = 500.0  // v9 联想后继个人项（sW 尺度 1..1000）：+500*log10(1+min(c,100))
    private static let assocWordBonus = 60.0   // v9 联想后继词频项：+60*log10(1+min(词选次,25))
    private static let maxCandidates = 24
    private static let maxTotalCandidates = 5000  // v9 候选总量硬顶（头部仍是 maxCandidates）
    private static let maxSpan = 24        // 一个词的拼音串/编码最长字符数
    private static let hypLimit = 24       // DP 每个位置保留的假设数（v3 由 12 放宽，T9 近分假设多）
    private static let singleBlockCap = 12 // v7/v8 单字保底块最多占的候选位
    private static let emitBaseMin = 3.0   // v7 保底块占位分下限（须高于首段词/原始补全的最高分约 2.7）
    private static let placementStep = 0.01 // v7 保底块内占位分递减步长（保块内顺序）
    private static let charPoolCap = 5     // v8 合并单字池先出的个数（其余在 DP 补满之后再出）
    private static let completionPenalty = 0.12 // v8 T9 音节补全字并入单字池的扣分

    private static let functionWords = ["的", "了", "是", "在", "和", "也", "都", "就",
                                        "不", "没", "很", "吧", "吗", "呢", "给", "跟",
                                        "把", "被", "从", "到", "对", "让", "向", "为"]

    init(settings: KeyboardSettings = .shared, bundle: Bundle = .main) {
        self.settings = settings
        self.userFreqCache = settings.userWordFreq
        self.userPairCache = settings.userPairFreq
        loadDictionaryAsync(from: bundle)
    }

    // MARK: - 异步加载

    var isDictionaryReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return snapshot != nil
    }

    func whenDictionaryReady(_ handler: @escaping () -> Void) {
        lock.lock()
        if snapshot != nil {
            lock.unlock()
            DispatchQueue.main.async(execute: handler)
        } else {
            readyHandlers.append(handler)
            lock.unlock()
        }
    }

    private func loadDictionaryAsync(from bundle: Bundle) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var loaded: Snapshot?
            // v15 首选 tkdata.tkb（二进制，含原始计数层）；缺失/解析失败
            // 回退旧 JSON 三件套（无原始层，转移分退化 v3 口径）。
            if let url = bundle.url(forResource: "tkdata", withExtension: "tkb"),
               let data = try? Data(contentsOf: url),
               let tkb = TkbLoader.parse(data) {
                loaded = Snapshot(entries: tkb.entries, bigrams: tkb.bigrams,
                                  unigrams: tkb.unigrams, raw: tkb.raw,
                                  charPairs: tkb.charPairs)
            } else {
                loaded = self.loadFromJSON(bundle: bundle)
            }
            self.lock.lock()
            self.snapshot = loaded
            let handlers = self.readyHandlers
            self.readyHandlers = []
            self.lock.unlock()
            for handler in handlers {
                DispatchQueue.main.async(execute: handler)
            }
        }
    }

    /// 旧 JSON 路径（v3 口径）：bigram 与词库同路加载；缺失/解析失败时
    /// 为空（引擎退化为纯 unigram）。
    private func loadFromJSON(bundle: Bundle) -> Snapshot {
            var bigramTable: [String: [String: BigramValue]] = [:]
            if let url = bundle.url(forResource: "bigrams", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([String: [BigramPair]].self, from: data) {
                bigramTable.reserveCapacity(decoded.count)
                for (word, pairs) in decoded {
                    var next: [String: BigramValue] = [:]
                    next.reserveCapacity(pairs.count)
                    for pair in pairs {
                        next[pair.word] = BigramValue(lp: pair.lpWeight, s: pair.sWeight)
                    }
                    bigramTable[word] = next
                }
            }
            // unigrams.json：真实语料一元 log 概率（词 -> lpW，与 bigram lpW
            // 同一编码），bigram 未命中时回退用；缺失时回退取下限。
            var unigramTable: [String: Int] = [:]
            if let url = bundle.url(forResource: "unigrams", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
                unigramTable = decoded
            }
            if let url = bundle.url(forResource: "dict", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([Entry].self, from: data) {
                return Snapshot(entries: decoded, bigrams: bigramTable, unigrams: unigramTable)
            }
            return Snapshot(entries: [], bigrams: bigramTable, unigrams: unigramTable)
    }

    private func currentSnapshot() -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    // MARK: - 打分

    private func effectiveFreq(of entry: Entry) -> Double {
        // v9：加权生效次数封顶 userBoostCountCap——存储计数不限，但单个
        // 词被反复选中也不会把有效词频顶到失真（log 口径下本就饱和，
        // 封顶是硬保险）。冷启动无数据时与 v8 逐字一致。
        let count = min(userFreqCache[entry.word] ?? 0, Self.userBoostCountCap)
        return Double(entry.freq) + Double(count) * Self.userBoostPerSelection
    }

    /// log 概率口径打分：高频词约 -0.2，罕用字约 -2（与 simulate_engine.py 一致）
    private func wordScore(_ entry: Entry) -> Double {
        log10(effectiveFreq(of: entry) + 1) - Self.freqOffset
            + Self.lengthBonus * Double(entry.pinyin.count - 1)
    }

    // MARK: - K-best 词级 DP（直接在输入串上拼句）

    private struct Hypothesis {
        var score: Double
        var entries: [Entry]
    }

    /// bigram 转移分（似然比口径 + Katz 回退）：命中 = coef * (lp - LP_BASE)，
    /// lp = lpW*5/1000 - 5 ≈ log10 P(B|A)；未命中按 B 的真实一元概率回退
    /// lp_bo = max(-5, alpha + log10 P(B))（P(B) 查 unigrams.json，表里没有
    /// 的生僻词取下限 -5)，转移分 = coef * (lp_bo - LP_BASE)——口语搭配
    /// 缺失时 B 多为常用词、惩罚轻，垃圾路径拐进生僻词时惩罚重。
    /// bigram 表为空时静态部分恒 0（退化纯 unigram）。
    /// v9：静态分之上叠加个人组合覆盖层——用户自己反复上屏的 A->B
    /// 词对按 pairTransitionBonus*log10(1+min(c,100)) 加分，静态表
    /// 为空时个人项照常生效。与 simulate_engine.py 一致。
    /// v15 分层：原始计数 c(A,B)>=rawMinCount 且 uniRaw[A]>0 时优先按
    /// bigramCoef * (log10(c/uniRaw[A]) - LP_BASE) 打分（评估消融同一
    /// 公式）；否则走剪枝表命中/Katz 回退。个人组合覆盖层在两条路径
    /// 都叠加。与 simulate_engine.py 一致。
    private func transitionScore(from prev: Entry?, to entry: Entry,
                                 bigrams: [String: [String: BigramValue]],
                                 unigrams: [String: Int],
                                 raw: RawLayer?) -> Double {
        guard let prev else { return 0 }
        var score = 0.0
        if let raw, let c = raw.count(prev.word, entry.word), c >= Self.rawMinCount,
           let ua = raw.uniCount(prev.word) {
            score = Self.bigramCoef * (log10(Double(c) / Double(ua)) - Self.bigramLpBase)
        } else if !bigrams.isEmpty {
            if let value = bigrams[prev.word]?[entry.word] {
                score = Self.bigramCoef * (Double(value.lp) * 5.0 / 1000.0 - 5.0 - Self.bigramLpBase)
            } else {
                let lpBo: Double
                if let uw = unigrams[entry.word] {
                    lpBo = max(-5.0, Self.bigramBackoffAlpha + Double(uw) * 5.0 / 1000.0 - 5.0)
                } else {
                    lpBo = -5.0
                }
                score = Self.bigramCoef * (lpBo - Self.bigramLpBase)
            }
        }
        if let count = userPairCache[prev.word]?[entry.word], count > 0 {
            score += Self.pairTransitionBonus * log10(1 + Double(min(count, Self.pairCountCap)))
        }
        return score
    }

    /// 在 units 上做 K-best DP，table 是「拼接串/编码 -> 词条」索引。
    /// 返回按分数降序、文本去重的假设（优先全覆盖；无全覆盖时取最远可达位置）。
    private func kBest(units: [Character], table: [String: [Entry]],
                       bigrams: [String: [String: BigramValue]],
                       unigrams: [String: Int],
                       raw: RawLayer?) -> [(score: Double, entries: [Entry], covered: Int)] {
        let n = units.count
        guard n > 0 else { return [] }
        var hyps = [[Hypothesis]](repeating: [], count: n + 1)
        hyps[0] = [Hypothesis(score: 0, entries: [])]

        func prune(_ list: [Hypothesis]) -> [Hypothesis] {
            let sorted = list.sorted { $0.score > $1.score }
            var out: [Hypothesis] = []
            var seen = Set<String>()
            for hyp in sorted {
                let key = hyp.entries.map { $0.word }.joined(separator: "\u{1}")
                if seen.insert(key).inserted {
                    out.append(hyp)
                    if out.count >= Self.hypLimit { break }
                }
            }
            return out
        }

        for i in 0..<n where !hyps[i].isEmpty {
            if hyps[i].count > Self.hypLimit { hyps[i] = prune(hyps[i]) }
            let maxJ = min(n, i + Self.maxSpan)
            guard maxJ > i else { continue }
            for j in (i + 1)...maxJ {
                let key = String(units[i..<j])
                guard let entries = table[key] else { continue }
                for entry in entries {
                    let score = wordScore(entry)
                    for hyp in hyps[i] {
                        let transition = transitionScore(from: hyp.entries.last, to: entry, bigrams: bigrams, unigrams: unigrams, raw: raw)
                        hyps[j].append(Hypothesis(score: hyp.score + transition + score,
                                                  entries: hyp.entries + [entry]))
                    }
                }
                if hyps[j].count > Self.hypLimit * 3 { hyps[j] = prune(hyps[j]) }
            }
        }
        var end = n
        if hyps[n].isEmpty {
            end = (0...n).last { !hyps[$0].isEmpty } ?? 0
        }
        guard end > 0 else { return [] }
        return prune(hyps[end]).map { (score: $0.score, entries: $0.entries, covered: end) }
    }

    /// key 以 units 为前缀（且更长）的词条：未打完时的补全候选
    private func prefixEntries(units: String, keys: [String], table: [String: [Entry]]) -> [Entry] {
        // 二分找下界
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keys[mid] < units { lo = mid + 1 } else { hi = mid }
        }
        var out: [Entry] = []
        var scanned = 0
        var idx = lo
        while idx < keys.count && scanned < 400 {
            let key = keys[idx]
            guard key.hasPrefix(units) else { break }
            scanned += 1
            idx += 1
            if key == units { continue }
            if let entries = table[key] { out.append(contentsOf: entries) }
            if out.count >= 400 { break }
        }
        return out
    }

    /// key 以 units 为前缀（且更长）的全部词条（无 400 上限）：v7 读法代表
    /// 词要在全范围内按词频取最优——带上限的扫描按编码序取前段，会在够到
    /// 「现在」(9426924) 之前被 94263… 一段填满（实测教训，见
    /// simulate_engine.py 的 _prefix_entries_full）。全范围至多约 1 千个
    /// key / 2 千余条目，逐次扫描可接受。
    private func prefixEntriesFull(units: String, keys: [String], table: [String: [Entry]]) -> [Entry] {
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keys[mid] < units { lo = mid + 1 } else { hi = mid }
        }
        var out: [Entry] = []
        var idx = lo
        while idx < keys.count {
            let key = keys[idx]
            guard key.hasPrefix(units) else { break }
            idx += 1
            if key == units { continue }
            if let entries = table[key] { out.append(contentsOf: entries) }
        }
        return out
    }

    // MARK: - 候选构建

    /// v8 单字/短词保底块（T9 与 26 键共用）：整串最佳解码是单个词条时
    /// （打单字/短词场景）触发。块内顺序：最佳路径 -> 合并单字池前
    /// charPoolCap 个 -> 每个精确读法的最优补全词 -> 其余 DP 路径 ->
    /// 单字池余项。保底项用占位分保证整块排在首段词/原始补全之前、块内
    /// 即上述顺序。
    /// 合并单字池 = 全部精确读法（key 恰为已覆盖串的单音节条目）的单字
    /// 按 wordScore 统一排序（同字多条目取最高分）：v7 逐读法只出最优
    /// 单字，次优字（吧 是 ba 的 No.2）只能靠 DP 补满、名次脆弱；
    /// 26 键此前根本不走保底块，分组把单字路径并成一个幸存者，吧 被
    /// 把X补全词淹没。T9 音节补全字：已覆盖码是更长音节编码的真前缀
    /// 时（74 是 shi=744 的前缀），取全部补全音节中 wordScore 最高的
    /// 单字、扣 completionPenalty 后并入单字池——是 这类高频字由此
    /// 进候选，不为任何单字做特判。补全词仍按 v7 口径：全范围前缀
    /// 扫描、按首音节分组、纯词频取最优，轮转顺序按读法最优字得分。
    /// 返回整句解码文本（= 最佳路径文本）。与 simulate_engine.py 同一规则。
    private func singleWordBlock(units: [Character], covered: Int,
                                 results: [(score: Double, entries: [Entry], covered: Int)],
                                 table: [String: [Entry]], keys: [String], t9: Bool,
                                 add: (String, Double) -> Void,
                                 isSeen: (String) -> Bool) -> String {
        let best = results[0]
        let base = max(best.score + Self.sentenceBonus, Self.emitBaseMin)
        var blockCount = 0
        func emit(_ word: String) {
            guard blockCount < Self.singleBlockCap, !isSeen(word) else { return }
            add(word, base - Self.placementStep * Double(blockCount))
            blockCount += 1
        }
        let bestText = best.entries.map { $0.word }.joined()
        emit(bestText)
        let coveredKey = String(units[0..<covered])

        // (得分降序, 词字典序) 的确定性比较，与 Python 一致
        func better(_ entry: Entry, than cur: Entry?) -> Bool {
            guard let cur else { return true }
            let se = wordScore(entry), sc = wordScore(cur)
            return se > sc || (se == sc && entry.word < cur.word)
        }

        // 精确读法：key 恰为已覆盖串的单音节条目，按音节分组
        var exact: [String: [Entry]] = [:]
        for entry in table[coveredKey] ?? [] where entry.pinyin.count == 1 {
            exact[entry.pinyin[0], default: []].append(entry)
        }
        // 合并单字池：全部精确读法的单字按 wordScore 排序（同字取最高分）
        var pool: [String: Double] = [:]
        for entries in exact.values {
            for entry in entries where entry.word.count == 1 {
                let s = wordScore(entry)
                if pool[entry.word].map({ s > $0 }) ?? true {
                    pool[entry.word] = s
                }
            }
        }
        // T9 音节补全字：编码以已覆盖码为真前缀的音节 -> 最优单字扣惩罚并入池
        if t9 {
            var compChar: Entry?
            // 二分找下界：第一个严格大于 coveredKey 的 key
            var lo = 0, hi = keys.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if keys[mid] <= coveredKey { lo = mid + 1 } else { hi = mid }
            }
            var idx = lo
            while idx < keys.count {
                let key = keys[idx]
                guard key.hasPrefix(coveredKey) else { break }
                idx += 1
                if let entries = table[key] {
                    for entry in entries where entry.pinyin.count == 1 && entry.word.count == 1
                            && exact[entry.pinyin[0]] == nil {
                        if better(entry, than: compChar) { compChar = entry }
                    }
                }
            }
            if let compChar {
                let s = wordScore(compChar) - Self.completionPenalty
                if pool[compChar.word].map({ s > $0 }) ?? true {
                    pool[compChar.word] = s
                }
            }
        }
        let pooled = pool.sorted {
            $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
        }
        for (word, _) in pooled.prefix(Self.charPoolCap) { emit(word) }
        // 每读法最优补全词：全范围前缀扫描、纯词频取最优（不用 wordScore：
        // 其长度奖励会让长词压过常用短词，v7 实测教训）
        var compWord: [String: Entry] = [:]
        for entry in prefixEntriesFull(units: coveredKey, keys: keys, table: table) {
            guard let syllable = entry.pinyin.first else { continue }
            let f = log10(effectiveFreq(of: entry) + 1)
            if let cur = compWord[syllable] {
                let fc = log10(effectiveFreq(of: cur) + 1)
                if f > fc || (f == fc && entry.word < cur.word) {
                    compWord[syllable] = entry
                }
            } else {
                compWord[syllable] = entry
            }
        }
        var syllBest: [String: Entry] = [:]
        for (syllable, entries) in exact {
            var bestEntry: Entry?
            for entry in entries where better(entry, than: bestEntry) {
                bestEntry = entry
            }
            if let bestEntry { syllBest[syllable] = bestEntry }
        }
        let readings = syllBest.sorted {
            let sa = wordScore($0.value), sb = wordScore($1.value)
            return sa != sb ? sa > sb : $0.key < $1.key
        }
        for (syllable, _) in readings {
            if let comp = compWord[syllable] { emit(comp.word) }
        }
        // 其余 DP 路径（多段切分读法的整词、次优单字等）按分补满
        for result in results.dropFirst() {
            emit(result.entries.map { $0.word }.joined())
        }
        // 单字池余项最后补满
        for (word, _) in pooled.dropFirst(Self.charPoolCap) { emit(word) }
        return bestText
    }

    private func buildCandidates(units rawUnits: String, t9: Bool, snapshot snap: Snapshot) -> [String] {
        let units = Array(rawUnits)
        guard !units.isEmpty else { return hotWords() }
        let table = t9 ? snap.byCode : snap.byConcat
        let keys = t9 ? snap.codeKeys : snap.concatKeys
        let unitsString = rawUnits

        var scored: [(word: String, score: Double)] = []
        var seen = Set<String>()
        func add(_ word: String, _ score: Double) {
            if seen.insert(word).inserted { scored.append((word, score)) }
        }

        // 整句候选：K-best 后按「除最后一词外的全部词」分组取最优——同句
        // 仅尾词不同的变体（…打给你了/可/克/呢）只留最优一个，防尾词洪水
        // 挤占候选栏（v3 定版口径，与 simulate_engine.py 的 prefix 分组一致；
        // 旧版按最后两词分组会把尾部真不同的句子误并、且挡不住尾词洪水）
        let results = kBest(units: units, table: table, bigrams: snap.bigrams, unigrams: snap.unigrams, raw: snap.raw)
        var sentenceText: String?
        if let first = results.first, first.entries.count == 1 {
            // v8：最佳解码是单个词条 -> 单字/短词保底块（T9 与 26 键共用；
            // 多词整句不走这里，整句 Top1 与 v3 分组逻辑一字不变）
            sentenceText = singleWordBlock(units: units, covered: first.covered,
                                           results: results, table: table, keys: keys,
                                           t9: t9, add: add, isSeen: { seen.contains($0) })
        } else if !results.isEmpty {
            var groups: [String: (score: Double, entries: [Entry])] = [:]
            var groupOrder: [String] = []
            for result in results {
                let tail = result.entries.dropLast().map { $0.word }.joined(separator: "\u{1}")
                if let existing = groups[tail] {
                    if result.score > existing.score { groups[tail] = (result.score, result.entries) }
                } else {
                    groups[tail] = (result.score, result.entries)
                    groupOrder.append(tail)
                }
            }
            let diverse = groupOrder.compactMap { groups[$0] }
                .sorted { $0.score > $1.score }
                .prefix(8)
            for item in diverse {
                let text = item.entries.map { $0.word }.joined()
                if sentenceText == nil { sentenceText = text }
                add(text, item.score + Self.sentenceBonus)
            }
        }

        // 首段词候选：覆盖输入开头一段的词（逐词选时用）
        if units.count > 1 {
            for j in 1..<units.count {
                if let entries = table[String(units[0..<j])] {
                    for entry in entries { add(entry.word, wordScore(entry)) }
                }
            }
        }

        // 补全一：拼音/编码前缀（词还没打完）
        for entry in prefixEntries(units: unitsString, keys: keys, table: table) {
            add(entry.word, wordScore(entry) - 0.5)
        }

        // 补全二：以整句解码文本开头的更长词组（如 我想 -> 我想去/我想吃）
        if let text = sentenceText, let first = text.first, let bucket = snap.byFirstChar[first] {
            for entry in bucket where entry.word.hasPrefix(text) && entry.word != text {
                add(entry.word, log10(effectiveFreq(of: entry) + 1) - 0.3)
            }
        }

        // 头部：与 v8 逐字一致（前 maxCandidates 个，整句 DP/单字块/
        // 首段词/补全的全局排序结果）
        let head = scored
            .sorted { $0.score > $1.score }
            .prefix(Self.maxCandidates)
            .map { $0.word }
        // v9 全量可达：头部之后追加该输入的全部精确匹配条目——同词
        // 多条目取最高通道分、按有效分降序（同分按词字典序）；26 键
        // 再并入前缀补全全量（通道分 wordScore-0.5，与精确项合并
        // 排序）。低频词不在头部里，往后翻也必须翻得到。总量硬顶
        // maxTotalCandidates。与 simulate_engine.py 同一规则。
        var tailScores: [String: Double] = [:]
        for entry in table[unitsString] ?? [] {
            let s = wordScore(entry)
            if tailScores[entry.word].map({ s > $0 }) ?? true {
                tailScores[entry.word] = s
            }
        }
        if !t9 {
            for entry in prefixEntriesFull(units: unitsString, keys: keys, table: table) {
                let s = wordScore(entry) - 0.5
                if tailScores[entry.word].map({ s > $0 }) ?? true {
                    tailScores[entry.word] = s
                }
            }
        }
        let headSet = Set(head)
        let tail = tailScores
            .filter { !headSet.contains($0.key) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        var out = head
        for (word, _) in tail {
            if out.count >= Self.maxTotalCandidates { break }
            out.append(word)
        }
        return out
    }

    // MARK: - PinyinEngine

    func candidates(forT9 digits: String) -> [String] {
        let digits = digits.filter { $0.isNumber }
        guard !digits.isEmpty else { return hotWords() }
        guard let snap = currentSnapshot() else { return [] }
        return buildCandidates(units: digits, t9: true, snapshot: snap)
    }

    func candidates(forPinyin letters: String) -> [String] {
        let cleaned = letters.lowercased().filter { $0.isLetter }
        guard !cleaned.isEmpty else { return hotWords() }
        guard let snap = currentSnapshot() else { return [] }
        return buildCandidates(units: cleaned, t9: false, snapshot: snap)
    }

    func syllableHint(forT9 digits: String) -> String {
        let digits = digits.filter { $0.isNumber }
        guard let snap = currentSnapshot(),
              let best = kBest(units: Array(digits), table: snap.byCode, bigrams: snap.bigrams, unigrams: snap.unigrams, raw: snap.raw).first else { return digits }
        return hintText(best: best, units: digits)
    }

    func syllableHint(forPinyin letters: String) -> String {
        let cleaned = letters.lowercased().filter { $0.isLetter }
        guard let snap = currentSnapshot(),
              let best = kBest(units: Array(cleaned), table: snap.byConcat, bigrams: snap.bigrams, unigrams: snap.unigrams, raw: snap.raw).first else {
            return letters.lowercased()
        }
        return hintText(best: best, units: cleaned)
    }

    /// 组字显示：已覆盖部分显示音节切分，未覆盖的尾巴原样跟在后面
    private func hintText(best: (score: Double, entries: [Entry], covered: Int), units: String) -> String {
        let syllables = best.entries.flatMap { $0.pinyin }
        var hint = syllables.joined(separator: "'")
        if best.covered < units.count {
            let rest = String(units.dropFirst(best.covered))
            hint = hint.isEmpty ? rest : hint + "'" + rest
        }
        return hint
    }

    func recordSelection(_ word: String) {
        // v9 组合学习：与上一个上屏词构成词对时记组合计数（联想里
        // 点选的后继词也走 selectAssociation -> 这里，同样计数）；
        // 同词连选不记。计数同步落 App Group UserDefaults，重启不丢。
        if let last = lastCommittedWord, last != word {
            userPairCache[last, default: [:]][word] =
                min((userPairCache[last]?[word] ?? 0) + 1, Self.pairStoredCap)
            settings.recordPairSelection(prev: last, word: word)
        }
        lastCommittedWord = word
        userFreqCache[word, default: 0] += 1
        settings.recordWordSelection(word)
    }

    func associations(after word: String) -> [String] {
        guard let snap = currentSnapshot() else { return [] }
        var result: [String] = []
        // 1) bigram 后继词优先：真实语料里接在这个词后面的词，按联想分 sW
        //    降序（logDice；同分按词字典序，与 simulate_engine.py 同一
        //    确定性排序），最多 8 个。整词无后继时（如「我想」在语料里很少
        //    整词出现）回退到最长真后缀的后继表（我想→想），与 Python 一致。
        //    v9 起排序叠加个人覆盖层（见下方实现处注释）。
        var staticSuccessors = snap.bigrams[word]
        if staticSuccessors == nil, word.count > 1 {
            var rest = word.dropFirst()
            while !rest.isEmpty {
                if let found = snap.bigrams[String(rest)] { staticSuccessors = found; break }
                rest = rest.dropFirst()
            }
        }
        // v9 个人覆盖层：后继集合 = 静态后继 ∪ 个人后继（个人项只按
        // 被查词本身查 userPairCache，不做后缀回退；静态后继仍按上面
        // 的原规则解析，两层叠加不互相替换）。排序有效分 = 静态 sW
        // + 个人词对项 assocPairBonus*log10(1+min(c,100)) + 词频项
        // assocWordBonus*log10(1+min(选次,25))；个人后继（静态表里
        // 没有的）以 sW=0 参与。同分依次按 sW、词字典序定序，与
        // simulate_engine.py 同一规则。冷启动无用户数据时 bonus
        // 恒 0，排序与 v8 逐字一致。
        let personalSuccessors = userPairCache[word] ?? [:]
        if staticSuccessors != nil || !personalSuccessors.isEmpty {
            let staticTable = staticSuccessors ?? [:]
            var words = Set(staticTable.keys)
            words.formUnion(personalSuccessors.keys)
            var effScores: [String: (eff: Double, s: Int)] = [:]
            for next in words {
                let s = staticTable[next]?.s ?? 0
                var eff = Double(s)
                if let c = personalSuccessors[next], c > 0 {
                    eff += Self.assocPairBonus * log10(1 + Double(min(c, Self.pairCountCap)))
                }
                let n = userFreqCache[next] ?? 0
                if n > 0 {
                    eff += Self.assocWordBonus * log10(1 + Double(min(n, Self.userBoostCountCap)))
                }
                effScores[next] = (eff, s)
            }
            let ordered = words.sorted {
                let a = effScores[$0]!, b = effScores[$1]!
                if a.eff != b.eff { return a.eff > b.eff }
                if a.s != b.s { return a.s > b.s }
                return $0 < $1
            }
            for next in ordered.prefix(8) where next != word && !result.contains(next) {
                result.append(next)
            }
        }
        // 2) 词库前缀词组次之（以这个词开头的更长词组），最多 10 个。
        if let first = word.first, let bucket = snap.byFirstChar[first] {
            let matches = bucket
                .filter { $0.word.hasPrefix(word) && $0.word != word }
                .sorted { effectiveFreq(of: $0) > effectiveFreq(of: $1) }
                .prefix(10)
            for entry in matches where !result.contains(entry.word) {
                result.append(entry.word)
            }
        }
        // 3) 常用虚词补位最后：至少补到 8 个、至多到 已有数+4 与 14 的较小者，
        //    保证没有任何搭配数据的词上屏后联想栏也不空。
        let fillTarget = min(14, max(result.count + 4, 8))
        for fw in Self.functionWords where result.count < fillTarget && !result.contains(fw) {
            result.append(fw)
        }
        return result
    }

    // MARK: - 内部

    /// 无输入时的默认候选（高频问候语）
    private func hotWords() -> [String] {
        ["你好", "谢谢", "好的", "是", "不", "我", "你", "没问题", "可以", "请问"]
    }
}
