#!/usr/bin/env python3
"""Benchmark OpenAI-compatible gateway models for keyboard real-time translation.

Measures streaming TTFT (first content token, reasoning excluded) and total time.

Configuration is via environment variables only — no endpoint or key is
hard-coded:

  GATEWAY_BASE_URL   e.g. https://your-gateway.example.com/v1
  GATEWAY_API_KEY    your API key (never printed)

Usage:
  GATEWAY_BASE_URL=https://your-gateway.example.com/v1 \
  GATEWAY_API_KEY=sk-... \
  python3 tools/bench_translate.py

Results are written to bench_translate_results.json in the current directory.
"""
import json, os, time, urllib.request, statistics, sys

BASE_URL = os.environ.get("GATEWAY_BASE_URL", "https://your-gateway.example.com/v1")
KEY = os.environ.get("GATEWAY_API_KEY", "")
if not KEY:
    sys.exit("GATEWAY_API_KEY is not set; export it first (see docstring).")
BASE = BASE_URL.rstrip("/") + "/chat/completions"

CASES = [
    ("en", "你好，我想去机场，请问多少钱？"),
    ("en", "这个方案我们下周三之前必须定下来，不然就来不及了。"),
    ("ja", "昨晚那个饭店的菜特别好吃，下次你来我带你去。"),
]
LANG = {"en": "English", "ja": "Japanese"}

def run(model, extra):
    rows = []
    for lang, text in CASES:
        body = {
            "model": model,
            "messages": [
                {"role": "system", "content": f"You are a translation engine. Translate the user text into {LANG[lang]}. Output the translation only, no explanations."},
                {"role": "user", "content": text},
            ],
            "max_tokens": 16000,
            "stream": True,
        }
        body.update(extra)
        req = urllib.request.Request(BASE, data=json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json"})
        t0 = time.time(); ttft = None; out = []; err = None; n_reason = 0
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                for raw in r:
                    line = raw.decode("utf-8", "ignore").strip()
                    if not line.startswith("data:"):
                        continue
                    payload = line[5:].strip()
                    if payload == "[DONE]":
                        break
                    try:
                        d = json.loads(payload)
                        delta = d["choices"][0].get("delta", {})
                    except Exception:
                        continue
                    if delta.get("reasoning") or delta.get("reasoning_content"):
                        n_reason += 1
                    c = delta.get("content")
                    if c:
                        if ttft is None:
                            ttft = time.time() - t0
                        out.append(c)
        except Exception as e:
            err = f"{type(e).__name__}: {e}"
        rows.append({"lang": lang, "ttft": None if ttft is None else round(ttft, 2),
                     "total": round(time.time() - t0, 2), "reason_chunks": n_reason,
                     "out": "".join(out)[:120], "err": err})
    ok = [r for r in rows if r["err"] is None and r["ttft"] is not None]
    return {"model": model, "extra": extra,
            "avg_ttft": round(statistics.mean(r["ttft"] for r in ok), 2) if ok else None,
            "avg_total": round(statistics.mean(r["total"] for r in ok), 2) if ok else None,
            "cases": rows}

# Candidate models to compare. Adjust to whatever your gateway serves.
CANDIDATES = [
    ("gpt-oss-120b", {}),
    ("gpt-oss-120b", {"reasoning_effort": "low"}),
    ("gemini-2.5-flash-lite", {}),
]

results = []
for model, extra in CANDIDATES:
    r = run(model, extra)
    results.append(r)
    print(json.dumps({"model": model, "extra": extra, "avg_ttft": r["avg_ttft"], "avg_total": r["avg_total"]}), flush=True)

with open("bench_translate_results.json", "w") as f:
    json.dump(results, f, ensure_ascii=False, indent=1)
print("DONE")
