# 第三方数据来源与许可

本项目的词库（Shared/dict.json）由 tools/build_full_dict.py 从以下开源数据
离线生成，运行时不包含这些项目的代码，仅包含由其数据派生的词条、
拼音与词频权重。

## jieba（词表与词频）

- 项目：fxsjy/jieba — https://github.com/fxsjy/jieba
- 使用文件：`jieba/dict.txt`（词 + 词频）
- 许可：MIT License
- Copyright (c) 2013, Sun Junyi

## phrase-pinyin-data（词组注音）

- 项目：mozillazg/phrase-pinyin-data — https://github.com/mozillazg/phrase-pinyin-data
- 使用文件：`large_pinyin.txt`（词组拼音，版本 0.20.1）
- 许可：MIT License
- Copyright (c) mozillazg

## pinyin-data（单字注音）

- 项目：mozillazg/pinyin-data — https://github.com/mozillazg/pinyin-data
- 使用文件：`pinyin.txt`（汉字拼音，版本 0.16.2）
- 许可：MIT License
- Copyright (c) mozillazg

## rime-essay / rime-essay-simp（essay.txt）— 已评估，未用于产物

- 项目：rime/rime-essay、rime/rime-essay-simp — https://github.com/rime/rime-essay-simp
- 使用文件：`essay-zh-hans.txt`（简体版 essay，即通常所说的 essay.txt）
- 许可：GNU Lesser General Public License v3.0（LGPL-3.0）
- 说明：v3 原计划用它作语料统计 bigram 共现，下载核查后确认它是 unigram
  词频表（239,959 行「词<TAB>权重」），不含句子上下文，无法统计词际共现，
  因此**未用于** bigrams.json 的生成，仅在 tools/data/ 留存备查，不进 App 包。
  若产品阶段改用其数据（如作 unigram 权重来源），需按 LGPL-3.0 复核义务。

## OpenSubtitles 简体中文字幕（bigram 口语语料）

- 项目：OpenSubtitles（经 OPUS 分发）— https://opus.nlpl.eu/OpenSubtitles.php
- 使用文件：`OpenSubtitles/v2018/mono/zh_cn.txt.gz` 的前 1,500,000 行
  （tools/data/corpus/subtitles_zh.txt），仅离线统计词际共现，字幕原文
  不进 App 包、不随产品分发。
- 用途：补充对话/口语体裁搭配（新闻与 NLI 语料系统性缺失聊天搭配）。
- 许可：字幕文本版权归各字幕作者/译者，OPUS 按其聚合条款分发。
  **产品阶段若继续使用由其派生的 bigram 数据，需单独复核该数据许可。**

## weibo_senti_100k 微博短文（bigram 口语语料）

- 项目：weibo_senti_100k（新浪微博情感数据集，经 Hugging Face
  dirtycomputer/weibo_senti_100k 镜像下载）— 原始收集见 ChineseNlpCorpus
- 使用文件：`weibo_senti_100k.csv` 的 review 列（约 12 万条），仅离线
  统计词际共现，原文不进 App 包、不随产品分发。
- 用途：补充现代社交口语搭配（发给我/发给你等即时通讯说法）。
- 许可：微博原文版权归各原作者，数据集面向研究分发。
  **产品阶段若继续使用由其派生的 bigram 数据，需单独复核该数据许可。**

## CLUE 公开数据集（bigram 语料）

- 项目：CLUE benchmark — https://www.cluebenchmarks.com / https://github.com/CLUEbenchmark/CLUE
- 使用文件（经其官方 Google Storage 分发下载）：
  - tnews（今日头条新闻标题分类）：train.json / dev.json 的 sentence 字段
  - cmnli（多体裁自然语言推理，含小说、电话口语体裁）：train.json / dev.json 的 sentence1 / sentence2
  - ocnli（中文自然语言推理，含 phone 体裁）：train.50k.json 的 sentence1 / sentence2
- 用途：仅离线统计「词A→词B」共现，派生出 Shared/bigrams.json 的两个权重；
  语料原文不进 App 包、不随产品分发。
- 许可：CLUE 数据集面向研究评测公开分发，各子数据集的原始来源许可不一
  （tnews 源自今日头条新闻文本，cmnli 部分译自 MultiNLI、部分源自 OCNLI）。
  **产品阶段若继续使用由其派生的 bigram 数据，需单独复核该数据许可。**

---

MIT License 全文（适用于以上三项数据）：

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
