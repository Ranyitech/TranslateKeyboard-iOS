#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""轻量 bigram 语言模型生成管线（可重跑）：生成 Shared/bigrams.json。

背景与口径（重要）：
  - 原计划用 rime/rime-essay-simp 的 essay.txt 作语料统计共现，但下载核查后
    确认 essay.txt 是 unigram 词频表（239,959 行「词<TAB>权重」，即 Rime
    八股文的单词权重表），不含句子上下文，无法统计「词A→词B」共现。
    essay.txt 已下载保存在 tools/data/ 备查，未用于 bigram 统计。
  - bigram 改用真实文本语料（CLUE 公开数据集，见 THIRD_PARTY_NOTICES.md）：
      tools/data/corpus/train.json + dev.json        CLUE tnews（新闻标题）
      tools/data/corpus/cmnli/cmnli_public/*.json    CLUE cmnli（句对，含小说/电话口语体裁）
      tools/data/corpus/ocnli/train.50k.json         CLUE ocnli（句对，含 phone 体裁）
    另加 OpenSubtitles 简体中文字幕前 150 万行（tools/data/corpus/
    subtitles_zh.txt，经 OPUS 分发）作口语/对话体裁补充：新闻+NLI 语料里
    「晚上→一起、今天→天气、发→给、发给→你」这类聊天搭配系统性缺失，
    正是整句解码在口语句子上翻车的数据根因（v3 调参实测）。
    再加 weibo_senti_100k 微博短文约 12 万条（tools/data/corpus/
    weibo_senti_100k.csv，HF dirtycomputer 镜像）补现代社交口语：
    「发给你」在 150 万行字幕里只出现 9 次（多为译制片对白），微博里
    密度高一个量级。
    统计口径：jieba 分词后，token 在词表内直接计；token 是汉字串但不在
    词表（如 jieba 把「发给你」切成一个词、而键盘词典只有发给/你）时，
    用键盘词典对该 token 做最长匹配再切分（训练分词与推理分词对齐），
    覆盖不了的单字断链。早期版本对这类 token 整段丢弃，连带吃掉
    「已经→发给、发给→你」等关键搭配，是文件句 T9 解码翻车的另一根因。

每对存储两个权重（两个消费者口径不同，缺一不可）：
  1. lpW —— 条件 log 概率 log10 P(B|A) = log10(c(A,B)/c(A))，供整句 DP 转移分。
     迭代教训：纯频次转移分（v3 第一版）会奖励「词多」——T9 下高频单字链
     （要→杀→你→一起→吃→到）靠堆转移分刷出乱码句；PMI 转移分（第二版）
     同样是正向奖励、且救不了缺失搭配。条件 log 概率每项恒为负，
     路径越长累积越低，天然抑制碎片链，是标准 bigram LM 的打分形式。
     映射：lpW = clamp(round(1000*(lp+5)/5), 1, 1000)，lp∈[-5,0]。
  2. sW —— 联想排序分，用 logDice（Sketch Engine 的标准搭配度量）：
     Dice = 2*c(A,B)/(c(A)+c(B))，logDice = 14 + log2(Dice)。
     四轮实测选型：纯频次只出 的/在/有；PMI 系（纯 PMI、PMI+0.25logc、
     PMI+0.45logc、logc+0.5PMI）全部败于 PMI 的低频偏倚——走着瞧/宁肯/
     见见/打岔 这类 c≈5–20、PMI≈2.4 的稀有对总能压过 想→去（c=541,
     PMI=1.04）。Dice 对称且强频次感知：手算验证 想→去、我们→应该、
     今天→早上、一起→玩/去/工作 均排在各自前列，稀有书面词被压到百名外。
     映射：sW = clamp(round(70 * logDice), 1, 1000)。
     注：选对排序仍用 s = PMI + 0.25*log10(c)（决定哪些对入选 26 万），
     与联想展示排序是两个口径，不要混淆。

选对口径：c(A,B) >= MIN_COUNT 后按 s 排序取前 MAX_PAIRS；另外强制保留
  - c(A,B) >= 200 的高频对（DP 骨架，不看 s）；
  - B 为句末语气词（吧/吗/呢/了/的/啊/呀/哦/嘛/呗/啦/哈）且 c >= 2 的对
    （把/吧、吗/嘛 这类句末同音消歧的关键搭配，频次低但不可缺）。

产物格式：{"词A": [["词B", lpW, sW], ...], ...}，每组按 sW 降序。

运行：python3 tools/build_bigrams.py [--jobs 12] [--validate-sample]
  --jobs N>1 时走多进程并行（按机器核数，如 12）：语料按顺序切 N 个分片，
  每进程独立初始化 jieba（不用 jieba.enable_parallel，不稳）独立统计、
  计数落盘 tools/data/shards/shard_<i>.pkl，主进程合并计数后再做权重
  归一化与截断。计数与分片划分无关（pair 只在子句内统计），合并总量
  应与单进程完全一致；--validate-sample 额外抽分片 0 单进程重算比对。
"""
import json
import math
import os
import re
import sys
from collections import Counter, defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "tools", "data")
CORPUS = os.path.join(DATA, "corpus")
DICT_PATH = os.path.join(ROOT, "Shared", "dict.json")
OUT = os.path.join(ROOT, "Shared", "bigrams.json")
UNI_OUT = os.path.join(ROOT, "Shared", "unigrams.json")

MIN_COUNT = 3
MAX_PAIRS = 246000
HIGH_COUNT_KEEP = 200
PARTICLES = {"吧", "吗", "呢", "了", "的", "啊", "呀", "哦", "嘛", "呗", "啦", "哈"}

CLAUSE_SPLIT = re.compile(r"[，。！？；：、…—·「」『』﹝﹞（）()\[\]《》〈〉\s]+")
HAN = re.compile(r"^[\u4e00-\u9fff]+$")

KEY_PAIRS = [
    ("我", "想"), ("想", "去"), ("去", "机场"), ("机场", "多少"), ("多少", "钱"),
    ("晚上", "一起"), ("一起", "吃饭"), ("吃饭", "吧"), ("吃饭", "把"),
    ("我们", "明天"), ("明天", "上午"), ("上午", "开会"),
    ("这个", "文件"), ("文件", "我"), ("我", "已经"), ("已经", "发"),
    ("发", "给"), ("给", "你"), ("你", "了"), ("今天", "天气"),
]


_TAG_RE = re.compile(r"<[^>]+>")
_SUB_SKIP = ("字幕", "http", "www.", "@", "opensubtitles", "OpenSubtitles")


def _iter_subtitles():
    # OpenSubtitles 简体中文字幕（纯文本，一行一句对白）：去 HTML 标签，
    # 跳过字幕组/广告/网址行。
    path = os.path.join(CORPUS, "subtitles_zh.txt")
    if not os.path.exists(path):
        return
    with open(path, encoding="utf-8", errors="ignore") as f:
        for line in f:
            line = _TAG_RE.sub("", line).strip()
            if len(line) < 2 or any(s in line for s in _SUB_SKIP):
                continue
            yield line


def _iter_weibo():
    # 微博短文（weibo_senti_100k，label,review CSV）：现代社交口语，
    # 「发给我/发给你」这类即时通讯搭配在此才有密度（字幕多为译制片对白）。
    import csv

    path = os.path.join(CORPUS, "weibo_senti_100k.csv")
    if not os.path.exists(path):
        return
    with open(path, encoding="utf-8", errors="ignore", newline="") as f:
        for row in csv.reader(f):
            if len(row) >= 2 and row[1] and row[0] in ("0", "1"):
                yield row[1]


def iter_texts():
    yield from _iter_subtitles()
    yield from _iter_weibo()
    # CLUE tnews: {"sentence": ...}
    for name in ("train.json", "dev.json"):
        path = os.path.join(CORPUS, name)
        if not os.path.exists(path):
            continue
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if obj.get("sentence"):
                    yield obj["sentence"]
    # CLUE cmnli / ocnli: {"sentence1": ..., "sentence2": ...}
    for path in (
        os.path.join(CORPUS, "cmnli", "cmnli_public", "train.json"),
        os.path.join(CORPUS, "cmnli", "cmnli_public", "dev.json"),
        os.path.join(CORPUS, "ocnli", "train.50k.json"),
    ):
        if not os.path.exists(path):
            continue
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                for key in ("sentence1", "sentence2"):
                    if obj.get(key):
                        yield obj[key]


def _expand_token(tok, vocab, max_word_len):
    """把不在词表的汉字 token 用词典最长匹配再切分，返回 [词|None, ...]
    （None 表示该字覆盖不了、断链）。训练分词与推理分词对齐用。"""
    out = []
    i = 0
    while i < len(tok):
        matched = None
        for j in range(min(len(tok), i + max_word_len), i, -1):
            if tok[i:j] in vocab:
                matched = tok[i:j]
                break
        if matched is not None:
            out.append(matched)
            i += len(matched)
        else:
            out.append(None)
            i += 1
    return out


def count_texts(texts, vocab):
    """对一组文本统计 (pair_counts, uni_counts, n_texts)。串行/并行共用同一口径。"""
    import jieba

    jieba.setLogLevel(60)
    max_word_len = max(len(w) for w in vocab)
    pair_counts = Counter()
    uni_counts = Counter()
    n_texts = 0

    def feed(word, prev):
        if word is None:
            return None
        uni_counts[word] += 1
        if prev is not None:
            pair_counts[(prev, word)] += 1
        return word

    for text in texts:
        n_texts += 1
        for clause in CLAUSE_SPLIT.split(text):
            if len(clause) < 2:
                continue
            prev = None
            for tok in jieba.cut(clause, HMM=False):
                if tok in vocab:
                    prev = feed(tok, prev)
                elif HAN.match(tok):
                    # 汉字串但不在词表：用词典最长匹配再切分后逐词计入
                    for piece in _expand_token(tok, vocab, max_word_len):
                        prev = feed(piece, prev)
                else:
                    # OOV/非汉字 token 断链，不跨越统计
                    prev = None
    return pair_counts, uni_counts, n_texts


_SHARD_DIR = os.path.join(DATA, "shards")
_WORKER_VOCAB = None


def _shard_worker(task):
    """并行分片 worker：独立初始化 jieba，统计本分片并把计数 pickle 落盘。"""
    import pickle

    idx, texts = task
    pair_counts, uni_counts, n_texts = count_texts(texts, _WORKER_VOCAB)
    os.makedirs(_SHARD_DIR, exist_ok=True)
    with open(os.path.join(_SHARD_DIR, f"shard_{idx}.pkl"), "wb") as f:
        pickle.dump((pair_counts, uni_counts), f, protocol=4)
    return idx, n_texts, sum(uni_counts.values()), len(pair_counts)


def count_parallel(jobs, vocab, validate_sample=False):
    """多进程并行计数：分片 -> 各进程落盘 -> 合并。返回与 count_texts 同结构。"""
    import multiprocessing as mp
    import pickle

    global _WORKER_VOCAB
    texts = list(iter_texts())
    shards = [texts[i::jobs] for i in range(jobs)]
    _WORKER_VOCAB = vocab
    print(f"parallel: {len(texts)} texts -> {jobs} shards", flush=True)
    # 显式 fork：worker 靠继承 _WORKER_VOCAB 全局（Python 3.14 默认已改
    # forkserver，globals 不继承，必须写死 fork）
    with mp.get_context("fork").Pool(processes=jobs) as pool:
        for idx, n_t, n_tok, n_pairs in pool.imap_unordered(_shard_worker,
                                                            enumerate(shards)):
            print(f"  shard {idx} done: texts={n_t} tokens={n_tok} pairs={n_pairs}",
                  flush=True)
    pair_counts = Counter()
    uni_counts = Counter()
    n_texts = 0
    for i in range(jobs):
        with open(os.path.join(_SHARD_DIR, f"shard_{i}.pkl"), "rb") as f:
            p, u = pickle.load(f)
        pair_counts.update(p)
        uni_counts.update(u)
        n_texts += len(shards[i])
    if validate_sample:
        p0, u0, _ = count_texts(shards[0], vocab)
        with open(os.path.join(_SHARD_DIR, "shard_0.pkl"), "rb") as f:
            p0_disk, u0_disk = pickle.load(f)
        ok = (p0 == p0_disk and u0 == u0_disk)
        print(f"validate-sample shard0: {'PASS' if ok else 'FAIL'} "
              f"(pairs={len(p0_disk)} uni={len(u0_disk)})", flush=True)
        if not ok:
            print("ERROR: shard sample mismatch", file=sys.stderr)
            sys.exit(1)
    return pair_counts, uni_counts, n_texts


def main():
    jobs = 1
    validate_sample = False
    argv = sys.argv[1:]
    if "--jobs" in argv:
        jobs = int(argv[argv.index("--jobs") + 1])
    if "--validate-sample" in argv:
        validate_sample = True

    vocab = {e["word"] for e in json.load(open(DICT_PATH, encoding="utf-8"))}
    print(f"vocab={len(vocab)}", flush=True)

    if jobs > 1:
        pair_counts, uni_counts, n_texts = count_parallel(jobs, vocab,
                                                          validate_sample)
    else:
        pair_counts, uni_counts, n_texts = count_texts(iter_texts(), vocab)
    total_tokens = sum(uni_counts.values())
    print(f"texts={n_texts} vocab_tokens={total_tokens} raw_pairs={len(pair_counts)}",
          flush=True)

    def lp_weight(c_ab, c_a):
        lp = math.log10(c_ab / c_a)
        return max(1, min(1000, int(round(1000 * (lp + 5) / 5))))

    def s_weight(c_ab, c_a, c_b):
        pmi = math.log10(c_ab * total_tokens / (c_a * c_b))
        # 返回 (联想权重 sW, 选对排序分 s)：sW = logDice 的映射；
        # s = PMI + 0.25*log10(c)，供选对排序用。
        dice = 2.0 * c_ab / (c_a + c_b)
        log_dice = 14.0 + math.log2(dice)
        s = pmi + 0.25 * math.log10(c_ab)
        return max(1, min(1000, int(round(70 * log_dice)))), s

    chosen = {}
    ranked = []
    for (a, b), c in pair_counts.items():
        if c < MIN_COUNT:
            continue
        sw, s = s_weight(c, uni_counts[a], uni_counts[b])
        ranked.append((s, a, b, c, sw))
    ranked.sort(key=lambda x: -x[0])
    for _s, a, b, c, sw in ranked[:MAX_PAIRS]:
        chosen[(a, b)] = (lp_weight(c, uni_counts[a]), sw, c)
    n_forced = 0
    for (a, b), c in pair_counts.items():
        if (a, b) in chosen:
            continue
        if c >= HIGH_COUNT_KEEP or (b in PARTICLES and c >= 2):
            sw, _s = s_weight(c, uni_counts[a], uni_counts[b])
            chosen[(a, b)] = (lp_weight(c, uni_counts[a]), sw, c)
            n_forced += 1
    print(f"kept_pairs={len(chosen)} (by_s<={MAX_PAIRS}, forced={n_forced})", flush=True)
    if not chosen:
        print("ERROR: no pairs kept", file=sys.stderr)
        sys.exit(1)

    grouped = defaultdict(list)
    for (a, b), (lpw, sw, _c) in chosen.items():
        grouped[a].append((b, lpw, sw))
    out = {}
    for a, lst in grouped.items():
        lst.sort(key=lambda x: -x[2])
        out[a] = [[b, lpw, sw] for b, lpw, sw in lst]

    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, separators=(",", ":"))
    size = os.path.getsize(OUT)
    print(f"first_words={len(out)} -> {OUT} ({size / 1e6:.2f} MB)", flush=True)

    # unigrams.json：真实语料一元 log 概率（与 lpW 同一编码），供引擎在
    # bigram 未命中时做 Katz 回退（lp_bo = alpha + log10 P(B)）。
    # 只收 count>=20 的词（更稀的词回退直接取下限 -5，结果等价）。
    uni_out = {}
    for w, c in uni_counts.items():
        if c >= 20:
            lp = math.log10(c / total_tokens)
            uni_out[w] = max(1, min(1000, int(round(1000 * (lp + 5) / 5))))
    with open(UNI_OUT, "w", encoding="utf-8") as f:
        json.dump(uni_out, f, ensure_ascii=False, separators=(",", ":"))
    print(f"unigrams={len(uni_out)} -> {UNI_OUT} "
          f"({os.path.getsize(UNI_OUT) / 1e6:.2f} MB)", flush=True)

    print("key pairs (count, lpW, sW):")
    for a, b in KEY_PAIRS:
        c = pair_counts.get((a, b), 0)
        if (a, b) in chosen:
            lpw, sw, _ = chosen[(a, b)]
            print(f"  {a}->{b}: count={c} lpW={lpw} sW={sw}")
        else:
            print(f"  {a}->{b}: count={c} NOT KEPT")
    for probe in ("我想", "我们", "今天", "晚上", "我", "想", "一起", "吃饭"):
        tops = out.get(probe, [])[:8]
        print(f"  assoc {probe} -> {tops}")


if __name__ == "__main__":
    main()
