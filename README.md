# TranslateKeyboard

An iOS keyboard with offline Chinese Pinyin input (T9 nine-grid + full
QWERTY) and **real-time LLM translation**: type Chinese, and a streaming
translation into your target language appears above the keys as you type —
tap it to insert. Latin-dominant input is automatically translated back
into Simplified Chinese.

Input is fully offline and on-device. Translation is the only networked
feature, and it is off by default: you enable it explicitly and point it
at **your own** OpenAI-compatible gateway endpoint with your own API key.

## Architecture

Three pieces, one Xcode project:

| Part | Where | What it does |
|---|---|---|
| Container app | `TranslateKeyboardApp/` | Settings (target language, tone, model, gateway endpoint + key), onboarding |
| Keyboard extension | `KeyboardExtension/` | T9 / QWERTY / symbols layouts, candidate bar, translation strip, candidate grid, haptics, space-drag cursor |
| Shared code | `Shared/` | Pinyin engine, settings store (App Group `UserDefaults`), streaming translation client |

- **Pinyin engine** (`LightPinyinEngine` behind the `PinyinEngine`
  protocol): word-level K-best dynamic-programming segmentation scored by
  log unigram frequencies plus a two-layer bigram model (a pruned
  logDice table + a raw count>=2 layer, ~1.3M pairs). All candidates for
  a code are reachable by scrolling; words and word pairs you actually
  pick are re-ranked upward on-device (`userWordFreq` / `userPairFreq`
  overlays, stored locally only, never uploaded).
- **Data package**: since v15 the lexicon and language model ship as one
  custom binary, `Shared/tkdata.tkb` (~9.4 MB, loads in ~0.08 s), built
  by `tools/build_tkb.py`. The source JSON tables (`dict.json`,
  `bigrams.json`, `unigrams.json`) are kept for inspection and as a
  fallback path.
- **Translation client** (`GatewayTranslator`): `POST {base}/chat/completions`
  with SSE streaming, 400 ms debounce, cancel-on-new-input, a 50-entry LRU
  cache, and dual output (A: faithful, B: colloquial — tap either, or open
  the version picker). Transient failures (TLS errors, timeouts, dropped
  connections, HTTP 5xx) are retried silently with backoff on a fresh
  connection, then a non-streaming request, then the cache; failures
  never surface error text in the UI. Requests to OpenAI reasoning models
  carry `reasoning_effort: "low"`.

## Lexicon and data licensing

The baseline lexicon (~87k entries) is generated entirely from
MIT-licensed data (jieba word frequencies + mozillazg pinyin data), and
the bigram counts come from openly available corpora. Full provenance,
versions, and license notes — including what was evaluated and rejected
on license grounds — are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
User-learned frequencies live only in the App Group defaults on the
device.

## Configure your own gateway

Translation talks to any OpenAI-compatible chat-completions endpoint.
There is no built-in server and no bundled key.

1. In `Shared/KeyboardSettings.swift`, set `defaultBaseURL` (currently
   the placeholder `https://your-gateway.example.com/v1`) to your
   endpoint — or leave it and type your endpoint + API key into the
   container app's settings screen at runtime.
2. Pick a fast, non-reasoning (or low-reasoning) model for the default;
   `gemini-2.5-flash-lite` and `gpt-oss-120b` are the two presets in
   `availableModels`.
3. On the device: enable the keyboard, grant **Full Access** (required
   for networking), open the container app, paste your key, and turn
   translation on.

> Privacy note: with translation on, the sentences you confirm are sent
> to the endpoint **you** configured. Nothing is sent anywhere else, and
> input itself works fully offline.

## Build

1. Open `TranslateKeyboard.xcodeproj` in Xcode 16+.
2. **Change the identifiers to your own**: the project ships with
   placeholder IDs — bundle ID `com.example.translatekeyboard`
   (extension: `...translatekeyboard.Keyboard`) and App Group
   `group.com.example.translatekeyboard`. Replace them consistently in
   the project settings, both `.entitlements` files, and
   `KeyboardSettings.appGroupID` with IDs registered under your own
   Apple Developer team, and select your team for signing (the project
   is set to Automatic signing with no team). Without this step the app
   and the extension cannot share settings and it will not run on a
   device.
3. Build & run the `TranslateKeyboard` scheme on a device (keyboards
   are not meaningfully testable in the simulator), then enable it under
   iOS Settings → General → Keyboard.

## Tools

Offline data / evaluation utilities live in `tools/`:

- `build_full_dict.py` — rebuild `dict.json` from the source data in
  `tools/data/` (see `tools/data/README.md` for what is and isn't
  redistributed).
- `build_bigrams.py` — recount bigrams from raw corpora (corpora not
  included; download links are in the script header).
- `build_tkb.py` — pack the lexicon + language model into `tkdata.tkb`.
- `simulate_engine.py --check` — mirror of the Swift engine used for
  regression checks (acceptance sentences, candidate rankings).
- `bench_translate.py` — compare candidate models on your own gateway
  (endpoint/key via `GATEWAY_BASE_URL` / `GATEWAY_API_KEY` env vars).
- `bench_load.swift`, `v18_harness/` — load-time benchmark and a
  retry/failure-behaviour test harness for the translation client.

## Status

Working prototype, iterated on real hardware. Known product-stage TODOs:
move the API key from App Group defaults to the Keychain, put a thin
proxy between the app and the gateway so no key ships client-side, and
fuzzy-pinyin / abbreviation input in the engine.

## License

MIT — see [LICENSE](LICENSE). Third-party data licenses are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and remain in effect.
