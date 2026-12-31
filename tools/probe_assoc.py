# -*- coding: utf-8 -*-
"""探针：打印指定首词的后继词频次/PMI 明细，供联想排序公式选型。只读，不产出文件。"""
import json, math, os, sys
from collections import Counter
import jieba
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "tools", "data", "corpus")
TARGETS = {"想", "我们", "今天", "晚上", "我", "一起", "吃饭"}
entries = json.load(open(os.path.join(ROOT, "Shared", "dict.json"), encoding="utf-8"))
vocab = {e["word"] for e in entries}
def texts():
    for line in open(os.path.join(DATA, "train.json"), encoding="utf-8"):
        yield json.loads(line)["sentence"]
    for line in open(os.path.join(DATA, "dev.json"), encoding="utf-8"):
        yield json.loads(line)["sentence"]
    for name in ("train.json", "dev.json"):
        for line in open(os.path.join(DATA, "cmnli", "cmnli_public", name), encoding="utf-8"):
            d = json.loads(line); yield d["sentence1"]; yield d["sentence2"]
    for line in open(os.path.join(DATA, "ocnli", "train.50k.json"), encoding="utf-8"):
        d = json.loads(line); yield d["sentence1"]; yield d["sentence2"]
uni = Counter(); succ = {t: Counter() for t in TARGETS}; total = 0
for text in texts():
    toks = [t for t in jieba.lcut(text) if t in vocab]
    total += len(toks)
    for t in toks: uni[t] += 1
    for a, b in zip(toks, toks[1:]):
        if a in TARGETS: succ[a][b] += 1
for a in sorted(TARGETS):
    print(f"== {a} (unigram {uni[a]}) top by count:")
    for b, c in succ[a].most_common(18):
        pmi = math.log10(c * total / (uni[a] * uni[b]))
        print(f"   {b}: c={c} pmi={pmi:.2f} lp={math.log10(c/uni[a]):.2f} "
              f"f1=logc+.5pmi={math.log10(c)+0.5*pmi:.2f} f2=pmi+.45logc={pmi+0.45*math.log10(c):.2f} "
              f"f3=pmi+logc/(1+logcA)={pmi + math.log10(c)/(1+math.log10(uni[a])):.2f}")
