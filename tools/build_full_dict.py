#!/usr/bin/env python3
"""正式词库生成管线（可重跑）：生成 Shared/dict.json。

数据源（全部 MIT 许可，见 THIRD_PARTY_NOTICES.md）：
  - tools/data/jieba_dict.txt          词 + 词频（fxsjy/jieba）
  - tools/data/phrase_large_pinyin.txt 词组注音（mozillazg/phrase-pinyin-data）
  - tools/data/pinyin.txt              单字注音（mozillazg/pinyin-data）

产物格式与旧种子词库一致：[{"word": str, "pinyin": [无声调音节...], "freq": 1..1000}]
freq 由 jieba 词频做 log 归一化：freq = max(1, round(1000 * log10(f) / log10(fmax)))。

选词口径：
  - 2-6 字纯汉字词，按 jieba 词频取舍（2-4 字为主，5-6 字只留高频短语）；
  - 拼音优先用词组注音库；缺失时用单字首选读音拼，拼不出/音节数不对齐则丢弃；
  - 单字表：出现在 jieba 词表中的汉字 + 入选词用字，注音取 pinyin-data，
    每字最多 3 个读音（权重递减），权重优先用 jieba 单字频，缺失给低权重。

v8：generate_dict.py 的 SYLLABLES 白名单补齐此前系统性缺失的 25 个标准
音节（ne/she/liu/bo/po/lei/pei/nei/ze/zei/dei/miu/zhei/kei/tei/den/cei/
len/lo/nun/nia/rua/fiao/biang/bong）——缺音节会让注音校验整段丢弃该读音
的字词（呢 错注 ni、刘/社/设/流 缺失、波/内/蛇/累 错注）；重建后词条
84,737 -> 86,884，误注条目随之清除。

运行：python3 tools/build_full_dict.py
"""
import json
import math
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "tools", "data")
OUT = os.path.join(ROOT, "Shared", "dict.json")

# --- 音节表：从 tools/generate_dict.py 的 SYLLABLES 定义解析，单一事实来源 ---
_gen_src = open(os.path.join(ROOT, "tools", "generate_dict.py"), encoding="utf-8").read()
_m = re.search(r'SYLLABLES = set\("""(.*?)"""\.split\(\)\)', _gen_src, re.S)
SYLLABLES = set(_m.group(1).split())

# --- 声调剥离 ---
_TONE_GROUPS = {
    "a": "āáǎà", "e": "ēéěè", "i": "īíǐì", "o": "ōóǒò",
    "u": "ūúǔù", "v": "ǖǘǚǜü", "n": "ńňǹ", "m": "ḿ",
}
_STRIP = {}
for _base, _chars in _TONE_GROUPS.items():
    for _c in _chars:
        _STRIP[_c] = _base


def strip_tone(syllable: str) -> str:
    return "".join(_STRIP.get(c, c) for c in syllable).lower()


HAN = re.compile(r"^[\u4e00-\u9fff]+$")


def parse_phrase_pinyin():
    """词组注音：word -> [无声调音节]"""
    table = {}
    with open(os.path.join(DATA, "phrase_large_pinyin.txt"), encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or ":" not in line:
                continue
            word, rest = line.split(":", 1)
            word = word.strip()
            syllables = [strip_tone(s) for s in rest.split()]
            if len(syllables) != len(word):
                continue
            if all(s in SYLLABLES for s in syllables):
                table[word] = syllables
    return table


def parse_char_pinyin():
    """单字注音：char -> [无声调读音...]（保持数据源顺序）"""
    table = {}
    with open(os.path.join(DATA, "pinyin.txt"), encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            m = re.match(r"U\+([0-9A-Fa-f]+):\s*([^#]+)#\s*(\S+)", line)
            if not m:
                continue
            char = m.group(3).strip()
            readings = []
            for raw in m.group(2).split(","):
                s = strip_tone(raw.strip())
                if s in SYLLABLES and s not in readings:
                    readings.append(s)
            if char and readings:
                table[char] = readings
    return table


def parse_jieba():
    """jieba 词表：[(word, freq)]，只留纯汉字 1-6 字。"""
    words = []
    char_freq = {}
    all_chars = set()
    with open(os.path.join(DATA, "jieba_dict.txt"), encoding="utf-8") as f:
        for line in f:
            parts = line.split()
            if len(parts) < 2:
                continue
            word, freq = parts[0], parts[1]
            if not freq.isdigit() or not HAN.match(word):
                continue
            freq = int(freq)
            all_chars.update(word)
            if len(word) == 1:
                char_freq[word] = freq
            elif len(word) <= 6:
                words.append((word, freq))
    return words, char_freq, all_chars


def main():
    phrase_py = parse_phrase_pinyin()
    char_py = parse_char_pinyin()
    jieba_words, char_freq, jieba_chars = parse_jieba()
    print(f"phrase_pinyin={len(phrase_py)} char_pinyin={len(char_py)} jieba_words={len(jieba_words)}")

    fmax = max(f for _, f in jieba_words)

    def weight(freq):
        return max(1, int(round(1000 * math.log10(max(freq, 1)) / math.log10(fmax))))

    # --- 选词：按词频降序，2-4 字取 freq>=60，5-6 字取 freq>=800，总量目标 6-10 万 ---
    jieba_words.sort(key=lambda x: -x[1])
    entries = []
    seen = set()
    from_phrase = 0
    for word, freq in jieba_words:
        length = len(word)
        if length <= 4:
            if freq < 20:
                continue
        else:
            if freq < 150:
                continue
        if word in seen:
            continue
        if word in phrase_py:
            syllables = phrase_py[word]
            from_phrase += 1
        else:
            syllables = []
            ok = True
            for ch in word:
                readings = char_py.get(ch)
                if not readings:
                    ok = False
                    break
                syllables.append(readings[0])
            if not ok:
                continue
        seen.add(word)
        entries.append({"word": word, "pinyin": syllables, "freq": weight(freq)})
    print(f"words kept={len(entries)} (phrase_pinyin={from_phrase}, composed={len(entries)-from_phrase})")

    # --- 单字表 ---
    used_chars = set()
    for e in entries:
        used_chars.update(e["word"])
    char_set = (jieba_chars | used_chars) & set(char_py.keys())
    char_entries = 0
    for ch in sorted(char_set):
        base_freq = char_freq.get(ch)
        base_w = weight(base_freq) if base_freq else 12
        for i, reading in enumerate(char_py[ch][:3]):
            w = base_w if i == 0 else max(1, int(base_w * (0.35 if i == 1 else 0.15)))
            entries.append({"word": ch, "pinyin": [reading], "freq": w})
            char_entries += 1
    print(f"chars={len(char_set)} char_entries={char_entries}")

    entries.sort(key=lambda e: -e["freq"])
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(entries, f, ensure_ascii=False, separators=(",", ":"))
    size = os.path.getsize(OUT)
    print(f"total={len(entries)} -> {OUT} ({size/1e6:.2f} MB)")


if __name__ == "__main__":
    main()
