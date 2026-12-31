#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把引擎的三份 JSON 数据 + v15 原始计数层打包成紧凑二进制 tkdata.tkb。

v15（A 的一半）背景：评估轮消融实测——整句准确率的瓶颈不是模型阶数，
而是 v3 建表把 262.7 万原始 bigram 词对按 logDice 剪到只剩 30.4 万
（丢 88%）。未剪枝原始计数（count>=2、129.6 万对）按
    score = COEF * (log10(c(A,B)/uniRaw[A]) - LP_BASE)
直接打分、未命中再回退现行剪枝表/Katz，口语集 26 键 Top1
53.4% -> 67.8%。本脚本把两层数据连同词库、一元表一起打成一个二进
制文件替代三份 JSON 进 bundle：加载从「解析 11MB JSON」变成「按偏移
读数组」，冷启动量级完全不同；原始计数层若用 JSON 表达约 +25MB，
二进制 varint 后约 +6MB。

输入（默认路径相对仓库根）：
  Shared/dict.json       [{word, pinyin[], freq}]（顺序即引擎条目序）
  Shared/bigrams.json    {A: [[B, lpW, sW], ...]}（v3 剪枝表，第二层）
  Shared/unigrams.json   {word: lpW}（Katz 回退一元权重）
  tools/data/layer1_bi.tsv.gz  原始词对计数 TSV.gz（A\\tB\\tcount，
                         只含 count>=2；由评估产物 layer1.pkl 转出，
                         计数口径 = build_bigrams.count_texts，与消融一致）
  tools/data/layer1_uni.json   原始一元计数 {word: count}（同上）

格式 TKBD v1（全小端；偏移均相对文件头）：
  Header 80B：magic "TKBD" | u16 version=1 | u16 sectionCount=8 |
              8 * (u32 offset, u32 length) 段目录 | 8B 保留
  Sec0 WORDS     词池：u32 n | u32 offsets[n+1] | UTF-8 拼接 blob。
                 词 id = 排序后下标（Python 默认字符串序，构建/加载同序）。
  Sec1 SYLLABLES 音节池：同 Sec0 布局。
  Sec2 DICT      u32 entryCount | 每条：u32 wordId, u32 freq,
                 u8 syllableCount, u16 syllableId * count。条目序 =
                 dict.json 原序（引擎多处同分排序依赖条目序，不许重排）。
  Sec3 UNI_LPW   稠密 u16[wordCount]：unigrams.json 的 lpW，缺省 0。
  Sec4 UNI_RAW   稠密 u32[wordCount]：原始一元计数，缺省 0。
  Sec5 BIG_L2    剪枝表：u32 aCount | A 索引 aCount * (u32 aId,
                 u32 recOffset, u32 recCount) | 记录区：每对
                 (u32 bId, u16 lpW, u16 sW)，A 内按 bId 升序。
  Sec6 BIG_L1    原始计数层：u32 aCount | A 索引（同 Sec5 布局，
                 recOffset 是记录区字节偏移）| 记录区：A 内按 bId 升序，
                 每对 varint(bId - prevBId) + varint(count)，prevBId
                 初值 0（LEB128 无符号）。
  Sec7 CHAR      字级转移层（v15 分词口径实验过门才有内容）：
                 u32 pairCount | 每对 (u32 key, u32 count)，key =
                 prevCharCodepoint * 100000 + nextCharCodepoint，
                 按 key 升序、二分查找。无该层时 length=0。

加载器：tools/simulate_engine.py 的 TkbData 与 Shared/LightPinyinEngine
.swift 的 TkbLoader 读同一格式；两边解出的条目/表必须逐项一致。

