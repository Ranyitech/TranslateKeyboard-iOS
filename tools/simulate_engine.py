#!/usr/bin/env python3
"""按引擎逻辑（词级 K-best DP + bigram 转移分）模拟候选排序，与 Swift 实现
（Shared/LightPinyinEngine.swift）保持同一套常数与同一种剪枝顺序。

v7（T9 读法保底）：整串最佳解码是单个词条时（打单字/短词场景），候选块
改走「读法保底」——全码的每个单音节读法（gao/hao、xian/zhan 等同码多读）
各贡献其最优单字 + 最优补全词，轮转进入候选块前列；不再让 v3 分组把
所有单字路径并成一个幸存者、再被文本补全/首段词淹没（426 只剩「好」系、
9426 连「先」都打不出来的真因）。多词整句仍走 v3 分组逻辑，一字不变；
26 键路径不变。

v8（短码单字 + 词库音节表修复）：
- 词库侧：tools/generate_dict.py 的 SYLLABLES 白名单（build_full_dict.py
  的单一事实来源）此前系统性缺失 25 个标准音节（ne/she/liu/bo/po/lei/
  pei/nei/ze/zei/dei/miu/zhei/kei/tei/den/cei/len/lo/nun/nia/rua/fiao/
  biang/bong），注音校验把这些读音整段丢弃——呢 被错注 ni（63 下无 ne
  读法）、刘/社/设/流 等高频字根本不在词库、波/内/蛇/累 被错注。已补齐
  音节表并重建 dict.json（84,737 -> 86,884 条）。
- 引擎侧：单字/短词保底块改为 T9 与 26 键共用（26 键此前不走保底块，
  分组把单字路径并成一个幸存者，输入 ba 时 吧 被把X补全词淹没、24 个
  候选内缺失），且块内顺序改三段：合并单字池（全部精确读法的单字按
  wordScore 统一排序，不再逐读法只出最优一个——吧 是 ba 的次优字，
  v7 只能靠 DP 补满才出现、名次脆弱）-> 每读法最优补全词 -> 其余 DP
  路径 -> 单字池余项。T9 另设「音节补全字」：输入码是更长音节编码的
  前缀时（74 是 shi=744 的前缀），取全部补全音节中得分最高的单字、
  扣 COMPLETION_PENALTY 后并入单字池——是 这类高频字由此进候选，
  不为任何单字做特判。

v9（候选全量可达 + 用户动态调频强化）：
- 全量可达：候选头部保持 v8 的 24 个不变，其后追加该输入的全部精确
  匹配条目（编码/全拼与输入完全一致的词和字，同词多条目取最高分，
  按有效分降序、同分按词字典序）；26 键再追加前缀补全全量（通道分
  wordScore-0.5，与精确项合并排序）。总量硬顶 MAX_TOTAL_CANDIDATES
  =5000。UI 侧（KeyboardViewController）对全量列表做 60 个一批的
  横滑懒加载，不一次性建几百个按钮。
- 动态调频：选词计数（user_freq）此前只进 DP/单字块/补全/联想前缀
  词四条通道；v9 补齐到全部通道——精确匹配全量列表与单字块本就按
  有效分（基础分+用户加权）排序，联想的 bigram 后继排序新增用户项
  （见下）。加权生效次数封顶 USER_BOOST_COUNT_CAP=25（防单个词被
  点爆把排序顶穿）。
- 组合学习（个人 bigram 覆盖层）：record_selection 记录相邻上屏词对
  A->B 的计数（user_pairs，含在联想里点选的后继词）。DP 转移分在
  静态分之上叠加 PAIR_TRANSITION_BONUS*log10(1+min(c,100))；联想
  后继排序的有效分 = 静态 sW + ASSOC_PAIR_BONUS*log10(1+min(c,100))
  + ASSOC_WORD_BONUS*log10(1+min(词选次,25))，个人后继（静态表里
  没有的）以 sW=0 进并集参与排序。个人项只按被查词本身查（不做
  后缀回退），静态后继仍按原规则解析，两层叠加不互相替换。
  冷启动（无用户数据）时所有 bonus 恒 0，排序与 v8 逐字一致。

v15（A 的一半：bigram 扩表 + 紧凑二进制）：
- 数据换 tkdata.tkb（tools/build_tkb.py 打包）：词库/剪枝表/一元表与
  新增的「原始计数层」同装一个二进制文件，加载走偏移读数组、不再
  解析 11MB JSON。原始计数层 = 与 build_bigrams.count_texts 同口径的
  语料原始词对计数，只收 count>=2（129.6 万对；v3 剪枝表只剩 30.4 万）。
- 转移分分层：原始计数 c(A,B)>=2 且 uniRaw[A]>0 时
  score = COEF*(log10(c/uniRaw[A]) - LP_BASE)（与评估轮消融原型同一
  公式、同一数据，消融实测口语 26 键 Top1 53.4%->67.8%）；否则走
  v3 剪枝表命中/Katz 回退原逻辑。个人组合覆盖层（v9）在两条路径上
  都叠加（消融原型命中原始计数时漏叠个人项——冷启动无数据、无影响，
  生产统一叠加以保 v9 语义）。联想后继仍只用剪枝表（消融未动联想，
  不扩大改动面）。
- --json 可强制走旧 JSON 路径复现基线；默认 tkdata.tkb 存在即用它。

用法:
  python3 tools/simulate_engine.py [--coef 0.8] [--check] [--json]
    --coef  bigram 转移系数（默认读 BIGRAM_COEF 常量）
    --check 跑验收：5 句 Top1/Top5 断言 + 4 个联想示例，打印 PASS/FAIL
默认对 Shared/dict.json + Shared/bigrams.json 跑 5 个整句例子（26 键 + T9）。
"""
import argparse
import json
import math
import os
import struct

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


