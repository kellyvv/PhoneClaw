<div align="center">

![banner](site/assets/banner.jpg)

Turn your phone into a local AI agent runtime.

![Swift](https://img.shields.io/badge/Swift-6.0-orange?style=flat-square)
![iOS](https://img.shields.io/badge/iOS-17%2B-blue?style=flat-square)
![License](https://img.shields.io/badge/License-Apache%202.0-green?style=flat-square)
[![GitHub stars](https://img.shields.io/github/stars/kellyvv/PhoneClaw?style=flat-square)](https://github.com/kellyvv/PhoneClaw)

[Website](https://kellyvv.github.io/PhoneClaw/) · [TestFlight](https://testflight.apple.com/join/YuUSwq78) · [中文](README_zh.md) · [Privacy Policy](https://kellyvv.github.io/PhoneClaw/privacy/) · [Report an Issue](https://github.com/kellyvv/phoneclaw/issues) · [Request a Feature](https://github.com/kellyvv/phoneclaw/issues)

</div>

<div align="center">

[Core Features](#core-features) · [Built-in Skills](#built-in-skill-examples) · [Technical Notes](#technical-notes) · [Quick Start](#quick-start) · [Mac Remote](#6-use-the-mac-client-for-remote-inference) · [Custom Skills](#custom-skills) · [FAQ](#faq) · [Roadmap](#roadmap)

</div>

PhoneClaw is a local-first AI agent framework for phones and edge devices. It runs Gemma 4 E2B / E4B (via LiteRT) and MiniCPM-V 4.6 on device, executes native mobile Skills for Calendar, Reminders, Contacts, Clipboard, Health data, image understanding, voice, and LiveLand, and lets you explicitly trigger Web Search, webpage reading, or LAN-based Mac Gateway inference when a task needs it.

*PhoneClaw (this project) is unrelated to the Android automation repo "rohanarun/phoneclaw" or the "phoneclaw" GitHub organization. Android app-store search results may also show a separate app with the same name.*

## Demo

<div align="center">
  <video src="https://github.com/user-attachments/assets/355bf2bf-d9cc-4354-aae0-c5d5cb0ca1ee" width="100%" height="auto" controls autoplay loop muted></video>
  <p><em>Demo: PhoneClaw running Gemma 4 on-device via LiteRT and executing native iOS Skills.</em></p>
</div>

## Latest Updates

**2026-12-17**

- **Smoother chat & voice experience**: stopping generation mid-reply responds cleanly, pulling down Notification Center or Control Center no longer interrupts active replies or voice recording, failed model switches automatically roll back to the previous model, and switching between LIVE and LiveLand is seamless
- **Safer and more accurate everyday tasks**: deleting a contact now requires explicit two-step confirmation before running, and Web Search, natural date/time parsing, Calendar filtering, and Health summaries are more accurate
- **Cleaner privacy & storage defaults**: zero analytics or data collection, and downloaded local models are automatically excluded from iCloud backups
- **Simpler source builds**: dependencies are resolved automatically via Swift Package Manager — no CocoaPods required

**2026-06-23**

- Added **LiveLand**: use PhoneClaw from Dynamic Island. The local AI listens, understands your request, runs the task, and shows the result right there
- Launch LiveLand from Home Screen widgets, Lock Screen widgets, Shortcuts, Control Center widgets, or inside the app. It also works on non-iOS 27 systems
- Clearer live task progress: see when PhoneClaw received your command, is understanding it, is querying or executing, is preparing the result, and is done
- More natural phone tasks: ask for health data, create reminders, schedule calendar events, find contacts, translate text, and more through natural language
- Safer actions: unclear times, titles, contacts, deletes, and bulk operations ask for clarification or confirmation before running
- LiveLand runs on local models by default, with a fully offline local path and no per-call token billing
- TestFlight link: [https://testflight.apple.com/join/YuUSwq78](https://testflight.apple.com/join/YuUSwq78)

**2026-06-08**

- Added the PhoneClaw Gateway Mac client: keep it running on your Mac, advertise it over Bonjour, then pair from iPhone to use Mac-side Ollama, Codex CLI, Antigravity CLI, or custom OpenAI-compatible endpoints as a remote inference source
- Added a `Mac Remote` page in iPhone settings: discover Macs on the same LAN, approve pairing on the Mac, choose a Mac-side model, then use it directly from chat
- Remote models are only used after you explicitly pair a Mac and select one. With Ollama, inference stays on your Mac; with CLI or other upstream providers, data handling follows that provider's policy
- How to use: download [PhoneClawGateway-macOS-v0.1.1.zip](https://github.com/kellyvv/PhoneClaw/releases/download/mac-gateway-v0.1.1/PhoneClawGateway-macOS-v0.1.1.zip), unzip it, open `PhoneClawGateway.app`, allow Local Network permission, then pair from `Mac Remote` on iPhone; see [Use the Mac client for remote inference](#6-use-the-mac-client-for-remote-inference)

<details>
<summary>Update history</summary>

### 2026-06-05

- PhoneClaw is live on TestFlight — [Join TestFlight](https://testflight.apple.com/join/YuUSwq78)
- Rebuilt the overall Agent framework: improved Skill result semantics, routing, tool-call chains, contextual follow-ups, and multi-step task handling
- Added Health range reports: summarize steps, distance, active energy, heart rate, sleep, workouts, weight, and HRV across a selected time range locally

### 2026-06-01

- PhoneClaw is live on TestFlight — [Join TestFlight](https://testflight.apple.com/join/YuUSwq78)
- Added Calendar read support: query today's, tomorrow's, this week's, and next 7 days' schedule, with busyness and free-time analysis
- Improved Web Search and long-answer browsing: realtime information can be summarized, and history remains scrollable while the model is responding

### 2026-05-17

- PhoneClaw is live on TestFlight — [Join TestFlight](https://testflight.apple.com/join/YuUSwq78)
- A private local Agent running on iPhone, performing inference and Skill calls entirely on-device with a fully offline local path

### 2026-05-12

- Released v1.4.0 — [Download](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.4.0)
- Added MiniCPM-V 4.6 multimodal model — image Q&A and real-time camera recognition in LIVE mode
- Fixed several known issues in LIVE mode

### 2026-05-07

- Added MTP speculative decoding toggle (experimental — speeds up Gemma 4 E4B on short replies).

### 2026-04-25

- Released v1.3.1 — [Download](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.3.1)
- Added English LIVE mode and bug fixes
- Released v1.3.0 — [Download](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.3.0)
- Added English localization — switches automatically with system language
- Refactored downloads: resumable downloads, background downloads, and automatic fastest-mirror selection

### 2026-04-23

- Released v1.2.2 — added GPU / CPU backend toggle in settings; CPU default fits within Sideloadly-signed memory caps
- ⚠️ **Sideloadly-signed IPA note**: due to sideload memory limits, **E4B only works on CPU** (GPU will fail). We recommend **E2B** under sideload signing
- 💡 **Building from source with Xcode**: Xcode development signing isn't subject to sideload memory limits, so E2B / E4B + GPU work at full speed. [Download](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.2.2)

### 2026-04-20

- Released unsigned IPA installable via [Sideloadly](https://sideloadly.io/) without Xcode. [Download](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.1.0)

### 2026-04-18

- Added in-app download for LIVE mode voice models directly from Settings

### 2026-04-17

- Added **LIVE Mode**: real-time voice conversation with barge-in interruption and optional live camera vision

### 2026-04-10

- Added Health Skill (9 HealthKit read tools) and cross-turn KV cache reuse (~3.5x faster time-to-first-token on follow-ups)

### 2026-04-09

- Major multi-turn Agent router improvements so smaller on-device models reliably preserve skill context across turns

### 2026-04-08

- Added ModelScope mirror for faster downloads in mainland China and dynamic memory-aware inference budgeting

### 2026-04-07

- Added voice input, Thinking Mode toggle, and chat session history

### 2026-04-06

- Defaulted to lightweight shell install with on-device model downloads, permissions view, and core Skill stability fixes

</details>

## Core Features

**Private Local Agent**: Run inference and Skill calls directly on device. Use natural language to handle Calendar, Reminders, Contacts, Clipboard, Health data, and other local tasks.

**Mac Remote Inference**: Optionally pair with a Mac on the same LAN through PhoneClaw Gateway and use Mac-side Ollama, Codex CLI, Antigravity CLI, or custom OpenAI-compatible endpoints while keeping the native iPhone chat and Skill experience.

**Image Understanding & LIVE Vision**: Ask questions about photos from the camera or photo library, or turn on the camera in LIVE mode so the model understands what you see in real time.

**Personal Data Analysis**: Read local schedules, Health data, contacts, reminders, and clipboard content to generate summaries, busy/free analysis, and next-step suggestions — processed on device by default.

**Realtime Information**: When explicitly requested, search public webpages, read webpage content, and summarize live information into a clear answer.

**Voice & LiveLand**: Supports voice input, real-time LIVE voice conversations, and hands-free LiveLand commands right from the Dynamic Island.

## Key Highlights

**File-Driven Skill System**: Each capability is defined by a Markdown file (`SKILL.md`). Adding or customizing a capability stays simple, readable, and easy to share.

**On-Device Model Management**: Download, pause, resume, cancel, and switch Gemma 4, MiniCPM-V, and LIVE voice models directly on iPhone — with automatic iCloud backup exclusion so large weights don't consume your iCloud storage.

**Offline-First & Zero Telemetry**: Inference and local Skills run on device by default, with zero analytics or data collection. Web Search, webpage reading, and Mac remote inference only run when you explicitly trigger or enable them.

**Safer Actions by Design**: Unclear dates, missing details, or destructive operations (such as deleting contacts) ask for clarification or explicit confirmation before running.

**Multilingual (Chinese / English / Japanese)**: Switch between Auto, Chinese, English, and Japanese in Settings — UI, default prompts, built-in Skills, and LIVE voice stay in sync.

## Technical Notes

- [On-device Gemma on iPhone](Docs/ON_DEVICE_GEMMA.md)
- [PhoneClaw Skill System](Docs/SKILL_SYSTEM.md)
- [iOS Memory and Context Limits](Docs/IOS_MEMORY_LIMITS.md)

## Built-in Skill Examples

**Calendar**: Create events, query schedules, and analyze busy or free time in natural language.

> "Schedule a meeting at Hightech Park tomorrow at 2pm"

> "What is on my calendar today?"

> "How busy am I this week?"

**Reminders**: Set timed reminders that trigger system notifications on schedule.

> "Remind me tonight at 8 to send the file to my boss"

**Contacts**: Search, save, update, or delete contacts (with confirmation before deletion), automatically deduped by phone number.

> "Save Wang's number 13812345678, he's from Bytedance"

> "Check Sarah Lee's phone number"

**Clipboard**: Read and write the system clipboard, handy for passing text across multi-step tasks.

> "Copy that text to the clipboard"

**Translate**: Translate between any pair of languages with automatic source language detection.

> "Translate that last line into Japanese"

**Health Data**: Read HealthKit steps, distance, calories, heart rate, sleep, and workout records after authorization. All processing stays on device.

> "How many steps did I take today?"

> "How did I sleep last night?"

> "How are my steps this week?"

> "What's my resting heart rate?"

**Web Search**: When explicitly requested, search public webpages or read a URL and summarize live information.

> "Search the web for today's AI news"

> "Read and summarize this page: https://example.com"

## Quick Start

Recommended install: [TestFlight](https://testflight.apple.com/join/YuUSwq78). After installing, download a model in `Model Settings`, then enable the Skill permissions you need.

Building from source requires: **macOS + Xcode 26+**, **iOS 17+**, and a physical iPhone with an Apple ID (all dependencies resolve automatically via Swift Package Manager).

| Model | Recommended use |
|-------|-----------------|
| Gemma 4 E2B | Lightweight: chat / translation / single-turn queries, A16 and above |
| Gemma 4 E4B | Full-featured: multi-turn tools and complex agent tasks, iPhone 15 Pro and above |
| MiniCPM-V 4.6 | Multimodal: image Q&A / real-time camera in LIVE mode, A17 Pro and above |

### 1. Clone the repository

```bash
git clone https://github.com/kellyvv/phoneclaw.git
cd phoneclaw
```

### 2. Open the project

```bash
open PhoneClaw.xcodeproj
```

Xcode automatically resolves local and remote Swift Package dependencies on first open.

### 3. Choose how to install models

**Option A (Recommended) — Shell install + download on iPhone**

Build and install the lightweight app from Xcode, open `Model Settings` on your iPhone, and download Gemma 4 E2B, E4B, MiniCPM-V, or LIVE voice models directly on device.

**Option B — Bundle E2B into the app**

Gemma 4 uses single `.litertlm` files. Download locally using the Hugging Face CLI (`hf`, or `huggingface-cli` on older versions):

```bash
brew install hf
mkdir -p ./Models
hf download litert-community/gemma-4-E2B-it-litert-lm gemma-4-E2B-it.litertlm --local-dir ./Models
```

Then drag `Models/gemma-4-E2B-it.litertlm` into Xcode under `Build Phases > Copy Bundle Resources`, and update `allModels` in `LLM/Models/PredefinedModels.swift` if you want to restrict shown options.

> E2B is ~2.4 GB and E4B is ~3.4 GB. In mainland China, set `HF_ENDPOINT=https://hf-mirror.com` or use the ModelScope mirror. `Models/` is gitignored and stays local.

**Option C — Bundle both E2B and E4B**

```bash
mkdir -p ./Models
hf download litert-community/gemma-4-E2B-it-litert-lm gemma-4-E2B-it.litertlm --local-dir ./Models
hf download litert-community/gemma-4-E4B-it-litert-lm gemma-4-E4B-it.litertlm --local-dir ./Models
```

Add both `.litertlm` files to `Copy Bundle Resources` in Xcode.

**LIVE Mode voice models (Chinese / English / Japanese)**

We recommend downloading LIVE ASR and TTS models directly inside the app's `Model Settings` (Chinese, English, and Japanese are supported, with automatic fallback to system speech if not downloaded). If you prefer bundling Chinese voice models manually at build time:

```bash
# ASR — Chinese streaming speech recognition (~160MB)
hf download csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30 \
  --local-dir ./Models/sherpa-asr-zh \
  --exclude "test_wavs/*" "*.md" ".gitattributes"

# TTS — Chinese text-to-speech (~125MB)
hf download csukuangfj/vits-zh-hf-keqing \
  --local-dir ./Models/vits-zh-hf-keqing \
  --exclude "*.py" "*.sh" ".gitattributes"
```

Add the folders as folder references under `Copy Bundle Resources`.

### 4. Configure signing and run

1. Select the `PhoneClaw` target → `Signing & Capabilities`
2. Choose your Team and set a unique Bundle Identifier
3. Connect your iPhone and press `⌘R`

> On first install, if prompted to trust the developer certificate: `Settings → General → VPN & Device Management → Trust`.

### 5. First use

- Top-right puzzle icon: Skill management
- Top-right slider icon: Model settings / System prompt / Permissions
- Download a model first, enable permissions as needed, and try:

```
Remind me tonight at 8 to send the file
Save Wang's phone number 13812345678
Translate that last line into Japanese
```

### 6. Use the Mac client for remote inference

The Mac client turns a Mac on the same LAN into an optional remote inference source while keeping PhoneClaw's native chat UI and Skills on your iPhone.

**Option A: Download the release (recommended)**

1. Download [PhoneClawGateway-macOS-v0.1.1.zip](https://github.com/kellyvv/PhoneClaw/releases/download/mac-gateway-v0.1.1/PhoneClawGateway-macOS-v0.1.1.zip)
2. Unzip and open `PhoneClawGateway.app`
3. Allow macOS Local Network permission on first launch
4. If macOS blocks first launch, right-click `PhoneClawGateway.app` in Finder and choose `Open`

Gateway listens on port `18080` by default and advertises `_phoneclaw-llm._tcp` over Bonjour.

**Option B: Build from source**

```bash
cd MacGateway
bash build-app.sh
open PhoneClawGateway.app
```

**Configure a Mac runtime source**

1. Open `PhoneClawGateway.app`
2. Choose a runtime source: **Ollama**, **Codex CLI**, **Antigravity CLI**, or a custom **OpenAI-compatible endpoint**
3. For Ollama, install and start Ollama, pull a model (for example `ollama pull gemma3:4b`), then tap Scan in Gateway

**Pair from your iPhone**

1. Ensure your iPhone and Mac are on the same Wi-Fi / LAN
2. Open PhoneClaw → top-right slider → `Mac Remote`
3. Tap your Mac and approve pairing on the Mac prompt
4. Select a Mac model and return to chat

## Custom Skills

Add or customize a Skill by placing a `SKILL.md` under `Skills/Library/<skill-id>/` (or editing in-app under `Application Support/PhoneClaw/skills/<skill-id>/SKILL.md`):

```yaml
---
name: MySkill
name-zh: 我的能力
description: What this skill does
version: "1.0.0"
icon: star
disabled: false
type: device          # device = native API; content = prompt-only; network = public internet

triggers:
  - keyword1

allowed-tools:
  - my-tool-name      # required for device; empty [] for content

examples:
  - query: "How a user might phrase it"
    scenario: "When this skill should trigger"
---

# Skill Instructions

Tell the model when to call tools, how to structure arguments, and when to answer directly.
```

- **`device`**: calls native iOS APIs (e.g., `calendar`, `clipboard`, `contacts`)
- **`content`**: prompt-only processing with no tool execution (e.g., `translate`)
- **`network`**: explicit public web search or webpage reading (e.g., `web-search`)

If your Skill introduces a new native tool, register it in `Tools/ToolRegistry.swift` and implement its handler under `Tools/Handlers/`.

## FAQ

**Why don't permission dialogs appear right after install?**
Dialogs appear when a Skill first accesses that system capability. If you previously denied access, re-enable it in iOS Settings.

**Why does switching models fail to load?**
Check that the model has finished downloading on your phone (or was included in the bundle for custom builds) and that enough memory is available. If loading fails, PhoneClaw automatically keeps your previous working model active.

**Why does creating a reminder fail?**
PhoneClaw reuses an existing writable reminder list first, or creates a `PhoneClaw` list if none exists. If it still fails, the system reminder account is likely read-only.

**Why can't my iPhone discover the Mac client?**
Make sure `PhoneClawGateway.app` is running, Local Network permission is enabled on macOS, both devices are on the same Wi-Fi, and the macOS firewall allows incoming LAN connections.

## Roadmap

### 1. More iOS native APIs

- [ ] File and directory access
- [x] Image picking, description, and Q&A
- [ ] Photo library reading, organization, and search
- [ ] Notes
- [x] Reminder due-time alerts
- [ ] General local notifications
- [ ] Maps and location
- [x] URL webpage reading and context passing
- [ ] Safari / URL Scheme handoff to external apps
- [x] Contacts search, create, update, and confirmed deletion
- [x] Calendar creation, schedule reading, busyness, and free-time analysis
- [x] Reminder creation
- [x] Read-only HealthKit analysis

### 2. More Skills

- [ ] File management
- [x] Image understanding
- [ ] Photo organization
- [x] Schedule creation, querying, and busyness analysis
- [x] Personal information management: contacts, calendar, reminders, clipboard, and Health data
- [ ] Local knowledge base search
- [x] Voice input / text-to-speech
- [x] Web Search / webpage reading
- [x] Translation

### 3. More local models

- [x] Vision / multimodal model
- [ ] OCR model
- [x] Speech recognition model
- [x] Speech synthesis model
- [ ] Embedding / Reranker model
- [ ] Smaller tool argument extraction model
- [ ] Multi-model planning and collaboration pipeline

### 4. Cross-app automation

- [x] LiveLand launch via Shortcuts and Home / Lock Screen / Control Center widgets
- [ ] General cross-app App Intents / Shortcuts orchestration
- [ ] URL Scheme / Deep Link handoff
- [ ] Share Sheet extensions
- [x] Clipboard relay
- [x] System reminder notifications
- [ ] System notification wake-up and cross-app orchestration

### 5. External hardware and visual input

- [x] LIVE camera real-time recognition
- [ ] External video input
- [ ] Screen understanding
- [ ] External hardware integration

## References

- [Hugging Face CLI documentation](https://huggingface.co/docs/huggingface_hub/guides/cli)
- [Hugging Face download guide](https://huggingface.co/docs/huggingface_hub/en/guides/download)
- [Gemma 4 E2B LiteRT model](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm)
- [Gemma 4 E4B LiteRT model](https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm)
- [Gemma 4 E2B (ModelScope mirror)](https://modelscope.cn/models/litert-community/gemma-4-E2B-it-litert-lm)
- [Gemma 4 E4B (ModelScope mirror)](https://modelscope.cn/models/litert-community/gemma-4-E4B-it-litert-lm)
- [MiniCPM-V 4.6 model](https://huggingface.co/openbmb/MiniCPM-V-4_6)
- [OpenBMB MiniCPM-V iOS Demo](https://github.com/OpenBMB/MiniCPM-V-Apps)

## License

Apache 2.0