用法：python3 tools/build_tkb.py [--char-pairs tools/data/char_bi.tsv.gz]
"""
import argparse
import gzip
import json
import os
import struct
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def pool(words):
    """words: 已排序的词表 -> (offsets, blob)"""
    offsets = [0]
    blob = bytearray()
    for w in words:
        blob += w.encode("utf-8")
        offsets.append(len(blob))
    return offsets, bytes(blob)


def pool_bytes(words):
    offsets, blob = pool(words)
    return struct.pack("<I", len(words)) + struct.pack(
        f"<{len(offsets)}I", *offsets) + blob


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dict", default=os.path.join(ROOT, "Shared", "dict.json"))
    ap.add_argument("--bigrams", default=os.path.join(ROOT, "Shared", "bigrams.json"))
    ap.add_argument("--unigrams", default=os.path.join(ROOT, "Shared", "unigrams.json"))
    ap.add_argument("--layer1-bi", default=os.path.join(ROOT, "tools", "data", "layer1_bi.tsv.gz"))
    ap.add_argument("--layer1-uni", default=os.path.join(ROOT, "tools", "data", "layer1_uni.json"))
    ap.add_argument("--char-pairs", default=None,
                    help="字级词对计数 TSV.gz（prevChar\\tnextChar\\tcount），过门实验产物；不给则 Sec7 为空")
    ap.add_argument("--out", default=os.path.join(ROOT, "Shared", "tkdata.tkb"))
    args = ap.parse_args()

    entries = json.load(open(args.dict, encoding="utf-8"))
    big_l2_raw = json.load(open(args.bigrams, encoding="utf-8"))
    uni_lpw_raw = json.load(open(args.unigrams, encoding="utf-8"))
    uni_raw = json.load(open(args.layer1_uni, encoding="utf-8"))
    bi_l1 = {}
    with gzip.open(args.layer1_bi, "rt", encoding="utf-8") as f:
        for line in f:
            a, b, c = line.rstrip("\n").split("\t")
            bi_l1.setdefault(a, {})[b] = int(c)
    char_pairs = {}
    if args.char_pairs:
        with gzip.open(args.char_pairs, "rt", encoding="utf-8") as f:
            for line in f:
                pa, nb, c = line.rstrip("\n").split("\t")
                char_pairs[(pa, nb)] = int(c)

    # ---- 词池：所有来源的词的并集，排序定 id ----
    words = set()
    for e in entries:
        words.add(e["word"])
    for a, pairs in big_l2_raw.items():
        words.add(a)
        for b, _lp, _s in pairs:
            words.add(b)
    words.update(uni_lpw_raw)
    words.update(uni_raw)
    for a, nxts in bi_l1.items():
        words.add(a)
        words.update(nxts)
    words = sorted(words)
    wid = {w: i for i, w in enumerate(words)}
    print(f"word pool: {len(words)}")

    syllables = sorted({s for e in entries for s in e["pinyin"]})
    sid = {s: i for i, s in enumerate(syllables)}
    print(f"syllable pool: {len(syllables)}")

    # ---- Sec2 DICT ----
    sec_dict = bytearray(struct.pack("<I", len(entries)))
    for e in entries:
        sec_dict += struct.pack("<IIB", wid[e["word"]], int(e["freq"]),
                                len(e["pinyin"]))
        for s in e["pinyin"]:
            sec_dict += struct.pack("<H", sid[s])

    # ---- Sec3/4 稠密一元数组 ----
    sec_uni_lpw = bytearray(len(words) * 2)
    for w, v in uni_lpw_raw.items():
        struct.pack_into("<H", sec_uni_lpw, wid[w] * 2, int(v))
    sec_uni_raw = bytearray(len(words) * 4)
    for w, v in uni_raw.items():
        struct.pack_into("<I", sec_uni_raw, wid[w] * 4, int(v))

    # ---- Sec5 BIG_L2 ----
    l2_as = sorted(big_l2_raw, key=lambda a: wid[a])
    l2_index = bytearray()
    l2_records = bytearray()
    for a in l2_as:
        pairs = sorted(big_l2_raw[a], key=lambda p: wid[p[0]])
        l2_index += struct.pack("<III", wid[a], len(l2_records) // 8, len(pairs))
        for b, lpw, sw in pairs:
            l2_records += struct.pack("<IHH", wid[b], int(lpw), int(sw))
    sec_l2 = struct.pack("<I", len(l2_as)) + bytes(l2_index) + bytes(l2_records)
    n_l2 = sum(len(v) for v in big_l2_raw.values())
    print(f"BIG_L2: {len(l2_as)} A-words, {n_l2} pairs, {len(sec_l2)} bytes")

    # ---- Sec6 BIG_L1（varint） ----
    l1_as = sorted(bi_l1, key=lambda a: wid[a])
    l1_index = bytearray()
    l1_blob = bytearray()
    n_l1 = 0
    for a in l1_as:
        items = sorted(bi_l1[a].items(), key=lambda kv: wid[kv[0]])
        l1_index += struct.pack("<III", wid[a], len(l1_blob), len(items))
        prev = 0
        for b, c in items:
            bid = wid[b]
            l1_blob += varint(bid - prev)
            l1_blob += varint(c)
            prev = bid
            n_l1 += 1
    sec_l1 = struct.pack("<I", len(l1_as)) + bytes(l1_index) + bytes(l1_blob)
    print(f"BIG_L1: {len(l1_as)} A-words, {n_l1} pairs, {len(sec_l1)} bytes")

    # ---- Sec7 CHAR ----
    if char_pairs:
        keys = sorted((ord(pa) * 100000 + ord(nb), c)
                      for (pa, nb), c in char_pairs.items())
        sec_char = bytearray(struct.pack("<I", len(keys)))
        for k, c in keys:
            sec_char += struct.pack("<II", k, c)
        print(f"CHAR: {len(keys)} pairs, {len(sec_char)} bytes")
    else:
        sec_char = b""
        print("CHAR: (empty)")

    sections = [pool_bytes(words), pool_bytes(syllables), bytes(sec_dict),
                bytes(sec_uni_lpw), bytes(sec_uni_raw), sec_l2, sec_l1,
                bytes(sec_char)]
    header_size = 80
    out = bytearray(b"TKBD" + struct.pack("<HH", 1, len(sections)))
    offset = header_size
    directory = bytearray()
    for s in sections:
        directory += struct.pack("<II", offset, len(s))
        offset += len(s)
    out += directory
    out += b"\x00" * (header_size - len(out))
    for s in sections:
        out += s
    with open(args.out, "wb") as f:
        f.write(out)
    total_json = sum(os.path.getsize(p) for p in
                     (args.dict, args.bigrams, args.unigrams))
    print(f"wrote {args.out}: {len(out)} bytes "
          f"(old JSON total {total_json}; sections: "
          + ", ".join(str(len(s)) for s in sections) + ")")


if __name__ == "__main__":
    main()
