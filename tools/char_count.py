#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""字级转移计数（v15 分词口径实验）：在与 build_bigrams 完全相同的语料
与子句切分口径下，统计子句内相邻汉字对（跨词边界照计）与单字频次。
jieba 把「发给」切成一个词时，词级 发->给 结构性为 0，但字级 发->给
在原始文本里比比皆是——本计数就是给这条链准备的证据层。
12 进程分片（i::12 交错），合并与串行一致。
输出：char_bi.tsv.gz（prev\\tnext\\tcount）、char_uni.json。
用法：python3 char_count.py <proj_dir> <out_dir>
"""
import gzip
import json
import multiprocessing as mp
import os
import sys
from collections import Counter

PROJ = sys.argv[1]
OUT = sys.argv[2]
sys.path.insert(0, os.path.join(PROJ, "tools"))
import build_bigrams as bb  # noqa: E402


def count_shard(texts):
    uni = Counter()
    bi = Counter()
    for text in texts:
        for clause in bb.CLAUSE_SPLIT.split(text):
            prev = None
            for ch in clause:
                if not bb.HAN.match(ch):
                    prev = None
                    continue
                uni[ch] += 1
                if prev is not None:
                    bi[(prev, ch)] += 1
                prev = ch
    return uni, bi


def main():
    texts = list(bb.iter_texts())
    print(f"texts={len(texts)}", flush=True)
    shards = [texts[i::12] for i in range(12)]
    with mp.get_context("fork").Pool(processes=12) as pool:
        parts = pool.map(count_shard, shards)
    uni, bi = Counter(), Counter()
    for u, b in parts:
        uni.update(u)
        bi.update(b)
    print(f"uni chars={len(uni)} tokens={sum(uni.values())} "
          f"bi pairs={len(bi)} ge3={sum(1 for c in bi.values() if c >= 3)}")
    for pair in [("发", "给"), ("他", "吧"), ("他", "把"), ("钱", "请"),
                 ("发", "到"), ("寄", "给"), ("拿", "给"), ("送", "给")]:
        print(f"  {pair[0]}->{pair[1]}: {bi.get(pair, 0)}")
    os.makedirs(OUT, exist_ok=True)
    with gzip.open(os.path.join(OUT, "char_bi.tsv.gz"), "wt",
                   encoding="utf-8") as f:
        for (a, b), c in bi.items():
            f.write(f"{a}\t{b}\t{c}\n")
    json.dump(dict(uni), open(os.path.join(OUT, "char_uni.json"), "w",
                              encoding="utf-8"), ensure_ascii=False)
    print("written")


if __name__ == "__main__":
    main()