# ---------------------------------------------------------------------------
# tkdata.tkb 加载（格式见 tools/build_tkb.py 的 docstring；与 Swift
# LightPinyinEngine 的 TkbLoader 读同一格式、解出逐项一致的数据）
# ---------------------------------------------------------------------------

def _read_pool(data, off):
    (n,) = struct.unpack_from("<I", data, off)
    offsets = struct.unpack_from(f"<{n + 1}I", data, off + 4)
    base = off + 4 + 4 * (n + 1)
    return [data[base + offsets[i]:base + offsets[i + 1]].decode("utf-8")
            for i in range(n)]


def _read_varint(data, pos):
    result = 0
    shift = 0
    while True:
        b = data[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not b & 0x80:
            return result, pos
        shift += 7


def load_tkb(path):
    """返回 dict(entries, bigrams, unigrams, raw_bigrams, uni_raw,
    char_pairs)，结构与 Engine 旧 JSON 路径的成员逐项对应。"""
    with open(path, "rb") as f:
        data = f.read()
    assert data[:4] == b"TKBD", "bad magic"
    _ver, nsec = struct.unpack_from("<HH", data, 4)
    secs = []
    for i in range(nsec):
        off, ln = struct.unpack_from("<II", data, 8 + 8 * i)
        secs.append((off, ln))

    words = _read_pool(data, secs[0][0])
    syllables = _read_pool(data, secs[1][0])

    off = secs[2][0]
    (n_entries,) = struct.unpack_from("<I", data, off)
    pos = off + 4
    entries = []
    for _ in range(n_entries):
        wid_, freq, nsyl = struct.unpack_from("<IIB", data, pos)
        pos += 9
        syl = []
        for _ in range(nsyl):
            (s,) = struct.unpack_from("<H", data, pos)
            pos += 2
            syl.append(syllables[s])
        entries.append({"word": words[wid_], "pinyin": syl, "freq": freq})

    off = secs[3][0]
    unigrams = {}
    for i, w in enumerate(words):
        (v,) = struct.unpack_from("<H", data, off + 2 * i)
        if v:
            unigrams[w] = v
    off = secs[4][0]
    uni_raw = {}
    for i, w in enumerate(words):
        (v,) = struct.unpack_from("<I", data, off + 4 * i)
        if v:
            uni_raw[w] = v

    def read_index(sec_off):
        (na,) = struct.unpack_from("<I", data, sec_off)
        idx = []
        for i in range(na):
            aid, roff, cnt = struct.unpack_from("<III", data, sec_off + 4 + 12 * i)
            idx.append((aid, roff, cnt))
        return na, idx

    off = secs[5][0]
    na, idx = read_index(off)
    rec_base = off + 4 + 12 * na
    bigrams = {}
    for aid, roff, cnt in idx:
        pairs = {}
        for k in range(cnt):
            bid, lpw, sw = struct.unpack_from("<IHH", data, rec_base + 8 * (roff + k))
            pairs[words[bid]] = (lpw, sw)
        bigrams[words[aid]] = pairs

    off = secs[6][0]
    na, idx = read_index(off)
    blob_base = off + 4 + 12 * na
    raw_bigrams = {}
    for aid, roff, cnt in idx:
        pos = blob_base + roff
        pairs = {}
        prev = 0
        for _ in range(cnt):
            delta, pos = _read_varint(data, pos)
            c, pos = _read_varint(data, pos)
            prev += delta
            pairs[words[prev]] = c
        raw_bigrams[words[aid]] = pairs

    char_pairs = {}
    off, ln = secs[7]
    if ln:
        (npairs,) = struct.unpack_from("<I", data, off)
        for i in range(npairs):
            key, c = struct.unpack_from("<II", data, off + 4 + 8 * i)
            char_pairs[(chr(key // 100000), chr(key % 100000))] = c

    return {"entries": entries, "bigrams": bigrams, "unigrams": unigrams,
            "raw_bigrams": raw_bigrams, "uni_raw": uni_raw,
            "char_pairs": char_pairs}

# 打分常数（与 Swift LightPinyinEngine 保持一致，改一处须同步另一处）
FREQ_OFFSET = 3.2
B_LEN = 0.15          # 超出首音节外每多一个音节的奖励
SENTENCE_BONUS = 3.0   # v3 定版（调参：补偿整句转移拖拽，保整句候选居前）
# bigram 转移分（条件 log 概率的「似然比」口径，见 build_bigrams.py）：每对存
# 两个权重。lpW = clamp(1000*(log10 P(B|A) + 5)/5, 1, 1000)；命中转移分 =
# COEF * (lp - LP_BASE)，其中 lp = lpW*5/1000 - 5 ≈ log10 P(B|A)，
# LP_BASE 是背景转移基线：高于基线的真搭配加分、低于基线的减分，句子总分
# 不随词数系统性下沉（纯 lp 累加会把整句压到单词候选之下，实测教训）。
# 未命中走 Katz 回退：lp_bo = max(-5, BACKOFF_ALPHA + log10 P_unigram(B))，
# P(B) 是 build_bigrams.py 输出的真实语料一元概率（unigrams.json，与 lpW
# 同一编码；注意 dict.json 的 freq 是 jieba 词频的 log 压缩值，占比不等于
# 概率，不能拿来算回退——实测教训）。新闻/NLI 语料里没有的口语搭配
# （这个→文件、发→给）B 都是常用词、回退惩罚轻；垃圾路径拐进生僻词时
# B 生僻、惩罚重。一刀切固定 MISSING 值会把口语句子整段拖垮（实测教训）。
# 联想排序用 sW（logDice）。bigram 表为空时转移分恒 0（退化纯 unigram）。
# 联想查后继时若整词无后继（如「我想」jieba 很少整词出现），回退到最长真后缀
# （我想→想）的后继表——与 Swift 侧同一规则。
BIGRAM_COEF = 0.25
LP_BASE = -2.0
BACKOFF_ALPHA = -0.2
MAX_CANDIDATES = 24
MAX_SPAN = 24         # 一个词的拼音串/编码最长字符数
HYP_LIMIT = 24        # DP 每个位置保留的假设数（v3 由 12 放宽：T9 近分假设多，窄束易误杀正解）
# v7 T9 读法保底块：保底块最多占 12 个候选位；保底项用占位分（自最佳路径
# 分+SENTENCE_BONUS 与 EMIT_BASE_MIN 取大者起、每位递减 PLACEMENT_STEP），
# 保证整块排在首段词/原始补全（最高约 2.7）之前、块内顺序即轮转顺序。
SINGLE_BLOCK_CAP = 12
EMIT_BASE_MIN = 3.0
PLACEMENT_STEP = 0.01
# v8 单字块：合并单字池先出前 CHAR_POOL_CAP 个（其余在 DP 补满之后再出）；
# T9 音节补全字（输入码是更长音节编码的前缀时，如 74->shi 的是）扣
# COMPLETION_PENALTY 后并入单字池参与排序。
CHAR_POOL_CAP = 5
COMPLETION_PENALTY = 0.12
# v9 全量可达 + 动态调频（与 Swift LightPinyinEngine / KeyboardSettings
# 保持一致，改一处须同步另一处）
MAX_TOTAL_CANDIDATES = 5000   # 候选总量硬顶（头部仍是 MAX_CANDIDATES=24）
USER_BOOST_PER_SELECTION = 800.0  # 选词加权：每次选中给有效词频 +800
USER_BOOST_COUNT_CAP = 25     # 词频加权生效次数上限（防爆）
PAIR_COUNT_CAP = 100          # 组合计数在 bonus 公式里的生效上限
PAIR_STORED_CAP = 1000        # 组合计数存储上限（与 KeyboardSettings 一致）
PAIR_TRANSITION_BONUS = 0.6   # DP 转移个人项：+0.6*log10(1+min(c,100))，最高约 +1.20
ASSOC_PAIR_BONUS = 500.0      # 联想后继个人项（sW 尺度 1..1000）：+500*log10(1+min(c,100))
ASSOC_WORD_BONUS = 60.0       # 联想后继词频项：+60*log10(1+min(词选次,25))
# v15 原始计数层：语料原始词对计数 >= 此阈值时直接按 log10(c/uniRaw[A])
# 打分（评估消融口径），否则回退剪枝表/Katz。与 Swift 同名常数一致。
RAW_MIN_COUNT = 2

FUNCTION_WORDS = ["的", "了", "是", "在", "和", "也", "都", "就",
                  "不", "没", "很", "吧", "吗", "呢", "给", "跟",
                  "把", "被", "从", "到", "对", "让", "向", "为"]

T9 = {}
for letters, d in [("abc", "2"), ("def", "3"), ("ghi", "4"), ("jkl", "5"),
                   ("mno", "6"), ("pqrs", "7"), ("tuv", "8"), ("wxyz", "9")]:
    for ch in letters:
        T9[ch] = d


def t9code(pinyin):
    return "".join(T9[c] for syl in pinyin for c in syl)


class Engine:
    def __init__(self, dict_path, bigram_path=None, unigram_path=None,
                 coef=BIGRAM_COEF, lp_base=LP_BASE, backoff_alpha=BACKOFF_ALPHA,
                 hyp_limit=None, sentence_bonus=None, group_tail=2, diverse=8,
                 group_mode="prefix", tkb_path=None):
        self.backoff_alpha = backoff_alpha
        self.hyp_limit = hyp_limit if hyp_limit is not None else HYP_LIMIT
        self.sentence_bonus = (sentence_bonus if sentence_bonus is not None
                               else SENTENCE_BONUS)
        self.group_tail = group_tail
        self.diverse = diverse
        self.group_mode = group_mode
        # v15 原始计数层（tkb 才有；JSON 路径为空 dict，转移分退化 v3 口径）
        self.raw_bigrams = {}
        self.uni_raw = {}
        self.char_pairs = {}
        if tkb_path:
            bundle = load_tkb(tkb_path)
            self.entries = bundle["entries"]
            self.unigrams = bundle["unigrams"]
            self.bigrams = bundle["bigrams"]
            self.raw_bigrams = bundle["raw_bigrams"]
            self.uni_raw = bundle["uni_raw"]
            self.char_pairs = bundle["char_pairs"]
            self.coef = coef
            self.lp_base = lp_base
            self._finish_init()
            return
        self.entries = json.load(open(dict_path, encoding="utf-8"))
        # unigrams: {词: lpW}（真实语料一元 log 概率，与 lpW 同一编码）
        self.unigrams = {}
        if unigram_path and os.path.exists(unigram_path):
            self.unigrams = json.load(open(unigram_path, encoding="utf-8"))
        # bigrams: {A: {B: (lpW, sW)}}
        self.bigrams = {}
        if bigram_path and os.path.exists(bigram_path):
            raw = json.load(open(bigram_path, encoding="utf-8"))
            self.bigrams = {a: {b: (lpw, sw) for b, lpw, sw in pairs}
                            for a, pairs in raw.items()}
        self.coef = coef
        self.lp_base = lp_base
        self._finish_init()

    def _finish_init(self):
        self.by_concat = {}
        self.by_code = {}
        self.by_first_char = {}
        for e in self.entries:
            concat = "".join(e["pinyin"])
            self.by_concat.setdefault(concat, []).append(e)
            self.by_code.setdefault(t9code(e["pinyin"]), []).append(e)
            if len(e["word"]) >= 2:
                self.by_first_char.setdefault(e["word"][0], []).append(e)
        self.concat_keys = sorted(self.by_concat)
        self.code_keys = sorted(self.by_code)
        # v9 用户动态数据（对应 Swift 的 userFreqCache / userPairCache，
        # 持久化在 App Group UserDefaults；冷启动为空，排序与 v8 一致）
        self.user_freq = {}
        self.user_pairs = {}
        self._last_word = None

    def effective_freq(self, e):
        """有效词频 = 基础词频 + 选词加权（生效次数封顶，与 Swift 一致）。"""
        boost = min(self.user_freq.get(e["word"], 0), USER_BOOST_COUNT_CAP)
        return e["freq"] + boost * USER_BOOST_PER_SELECTION

    def word_score(self, e):
        return math.log10(self.effective_freq(e) + 1) - FREQ_OFFSET \
            + B_LEN * (len(e["pinyin"]) - 1)

    def record_selection(self, word):
        """记录一次上屏选词（与 Swift recordSelection 同一规则）：词计数
        +1；与上一个上屏词构成词对时组合计数 +1（联想里点选的后继词
        也走这里）。同词连选不记词对。"""
        if self._last_word is not None and self._last_word != word:
            pairs = self.user_pairs.setdefault(self._last_word, {})
            pairs[word] = min(pairs.get(word, 0) + 1, PAIR_STORED_CAP)
        self._last_word = word
        self.user_freq[word] = self.user_freq.get(word, 0) + 1

    def reset_user_data(self):
        self.user_freq = {}
        self.user_pairs = {}
        self._last_word = None

    def _layer2_score(self, prev_word, next_word):
        """v3 剪枝表口径：命中 = COEF*(lp - LP_BASE)，lp = lpW*5/1000 - 5；
        未命中按 B 的真实一元概率 Katz 回退。剪枝表为空时恒 0。"""
        if not self.bigrams:
            return 0.0
        pair = self.bigrams.get(prev_word, {}).get(next_word)
        if pair is None:
            uw = self.unigrams.get(next_word)
            if uw is None:
                lp_bo = -5.0
            else:
                lp_bo = max(-5.0, self.backoff_alpha + uw * 5.0 / 1000.0 - 5.0)
            return self.coef * (lp_bo - self.lp_base)
        lpw, _sw = pair
        return self.coef * (lpw * 5.0 / 1000.0 - 5.0 - self.lp_base)

    def transition(self, prev_word, next_word):
        """bigram 转移分（似然比口径 + Katz 回退）：命中 = COEF * (lp - LP_BASE)，
        lp = lpW*5/1000 - 5 ≈ log10 P(B|A)；未命中按 B 的真实一元概率回退
        lp_bo = max(-5, BACKOFF_ALPHA + log10 P(B))（P(B) 查 unigrams.json，
        表里没有的生僻词直接取下限 -5)，转移分 = COEF * (lp_bo - LP_BASE)。
        句首无转移分；bigram 表为空时静态部分恒 0。
        v9：静态分之上叠加个人组合覆盖层——用户自己反复上屏的 A->B
        词对按 PAIR_TRANSITION_BONUS*log10(1+min(c,100)) 加分，静态表
        为空时个人项照常生效。
        v15：原始计数层优先——c(A,B)>=RAW_MIN_COUNT 且 uniRaw[A]>0 时
        score = COEF*(log10(c/uniRaw[A]) - LP_BASE)（评估消融同一公式）；
        否则走 _layer2_score。个人项在两条路径都叠加（见文件头 v15 注）。"""
        if prev_word is None:
            return 0.0
        score = 0.0
        if self.bigrams or self.raw_bigrams:
            c = self.raw_bigrams.get(prev_word, {}).get(next_word)
            ua = self.uni_raw.get(prev_word, 0)
            if c is not None and c >= RAW_MIN_COUNT and ua > 0:
                score = self.coef * (math.log10(c / ua) - self.lp_base)
            else:
                score = self._layer2_score(prev_word, next_word)
        c = self.user_pairs.get(prev_word, {}).get(next_word, 0)
        if c > 0:
            score += PAIR_TRANSITION_BONUS * math.log10(1 + min(c, PAIR_COUNT_CAP))
        return score

    @staticmethod
    def _prune(lst, k):
        # 按词序列去重（同一词的不同读音条目视为同一假设，与 v3 口径一致）
        lst = sorted(lst, key=lambda x: -x[0])
        out, seen = [], set()
        for item in lst:
            key = tuple(e["word"] for e in item[1])
            if key in seen:
                continue
            seen.add(key)
            out.append(item)
            if len(out) >= k:
                break
        return out

    def _dp(self, units, table):
        """K-best 词级 DP（剪枝顺序与 Swift 一致）：返回 ([(分数, [词条])], 覆盖长)，
        优先全覆盖；无全覆盖时返回覆盖最长位置的 K-best。"""
        n = len(units)
        K = self.hyp_limit
        hyps = [[] for _ in range(n + 1)]  # hyps[i] = [(score, entries_tuple)]
        hyps[0] = [(0.0, ())]
        for i in range(n):
            if not hyps[i]:
                continue
            if len(hyps[i]) > K:
                hyps[i] = self._prune(hyps[i], K)
            for j in range(i + 1, min(n, i + MAX_SPAN) + 1):
                entries = table.get(units[i:j])
                if not entries:
                    continue
                for e in entries:
                    ws = self.word_score(e)
                    for s, path in hyps[i]:
                        prev = path[-1]["word"] if path else None
                        cand = (s + self.transition(prev, e["word"]) + ws,
                                path + (e,))
                        hyps[j].append(cand)
                if len(hyps[j]) > K * 3:
                    hyps[j] = self._prune(hyps[j], K)
        end = n
        if not hyps[n]:
            end = max((k for k in range(n + 1) if hyps[k]), default=0)
        if end == 0:
            return [], 0
        out, seen_text = [], set()
        for s, path in self._prune(hyps[end], K):
            text = "".join(e["word"] for e in path)
            if text not in seen_text:
                seen_text.add(text)
                out.append((s, list(path)))
        return out, end

    def _prefix_entries(self, units, keys, table):
        """key 以 units 为前缀（且更长）的条目，用于未打完时的补全。"""
        import bisect
        lo = bisect.bisect_left(keys, units)
        out = []
        for k in keys[lo:lo + 400]:
            if not k.startswith(units):
                break
            if k == units:
                continue
            out.extend(table[k])
            if len(out) >= 400:
                break
        return out

    def _prefix_entries_full(self, units, keys, table):
        """key 以 units 为前缀（且更长）的全部条目（无 400 上限）：v7 读法
        代表词要在全范围内按词频取最优——带上限的扫描按编码序取前 400 条，
        会在够到「现在」(9426924) 之前就被 94263… 一段填满（实测教训）。
        实测全范围至多约 1 千个 key / 2 千余条目，逐次扫描可接受。"""
        import bisect
        lo = bisect.bisect_left(keys, units)
        out = []
        for k in keys[lo:]:
            if not k.startswith(units):
                break
            if k == units:
                continue
            out.extend(table[k])
        return out

    def _single_word_block(self, units, covered, kbest, table, keys, add, seen, t9):
        """v8 单字/短词保底块（T9 与 26 键共用）：整串最佳解码是单个词条时
        （打单字/短词场景）触发。块内顺序：最佳路径 -> 合并单字池前
        CHAR_POOL_CAP 个 -> 每个精确读法的最优补全词 -> 其余 DP 路径 ->
        单字池余项。保底项用占位分保证整块排在首段词/原始补全之前、块内
        即上述顺序。
        合并单字池 = 全部精确读法（key 恰为已覆盖串的单音节条目）的单字
        按 wordScore 统一排序（同字多条目取最高分）：v7 逐读法只出最优
        单字，次优字（吧 是 ba 的 No.2）只能靠 DP 补满、名次脆弱；
        26 键此前根本不走保底块，分组把单字路径并成一个幸存者，吧 被
        把X补全词淹没。T9 音节补全字：已覆盖码是更长音节编码的真前缀
        时（74 是 shi=744 的前缀），取全部补全音节中 wordScore 最高的
        单字、扣 COMPLETION_PENALTY 后并入单字池——是 这类高频字由此
        进候选，不为任何单字做特判。补全词仍按 v7 口径：全范围前缀
        扫描、按首音节分组、纯词频取最优，轮转顺序按读法最优字得分。
        返回整句解码文本（= 最佳路径文本）。与 Swift 同一规则。"""
        best_score, best_entries = kbest[0]
        base = max(best_score + self.sentence_bonus, EMIT_BASE_MIN)
        block = []

        def emit(word):
            if len(block) >= SINGLE_BLOCK_CAP or word in seen:
                return
            add(word, base - PLACEMENT_STEP * len(block))
            block.append(word)

        best_text = "".join(e["word"] for e in best_entries)
        emit(best_text)
        covered_key = units[:covered]

        def better(e, cur):
            # (得分降序, 词字典序) 的确定性比较，与 Swift 一致
            if cur is None:
                return True
            se, sc = self.word_score(e), self.word_score(cur)
            return se > sc or (se == sc and e["word"] < cur["word"])

        # 精确读法：key 恰为已覆盖串的单音节条目，按音节分组
        exact = {}
        for e in table.get(covered_key, ()):
            if len(e["pinyin"]) == 1:
                exact.setdefault(e["pinyin"][0], []).append(e)
        # 合并单字池：全部精确读法的单字按 wordScore 排序
        pool = {}
        for entries in exact.values():
            for e in entries:
                if len(e["word"]) == 1:
                    s = self.word_score(e)
                    if e["word"] not in pool or s > pool[e["word"]]:
                        pool[e["word"]] = s
        # T9 音节补全字：编码以已覆盖码为真前缀的音节 -> 最优单字扣惩罚并入池
        if t9:
            comp_char = None
            import bisect
            lo = bisect.bisect_right(keys, covered_key)
            for k in keys[lo:]:
                if not k.startswith(covered_key):
                    break
                for e in table[k]:
                    if len(e["pinyin"]) == 1 and len(e["word"]) == 1 \
                            and e["pinyin"][0] not in exact:
                        if better(e, comp_char):
                            comp_char = e
            if comp_char is not None:
                s = self.word_score(comp_char) - COMPLETION_PENALTY
                w = comp_char["word"]
                if w not in pool or s > pool[w]:
                    pool[w] = s
        pooled = sorted(pool.items(), key=lambda kv: (-kv[1], kv[0]))
        for w, _s in pooled[:CHAR_POOL_CAP]:
            emit(w)
        # 每读法最优补全词：全范围前缀扫描按首音节分组、按有效词频取
        # 最优（不用 wordScore——其长度奖励会让长词压过常用短词，v7
        # 实测教训；v9 起与 Swift 对齐用 effectiveFreq，冷启动时与裸
        # 词频一致）
        def better_comp(e, cur):
            if cur is None:
                return True
            fe = math.log10(self.effective_freq(e) + 1)
            fc = math.log10(self.effective_freq(cur) + 1)
            return fe > fc or (fe == fc and e["word"] < cur["word"])

        comp_word = {}
        for e in self._prefix_entries_full(covered_key, keys, table):
            if not e["pinyin"]:
                continue
            s = e["pinyin"][0]
            if better_comp(e, comp_word.get(s)):
                comp_word[s] = e
        syll_best = {}
        for s, entries in exact.items():
            best_e = None
            for e in entries:
                if better(e, best_e):
                    best_e = e
            syll_best[s] = best_e
        readings = sorted(syll_best.items(),
                          key=lambda kv: (-self.word_score(kv[1]), kv[0]))
        for syllable, _char_entry in readings:
            comp = comp_word.get(syllable)
            if comp is not None:
                emit(comp["word"])
        # 其余 DP 路径（多段切分读法的整词、次优单字等）按分补满
        for _score, entries in kbest[1:]:
            emit("".join(e["word"] for e in entries))
        # 单字池余项最后补满
        for w, _s in pooled[CHAR_POOL_CAP:]:
            emit(w)
        return best_text

    def candidates(self, units, mode):
        table = self.by_code if mode == "t9" else self.by_concat
        keys = self.code_keys if mode == "t9" else self.concat_keys
        scored = []
        seen = set()

        def add(word, score):
            if word not in seen:
                seen.add(word)
                scored.append((word, score))

        kbest, covered = self._dp(units, table)
        sentence_text = None
        if kbest and len(kbest[0][1]) == 1:
            # v8：最佳解码是单个词条 -> 单字/短词保底块（T9 与 26 键共用；
            # 多词整句不走这里，仍走 v3 分组逻辑）
            sentence_text = self._single_word_block(units, covered, kbest,
                                                    table, keys, add, seen,
                                                    mode == "t9")
        else:
            # 整句候选多样性：按最后两个词分组取最优，避免同尾变体挤满候选栏
            groups = {}
            for score, entries in kbest:
                words = [e["word"] for e in entries]
                if self.group_mode == "prefix":
                    # 按「除最后一词外的全部词」分组：同句仅尾词不同的变体
                    # （打给你了/可/克/呢…）只留最优一个，防尾词洪水挤占候选栏
                    key = tuple(words[:-1])
                else:
                    key = tuple(words[-self.group_tail:])
                if key not in groups or score > groups[key][0]:
                    groups[key] = (score, words)
            diverse = sorted(groups.values(), key=lambda x: -x[0])[:self.diverse]
            for score, words in diverse:
                text = "".join(words)
                if sentence_text is None:
                    sentence_text = text
                add(text, score + self.sentence_bonus)
        # 首段词候选：key 恰为 units 前缀的条目
        for j in range(1, len(units)):
            for e in table.get(units[:j], ()):
                add(e["word"], self.word_score(e))
        # 补全：key 以 units 为前缀的更长词
        for e in self._prefix_entries(units, keys, table):
            add(e["word"], self.word_score(e) - 0.5)
        # 文本补全：以整句解码文本开头的更长词组（v9 起与 Swift 对齐
        # 用 effectiveFreq，冷启动时与裸词频一致）
        if sentence_text:
            for e in self.by_first_char.get(sentence_text[0], ()):
                if e["word"].startswith(sentence_text) and e["word"] != sentence_text:
                    add(e["word"], math.log10(self.effective_freq(e) + 1) - 0.3)
        scored.sort(key=lambda x: -x[1])
        head = [w for w, _ in scored[:MAX_CANDIDATES]]
        # v9 全量可达：头部（前 MAX_CANDIDATES）与 v8 逐字一致，其后追加
        # 该输入的全部精确匹配条目——同词多条目取最高通道分、按有效分
        # 降序（同分按词字典序）；26 键再并入前缀补全全量（通道分
        # wordScore-0.5，与精确项合并排序）。总量硬顶 5000。
        head_set = set(head)
        tail_scores = {}
        for e in table.get(units, ()):
            s = self.word_score(e)
            if e["word"] not in tail_scores or s > tail_scores[e["word"]]:
                tail_scores[e["word"]] = s
        if mode != "t9":
            for e in self._prefix_entries_full(units, keys, table):
                s = self.word_score(e) - 0.5
                if e["word"] not in tail_scores or s > tail_scores[e["word"]]:
                    tail_scores[e["word"]] = s
        tail = sorted(((w, s) for w, s in tail_scores.items()
                       if w not in head_set),
                      key=lambda kv: (-kv[1], kv[0]))
        out = head + [w for w, _ in tail]
        return out[:MAX_TOTAL_CANDIDATES]

    def associations(self, word):
        """上屏联想（与 Swift 一致）：bigram 后继 > 词库前缀词组 > 虚词补位。
        v9：后继排序叠加个人覆盖层——有效分 = 静态 sW + 个人词对项
        ASSOC_PAIR_BONUS*log10(1+min(c,100)) + 词频项 ASSOC_WORD_BONUS*
        log10(1+min(选次,25))；个人后继（静态表里没有的）以 sW=0 进
        并集。个人项只按被查词本身查 user_pairs（不做后缀回退），静态
        后继仍按原规则（整词->最长真后缀）解析，两层叠加不互相替换。
        冷启动无用户数据时 bonus 恒 0，排序与 v8 逐字一致。"""
        result = []
        succ = self.bigrams.get(word, {})
        if not succ:
            # 整词无后继时回退到最长真后缀的后继表（我想→想），与 Swift 一致
            for i in range(1, len(word)):
                if word[i:] in self.bigrams:
                    succ = self.bigrams[word[i:]]
                    break
        personal = self.user_pairs.get(word, {})

        def eff_key(b):
            sw = succ.get(b, (0, 0))[1]
            c = personal.get(b, 0)
            eff = sw
            if c > 0:
                eff += ASSOC_PAIR_BONUS * math.log10(1 + min(c, PAIR_COUNT_CAP))
            n = self.user_freq.get(b, 0)
            if n > 0:
                eff += ASSOC_WORD_BONUS * math.log10(
                    1 + min(n, USER_BOOST_COUNT_CAP))
            return (-eff, -sw, b)

        union = list(dict.fromkeys(list(succ.keys()) + list(personal.keys())))
        for b in sorted(union, key=eff_key)[:8]:
            if b != word and b not in result:
                result.append(b)
        bucket = self.by_first_char.get(word[0], []) if word else []
        matches = [e for e in bucket
                   if e["word"].startswith(word) and e["word"] != word]
        # 前缀词组按有效词频排（与 Swift 的 effectiveFreq 口径一致，
        # 冷启动时与裸词频一致）
        matches.sort(key=lambda e: -self.effective_freq(e))
        for e in matches[:10]:
            if e["word"] not in result:
                result.append(e["word"])
        fill_target = min(14, max(len(result) + 4, 8))
        for fw in FUNCTION_WORDS:
            if len(result) >= fill_target:
                break
            if fw not in result:
                result.append(fw)
        return result


EXAMPLES = [
    ("我想去机场多少钱", "wo xiang qu ji chang duo shao qian"),
    ("今天天气怎么样", "jin tian tian qi zen me yang"),
    ("我们明天上午开会", "wo men ming tian shang wu kai hui"),
    ("这个文件我已经发给你了", "zhe ge wen jian wo yi jing fa gei ni le"),
    ("晚上一起吃饭吧", "wan shang yi qi chi fan ba"),
]
ASSOC_WORDS = ["我想", "我们", "今天", "晚上"]
# 验收口径（v7）：(句子, 要求) top1=双模式 Top1 精确；top5=双模式 Top5 含
# 精确句；top2_26key=仅 26 键 Top2 含精确句（文件句 T9 是 v3 既有的数据
# 上限，只守 26 键名次，见 deploy_state v3 段）
CHECKS = [
    ("我想去机场多少钱", "top1"),
    ("晚上一起吃饭吧", "top1"),
    ("今天天气怎么样", "top1"),
    ("我们明天上午开会", "top5"),
    ("这个文件我已经发给你了", "top2_26key"),
]
# v7 T9 短码读法保底验收：(编码, Top8 必须命中的组) 每组任一命中即算过
SHORT_T9_CHECKS = [
    ("426", [["好"], ["高", "高兴", "高度"]]),
    ("9426", [["先"], ["现在", "先生", "先进"], ["站", "战", "占", "展", "斩"]]),
]
# v8 T9 短码单字验收：(编码, 目标字, 必须进入的 TopN)。这些编码恰好是
# 一个音节的完整编码（ba/de/le/ma/ne/ni/wo），74 例外——它是 shi 的编码
# 前缀，靠音节补全字通道进候选。
SHORT_T9_CHECKS_V8 = [
    ("22", "吧", 5), ("33", "的", 5), ("53", "了", 5), ("62", "吗", 5),
    ("63", "呢", 5), ("64", "你", 5), ("96", "我", 5), ("74", "是", 5),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--coef", type=float, default=BIGRAM_COEF)
    ap.add_argument("--lp-base", type=float, default=LP_BASE)
    ap.add_argument("--backoff-alpha", type=float, default=BACKOFF_ALPHA)
    ap.add_argument("--hyp-limit", type=int, default=None)
    ap.add_argument("--sentence-bonus", type=float, default=None)
    ap.add_argument("--group-tail", type=int, default=2)
    ap.add_argument("--diverse", type=int, default=8)
    ap.add_argument("--group-mode", choices=("tail", "prefix"), default="prefix")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--dict", default=os.path.join(ROOT, "Shared", "dict.json"))
    ap.add_argument("--bigrams", default=os.path.join(ROOT, "Shared", "bigrams.json"))
    ap.add_argument("--unigrams", default=os.path.join(ROOT, "Shared", "unigrams.json"))
    ap.add_argument("--tkb", default=os.path.join(ROOT, "Shared", "tkdata.tkb"))
    ap.add_argument("--json", action="store_true",
                    help="强制走旧 JSON 路径（复现 v3 基线）；默认 tkb 存在即用 tkb")
    args = ap.parse_args()

    use_tkb = not args.json and os.path.exists(args.tkb)
    eng = Engine(args.dict, args.bigrams, args.unigrams, coef=args.coef,
                 lp_base=args.lp_base, backoff_alpha=args.backoff_alpha,
                 hyp_limit=args.hyp_limit, sentence_bonus=args.sentence_bonus,
                 group_tail=args.group_tail, diverse=args.diverse,
                 group_mode=args.group_mode,
                 tkb_path=args.tkb if use_tkb else None)
    print(f"data_source={'tkb' if use_tkb else 'json'} "
          f"raw_bigram_pairs={sum(len(v) for v in eng.raw_bigrams.values())} ")
    print(f"dict entries={len(eng.entries)} bigram_first_words={len(eng.bigrams)} "
          f"unigrams={len(eng.unigrams)} coef={args.coef} lp_base={args.lp_base} "
          f"backoff_alpha={args.backoff_alpha} hyp_limit={eng.hyp_limit} "
          f"sentence_bonus={eng.sentence_bonus} group_tail={eng.group_tail} "
          f"diverse={eng.diverse} group_mode={eng.group_mode}")
    result = {}
    for text, pinyin in EXAMPLES:
        letters = pinyin.replace(" ", "")
        digits = "".join(T9[c] for c in letters)
        top_letters = eng.candidates(letters, "letters")[:5]
        top_t9 = eng.candidates(digits, "t9")[:5]
        result[text] = {"pinyin_top5": top_letters, "t9_top5": top_t9}
        print(f"\n== {text} ({pinyin})")
        print(f"  26键 Top5: {top_letters}")
        print(f"  T9   Top5: {top_t9}")
    assoc = {}
    print("\n== 上屏联想")
    for w in ASSOC_WORDS:
        top = eng.associations(w)[:5]
        assoc[w] = top
        print(f"  {w} -> {top}")
    short_t9 = {}
    print("\n== T9 短码（v7 读法保底）")
    for code, _groups in SHORT_T9_CHECKS:
        top = eng.candidates(code, "t9")[:10]
        short_t9[code] = top
        print(f"  {code} Top10: {top}")
    short_v8 = {}
    print("\n== T9 短码单字（v8）")
    for code, _target, _n in SHORT_T9_CHECKS_V8:
        top = eng.candidates(code, "t9")
        short_v8[code] = top[:10]
        print(f"  {code} Top10: {top[:10]}")
    letters_ba = eng.candidates("ba", "letters")
    print(f"  26键 ba Top10: {letters_ba[:10]}")
    print("\nJSON:" + json.dumps({"sentences": result, "associations": assoc,
                                  "t9_short": short_t9, "t9_short_v8": short_v8,
                                  "letters_ba": letters_ba[:10]},
                                   ensure_ascii=False))

    if args.check:
        print("\n== 验收")
        ok = True
        for text, level in CHECKS:
            r = result[text]
            if level == "top1":
                passed = r["pinyin_top5"][:1] == [text] and r["t9_top5"][:1] == [text]
            elif level == "top2_26key":
                passed = text in r["pinyin_top5"][:2]
            else:
                passed = text in r["pinyin_top5"] and text in r["t9_top5"]
            ok = ok and passed
            print(f"  [{'PASS' if passed else 'FAIL'}] {text} ({level})")
        for code, groups in SHORT_T9_CHECKS:
            top8 = short_t9[code][:8]
            passed = all(any(w in top8 for w in g) for g in groups)
            ok = ok and passed
            print(f"  [{'PASS' if passed else 'FAIL'}] T9 {code} Top8 读法覆盖 "
                  f"{groups} <- {top8}")
        for code, target, n in SHORT_T9_CHECKS_V8:
            passed = target in short_v8[code][:n]
            ok = ok and passed
            print(f"  [{'PASS' if passed else 'FAIL'}] T9 {code} 目标字 {target} "
                  f"进 Top{n} <- {short_v8[code][:n]}")
        top8_22 = short_v8["22"][:8]
        passed = "把" in top8_22 and "八" in top8_22
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] T9 22 把/八 在第一屏 Top8 "
              f"<- {top8_22}")
        passed = "吧" in letters_ba[:5]
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] 26键 ba 吧 进 Top5 "
              f"<- {letters_ba[:5]}")
        assoc_ok = "去" in assoc["我想"] and "吃" in assoc["我想"]
        ok = ok and assoc_ok
        print(f"  [{'PASS' if assoc_ok else 'FAIL'}] 联想 我想 Top5 含 去/吃 "
              f"<- {assoc['我想']}")
        # ---- v9 全量可达（eng 此时仍是冷启动，用户数据为空） ----
        full_426 = eng.candidates("426", "t9")
        full_9426 = eng.candidates("9426", "t9")

        def low_freq_proof(code, full):
            # 从该编码的全部条目按 (词频, 词) 升序找第一个在全量列表里
            # 位次超过头部（>24）的词，证明低频条目往后翻也能翻到
            for e in sorted(eng.by_code[code],
                            key=lambda x: (x["freq"], x["word"])):
                if e["word"] in full:
                    rank = full.index(e["word"]) + 1
                    if rank > MAX_CANDIDATES:
                        return e["word"], rank
            return None, None

        w426, r426 = low_freq_proof("426", full_426)
        passed = w426 is not None
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] v9 全量 T9 426 "
              f"总数={len(full_426)}，低频条目「{w426}」位次 #{r426}")
        w9426, r9426 = low_freq_proof("9426", full_9426)
        passed = w9426 is not None
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] v9 全量 T9 9426 "
              f"总数={len(full_9426)}，低频条目「{w9426}」位次 #{r9426}")
        s_text, s_pinyin = EXAMPLES[0]
        s_letters = s_pinyin.replace(" ", "")
        s_digits = "".join(T9[c] for c in s_letters)
        total_letters = len(eng.candidates(s_letters, "letters"))
        total_t9 = len(eng.candidates(s_digits, "t9"))
        # 整句输入的实测口径：没有任何词条的全拼/编码能等于整句串（词条
        # 都是单个词），精确/前缀全量为空，追加后总数 = 头部 24——如实
        # 报告即可；追加通道本身另用短输入证明（26 键 "w" 的前缀补全
        # 全量达数千条）。
        total_w = len(eng.candidates("w", "letters"))
        passed = (total_letters >= MAX_CANDIDATES
                  and total_t9 >= MAX_CANDIDATES and total_w > 1000)
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] v9 整句全量计数 "
              f"26键={total_letters} T9={total_t9}（{s_text}，整句无精确"
              f"匹配，总数=头部）；26键 w 前缀全量={total_w}")
        # ---- v9 动态调频：选词提权 ----
        eng.reset_user_data()
        cold_gao = full_426.index("高") + 1
        for _ in range(3):
            eng.record_selection("高")
        hot_gao = eng.candidates("426", "t9").index("高") + 1
        passed = hot_gao < cold_gao
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] v9 调频 选「高」x3 后 "
              f"426 中位次 {cold_gao} -> {hot_gao}")
        # ---- v9 组合学习：个人 bigram 覆盖层 ----
        eng.reset_user_data()
        cold_assoc_wx = eng.associations("我想")
        cold_chi = (cold_assoc_wx.index("吃") + 1
                    if "吃" in cold_assoc_wx else 99)
        for _ in range(5):
            eng.record_selection("我想")
            eng.record_selection("吃")
        hot_assoc_wx = eng.associations("我想")
        hot_chi = (hot_assoc_wx.index("吃") + 1
                   if "吃" in hot_assoc_wx else 99)
        passed = hot_chi < cold_chi
        ok = ok and passed
        print(f"  [{'PASS' if passed else 'FAIL'}] v9 组合 我想->吃 x5 后 "
              f"联想中「吃」位次 {cold_chi} -> {hot_chi} "
              f"<- {hot_assoc_wx[:5]}")
        eng.reset_user_data()
        print("ALL PASS" if ok else "SOME FAILED")
        raise SystemExit(0 if ok else 1)


if __name__ == "__main__":
    main()
