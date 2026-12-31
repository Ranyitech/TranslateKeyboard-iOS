# tools/data — lexicon & language-model build inputs

Files kept in this repository (all openly licensed data; see
`THIRD_PARTY_NOTICES.md` at the repo root for provenance and licenses):

| File | Used by | Content |
|---|---|---|
| `jieba_dict.txt` | `build_full_dict.py` | Word list + frequencies (jieba, MIT) |
| `phrase_large_pinyin.txt` | `build_full_dict.py` | Phrase pinyin annotations (mozillazg/phrase-pinyin-data, MIT) |
| `pinyin.txt` | `build_full_dict.py` | Single-character pinyin (mozillazg/pinyin-data, MIT) |
| `layer1_bi.tsv.gz` | `build_tkb.py` | Raw word-pair (bigram) counts, count >= 2 |
| `layer1_uni.json` | `build_tkb.py` | Raw unigram counts |
| `testset.json` | `simulate_engine.py` / evaluation | Held-out sentence test sets |
| `essay.txt` | — (reference only) | rime-essay unigram table (LGPL-3.0). Evaluated and **not used** in any shipped artifact; kept for reference only. See `THIRD_PARTY_NOTICES.md`. |

## Not included

The raw text corpora used to count the bigrams (CLUE tnews/cmnli/ocnli,
OpenSubtitles zh subtitles, a Weibo sentiment set — roughly 200 MB) are
**not redistributed** in this repository: they are third-party datasets
with their own terms. The derived counts (`layer1_bi.tsv.gz`,
`layer1_uni.json`) and the pruned tables (`Shared/bigrams.json`,
`Shared/unigrams.json`) are included instead, which is everything needed
to rebuild `Shared/tkdata.tkb` and to reproduce the engine's behaviour.
To recount from raw text, download the corpora from their original
sources (listed in `tools/build_bigrams.py`) into `tools/data/corpus/`.
