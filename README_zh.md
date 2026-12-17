<div align="center">

![banner](site/assets/banner.jpg)

把手机变成本地 AI Agent 运行时。

![Swift](https://img.shields.io/badge/Swift-6.0-orange?style=flat-square)
![iOS](https://img.shields.io/badge/iOS-17%2B-blue?style=flat-square)
![License](https://img.shields.io/badge/License-Apache%202.0-green?style=flat-square)
[![GitHub stars](https://img.shields.io/github/stars/kellyvv/PhoneClaw?style=flat-square)](https://github.com/kellyvv/PhoneClaw)

[官网](https://kellyvv.github.io/PhoneClaw/zh/) · [TestFlight](https://testflight.apple.com/join/YuUSwq78) · [English](README.md) · [隐私政策](https://kellyvv.github.io/PhoneClaw/privacy/) · [报告问题](https://github.com/kellyvv/phoneclaw/issues) · [功能建议](https://github.com/kellyvv/phoneclaw/issues)

</div>

<div align="center">

[核心能力](#核心能力) · [内置 Skill](#内置-skill-示例) · [技术文章](#技术文章) · [快速开始](#快速开始) · [Mac 远程](#6-使用-mac-客户端远程推理) · [自定义 Skill](#自定义-skill) · [常见问题](#常见问题) · [后续计划](#后续计划)

</div>

PhoneClaw 是面向手机和端侧设备的完全离线优先 AI Agent 框架。它在设备端运行 Gemma 4 E2B / E4B（LiteRT）和 MiniCPM-V 4.6，通过原生移动端 Skills 处理日历、提醒事项、通讯录、剪贴板、健康数据、图片理解、语音和灵动岛 LiveLand；需要实时信息时，可由用户显式触发联网搜索、网页读取或局域网 Mac Gateway 远程推理。

*本项目与 Android 自动化仓库 `rohanarun/phoneclaw`、GitHub 上的 `phoneclaw` 组织无关；Android 应用商店搜索结果中的同名 App 也是另一个产品。*

## 演示视频

<div align="center">
  <video src="https://github.com/user-attachments/assets/355bf2bf-d9cc-4354-aae0-c5d5cb0ca1ee" width="100%" height="auto" controls autoplay loop muted></video>
  <p><em>演示：PhoneClaw 在设备端通过 LiteRT 运行 Gemma 4，并执行原生 iOS Skills。</em></p>
</div>

## 最新更新

**2026-12-17**

- **对话与语音体验更稳**：生成中途点停止响应更干脆，下拉通知中心/控制中心不再误中断对话或录音，模型切换失败自动回退到原模型，LIVE 与灵动岛互切更顺滑
- **日常操作更安全准确**：删除联系人支持显式“二次确认后再执行”，联网搜索、中文日期时间理解、日历筛选与健康统计更准确
- **隐私与存储更省心**：零数据收集与零遥测，下载的本地模型自动排除 iCloud 备份，不占云空间
- **源码构建更简单**：全面切换为 Swift Package Manager 自动解析依赖，不再需要 CocoaPods

**2026-06-23**

- 新增 **LiveLand**：可以在灵动岛里使用 PhoneClaw，本地 AI 会边听边理解你的指令，并把执行结果直接显示出来
- 可以从桌面小组件、锁屏小组件、快捷指令、控制中心小组件和 App 内入口启动 LiveLand，非 iOS 27 系统也可以体验
- 任务执行过程更清楚：你能看到 PhoneClaw 已接收指令、正在理解、正在查询或执行、正在整理结果、已完成
- 支持更自然地完成手机任务：查询健康数据、创建提醒、安排日程、查找联系人、翻译内容等，不需要记固定命令
- 对不明确的时间、标题、联系人和删除/批量操作会先问清楚再执行，避免误删或创建错误内容
- LiveLand 仍然基于本地模型运行，默认不需要云端推理，也没有按次计费或 Token 限制
- TestFlight 体验链接：[https://testflight.apple.com/join/YuUSwq78](https://testflight.apple.com/join/YuUSwq78)

**2026-06-08**

- 新增 Mac 客户端 PhoneClaw Gateway：在 Mac 上常驻运行，通过 Bonjour 自动广播局域网服务，让 iPhone 端可以配对并使用 Mac 上的 Ollama、Codex CLI、Antigravity CLI 或自定义 OpenAI 兼容接口作为远程推理源
- iPhone 设置页新增「Mac 远程推理」入口：搜索同一局域网内的 Mac、在 Mac 端审批配对、选择 Mac 上的模型后即可回到聊天页使用
- 远程模型只在用户主动配对并选择后启用；如果 Mac 端选择 Ollama，推理留在你的 Mac 上；如果选择 CLI 或其它上游 provider，请以对应 provider 的数据处理方式为准
- 使用方法：先下载 [PhoneClawGateway-macOS-v0.1.1.zip](https://github.com/kellyvv/PhoneClaw/releases/download/mac-gateway-v0.1.1/PhoneClawGateway-macOS-v0.1.1.zip)，解压打开 `PhoneClawGateway.app`，允许本地网络权限，再到 iPhone 的「Mac 远程推理」里配对；详细步骤见 [使用 Mac 客户端远程推理](#6-使用-mac-客户端远程推理)

<details>
<summary>历史更新</summary>

### 2026-06-05

- PhoneClaw 已开放 TestFlight 测试：[加入 TestFlight](https://testflight.apple.com/join/YuUSwq78)
- 重构整体 Agent 框架：优化 Skill 结果语义、技能路由、工具调用链、上下文续问和多步骤任务处理
- 新增健康范围报告：支持按时间段汇总步数、距离、活动能量、心率、睡眠、运动、体重和心率变异性，并在本地生成健康摘要与趋势说明

### 2026-06-01

- PhoneClaw 已开放 TestFlight 测试：[加入 TestFlight](https://testflight.apple.com/join/YuUSwq78)
- 新增日历读取：可查询今天、明天、本周和未来 7 天日程，支持忙闲和空闲时间分析
- 优化联网搜索和长回复浏览：获取实时信息后可整理回答，模型输出时也能正常上下查看历史

### 2026-05-17

- PhoneClaw 已开放 TestFlight 测试：[加入 TestFlight](https://testflight.apple.com/join/YuUSwq78)
- 本地私人 Agent：运行在 iPhone 上，端侧完成推理和 Skill 调用，支持完全离线的本地路径

### 2026-05-12

- 发布 v1.4.0 — [下载地址](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.4.0)
- 新增 MiniCPM-V 4.6 多模态模型，支持图片问答和 LIVE 模式下的摄像头实时识别
- 修复了 LIVE 模式的多个已知问题

### 2026-05-07

- 新增 MTP 推测解码开关（实验性，Gemma 4 E4B 短回复场景可加速）。

### 2026-04-25

- 发布 v1.3.1 — [下载地址](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.3.1)
- 增加英文的 LIVE 模式并修复已知问题
- 发布 v1.3.0 — [下载地址](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.3.0)
- 增加英文版本，可根据系统语言自动切换；下载模块支持断点续传、后台下载与自动择优节点

### 2026-04-23

- 发布 v1.2.2 — 新增 GPU / CPU 推理切换；默认 CPU 推理以兼容 Sideloadly 签名内存上限
- ⚠️ **Sideloadly 签名 IPA 使用建议**：受签名软件内存限制，**E4B 模型只能用 CPU 推理**（选 GPU 会报错），建议直接使用 **E2B 模型**
- 💡 **有条件的用户推荐用 Xcode 自行编译安装**：不受侧载内存限制，E2B / E4B + GPU 可全开。[下载地址](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.2.2)

### 2026-04-20

- 发布未签名 IPA，可通过 [Sideloadly](https://sideloadly.io/) 签名安装，无需 Xcode。[下载地址](https://github.com/kellyvv/PhoneClaw/releases/tag/v1.1.0)

### 2026-04-18

- 新增 LIVE 模式语音模型 App 内直接下载

### 2026-04-17

- 新增 **LIVE 模式**：支持随时插话打断的实时语音对话，以及摄像头实时视觉识别

### 2026-04-10

- 新增健康数据 Skill（9 项本地 HealthKit 读取能力），引入跨轮 KV Cache 复用，首 token 响应提速约 3.5 倍

### 2026-04-09

- 改善多轮 Agent 路由能力：跨轮保持上下文不丢失，小模型也能稳定完成多轮工具调用

### 2026-04-08

- 模型下载新增 ModelScope 国内镜像；重构内存管理，按实际可用内存动态计算推理预算

### 2026-04-07

- 新增语音输入、思考模式开关、历史会话管理

### 2026-04-06

- 默认恢复空壳安装、手机端按需下载模型，补齐权限查看与基础 Skill 稳定性修复

</details>

## 核心能力

**本地私人 Agent**：在设备端完成推理和 Skill 调用。可用自然语言处理日历、提醒事项、通讯录、剪贴板、健康数据等本机任务。

**Mac 远程推理**：可选配对同一局域网内的 Mac，通过 PhoneClaw Gateway 使用 Mac 上的 Ollama、Codex CLI、Antigravity CLI 或自定义 OpenAI 兼容接口，让手机端保留原生体验，同时把重模型推理放到 Mac 上执行。

**图片理解与 LIVE 视觉**：拍照或从相册选图后直接提问，也可以在 LIVE 模式下开启摄像头，让模型实时理解当前画面。

**个人数据分析**：读取日程、健康数据、联系人、提醒事项等本机数据，生成摘要、忙闲分析和下一步建议。数据默认只在设备端处理。

**实时信息获取**：用户明确要求时，可联网搜索公开网页、读取网页正文，并把实时信息整理成可用回答。

**语音与灵动岛 LiveLand**：支持语音输入、LIVE 实时对话，以及从灵动岛和系统小组件直接发起免打字操作。

## 体验亮点

**基于文件的 Skill 系统**：每项能力对应一个 Markdown 文件（`SKILL.md`），新增或修改能力直观清晰、易于分享。

**手机端模型管理**：Gemma 4、MiniCPM-V 与 LIVE 语音模型均可在手机端直接下载、取消、续传与切换，下载的模型自动排除 iCloud 备份，不占云空间。

**完全离线优先与零遥测**：推理和本机 Skill 调用默认留在设备端，零埋点、零数据收集；联网搜索、网页读取与 Mac 远程推理只在用户显式触发时启用。

**更安全的操作确认**：对不明确的日期/标题、删除联系人等高风险操作会先追问或要求二次确认，避免误删误建。

**中英日三语一体**：配置页可选择自动、中文、English 或日本語，UI、默认提示词、内置 Skill 与 LIVE 语音自动同步切换。

## 技术文章

- [On-device Gemma on iPhone](Docs/ON_DEVICE_GEMMA.md)
- [PhoneClaw Skill System](Docs/SKILL_SYSTEM.md)
- [iOS Memory and Context Limits](Docs/IOS_MEMORY_LIMITS.md)

## 内置 Skill 示例

**日历**：用自然语言创建日历事件、查询日程与忙闲分析。

> "明天下午两点，在高科技园区约了个会，帮我加到日历"

> "我今天有哪些日程?"

> "帮我分析一下这周忙不忙"

**提醒事项**：创建定时提醒，到点弹出系统通知。

> "提醒我今晚八点发给老板那份文件"

**通讯录**：查询、保存、更新或删除联系人（删除前需二次确认），按手机号自动去重。

> "帮我存一下王总的电话 13812345678，字节跳动的"

> "检查下联系人张晓霞的电话多少"

**剪贴板**：读写系统剪贴板，可作为多步任务的数据中转。

> "把刚才那段文字复制到剪贴板"

**翻译**：任意语种互译，自动识别源语言。

> "把刚才那段话翻译成日语"

**健康数据**：读取 HealthKit 步数、距离、卡路里、心率、睡眠、运动记录。用户授权后在本地处理。

> "我今天走了多少步"

> "昨晚睡了多久"

> "本周步数怎么样"

> "我的静息心率是多少"

**联网搜索**：用户明确要求时搜索公开网页或读取 URL，把实时信息整理成回答。

> "联网搜索今天的 AI 新闻"

> "读取这个网页并总结: https://example.com"

## 快速开始

推荐安装方式：[TestFlight](https://testflight.apple.com/join/YuUSwq78)。安装后在「模型设置」下载模型，再按需开启 Skill 权限。

源码构建环境要求：**macOS + Xcode 26+**、**iOS 17+**、真机 + Apple ID（所有依赖通过 Swift Package Manager 自动解析）。

| 模型 | 适用场景 |
|------|---------|
| Gemma 4 E2B | 轻量款，聊天 / 翻译 / 单轮查询，A16 及以上 |
| Gemma 4 E4B | 完整款，多轮工具对话 + 复杂 agent 能力，建议 iPhone 15 Pro 及以上 |
| MiniCPM-V 4.6 | 多模态款，图片问答 / LIVE 摄像头实时识别，建议 A17 Pro 及以上 |

### 1. 克隆项目

```bash
git clone https://github.com/kellyvv/phoneclaw.git
cd phoneclaw
```

### 2. 打开工程

```bash
open PhoneClaw.xcodeproj
```

首次打开时，Xcode 会自动解析本地与远程 Swift Package 依赖。

### 3. 选择模型安装方式

**方案 A（推荐）— 空壳安装，手机端下载**

直接用 Xcode 把 App 安装到手机，打开后进入「模型设置」，在手机上直接下载 Gemma 4 E2B / E4B、MiniCPM-V 或 LIVE 语音模型。安装包更小、安装更快。

**方案 B — 打包 E2B 进 App**

Gemma 4 使用单个 `.litertlm` 文件。先用 Hugging Face CLI（`hf`，旧版为 `huggingface-cli`）下载到 `Models/`：

```bash
brew install hf
mkdir -p ./Models
hf download litert-community/gemma-4-E2B-it-litert-lm gemma-4-E2B-it.litertlm --local-dir ./Models
```

把 `Models/gemma-4-E2B-it.litertlm` 拖进 Xcode 的 `Build Phases > Copy Bundle Resources`（如需裁剪列表，同步修改 `LLM/Models/PredefinedModels.swift` 中的 `allModels`）。

> E2B 约 2.4 GB，E4B 约 3.4 GB。国内用户可设 `HF_ENDPOINT=https://hf-mirror.com` 加速，或从 ModelScope 镜像下载。`Models/` 已在 `.gitignore` 中，保留在本地。

**方案 C — 同时打包 E2B + E4B**

```bash
mkdir -p ./Models
hf download litert-community/gemma-4-E2B-it-litert-lm gemma-4-E2B-it.litertlm --local-dir ./Models
hf download litert-community/gemma-4-E4B-it-litert-lm gemma-4-E4B-it.litertlm --local-dir ./Models
```

将两个 `.litertlm` 文件都加入 Xcode 的 `Copy Bundle Resources`。

**LIVE 模式语音模型（支持中 / 英 / 日三语）**

推荐直接在 App 的「模型设置」里按需下载 LIVE 语音识别与合成模型（未下载时自动回退到系统语音）。如需构建时手动打包中文语音模型：

```bash
# ASR — 中文流式语音识别 (~160MB)
hf download csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30 \
  --local-dir ./Models/sherpa-asr-zh \
  --exclude "test_wavs/*" "*.md" ".gitattributes"

# TTS — 中文语音合成 (~125MB)
hf download csukuangfj/vits-zh-hf-keqing \
  --local-dir ./Models/vits-zh-hf-keqing \
  --exclude "*.py" "*.sh" ".gitattributes"
```

下载后以 folder reference 方式添加到 Xcode 的 `Copy Bundle Resources`。

### 4. 配置签名并运行

1. 选择 `PhoneClaw` target → `Signing & Capabilities`
2. 选择 Team，把 Bundle Identifier 改成你自己的唯一值
3. 连接 iPhone，按 `⌘R`

> 首次安装如提示信任证书：设置 → 通用 → VPN 与设备管理 → 信任。

### 5. 首次使用

- 右上角拼图：Skill 管理
- 右上角滑杆：模型设置 / 系统提示词 / 权限
- 空壳安装时，先在模型设置页下载模型，再按需开启权限，然后试试：

```
提醒我今晚八点发文件
帮我存一下王总的电话 13812345678
把刚才那段话翻译成英文
```

### 6. 使用 Mac 客户端远程推理

Mac 客户端用于把同一局域网内的 Mac 作为 iPhone 的可选远程推理源。手机端保留原生聊天与 Skill 体验，模型推理请求发到配对的 Mac。

**方式 A：下载 release（推荐）**

1. 下载 [PhoneClawGateway-macOS-v0.1.1.zip](https://github.com/kellyvv/PhoneClaw/releases/download/mac-gateway-v0.1.1/PhoneClawGateway-macOS-v0.1.1.zip)
2. 解压后打开 `PhoneClawGateway.app`
3. 首次打开请允许「本地网络」权限
4. 若 macOS 阻止首次启动，在 Finder 中右键 `PhoneClawGateway.app` 选择「打开」

Gateway 默认监听 `18080` 端口，并通过 Bonjour 广播 `_phoneclaw-llm._tcp` 服务。

**方式 B：从源码构建**

```bash
cd MacGateway
bash build-app.sh
open PhoneClawGateway.app
```

**配置 Mac 端运行源**

1. 打开 `PhoneClawGateway.app`
2. 选择运行源：**Ollama**、**Codex CLI**、**Antigravity CLI**，或自定义 **OpenAI 兼容接口**
3. 若使用 Ollama，先启动 Ollama 并拉取模型（如 `ollama pull gemma3:4b`），再回到 Gateway 点击扫描

**在 iPhone 上配对并使用**

1. 确保 iPhone 和 Mac 在同一局域网
2. 打开 PhoneClaw → 右上角滑杆 →「Mac 远程推理」
3. 点击局域网内的 Mac，在 Mac 端弹窗点「允许」
4. 选择 Mac 上的模型，回到聊天页即可使用

## 自定义 Skill

新增或定制 Skill 只需在 `Skills/Library/<skill-id>/` 下新增 `SKILL.md`，或在 App 内直接编辑（保存在 `Application Support/PhoneClaw/skills/<skill-id>/SKILL.md`）：

```yaml
---
name: MySkill
name-zh: 我的能力
description: 这个 Skill 的作用
version: "1.0.0"
icon: star
disabled: false
type: device          # device = 调系统 API; content = 纯 prompt 类; network = 访问公开互联网

triggers:
  - 关键词1

allowed-tools:
  - my-tool-name      # device 类必填; content 类可留空数组 []

examples:
  - query: "用户会怎么说"
    scenario: "什么场景会触发"
---

# Skill 指令

告诉模型何时调用工具、如何组织参数、何时直接回答。
```

- **`device`**：调用系统原生 iOS API（如 `calendar`、`clipboard`、`contacts`）
- **`content`**：纯文字处理，不调用工具（如 `translate`）
- **`network`**：用户明确要求时联网搜索或读取网页（如 `web-search`）

如需新增原生系统能力，在 `Tools/ToolRegistry.swift` 注册工具并在 `Tools/Handlers/` 实现对应处理器即可。

## 常见问题

**为什么安装后看不到权限弹窗？**
权限弹窗会在对应 Skill 首次访问系统能力时触发。如果此前点过拒绝，请到系统设置中手动开启。

**为什么切模型后加载失败？**
请确认模型已在手机端下载完成（或构建时已正确打进包内）且设备剩余内存充足。加载失败时，PhoneClaw 会自动保留此前可用的模型状态。

**为什么提醒事项创建失败？**
PhoneClaw 会优先复用现有可写提醒列表，没有时会尝试自动创建 `PhoneClaw` 列表；若仍失败，通常是系统提醒源本身不可写。

**为什么 iPhone 搜不到 Mac 客户端？**
请确认 `PhoneClawGateway.app` 正在运行且已允许 macOS 本地网络权限、两台设备在同一 Wi-Fi，且系统防火墙允许其接收局域网连接。

## 后续计划

### 1. 扩展更多 iOS 原生 API

- [ ] 文件与目录操作
- [x] 图片选择、描述与问答
- [ ] 照片库读取、整理与检索
- [ ] 备忘录 / Notes
- [x] 提醒事项到期提醒
- [ ] 通用本地通知
- [ ] 地图 / 位置相关能力
- [x] URL 网页读取与内容传递
- [ ] Safari / URL Scheme 打开外部 App
- [x] 通讯录查询、创建、更新与确认删除
- [x] 日历创建、日程读取、忙闲和空闲时间分析
- [x] 提醒事项创建
- [x] HealthKit 健康数据只读分析

### 2. 扩展更多 Skill

- [ ] 文件管理
- [x] 图片理解
- [ ] 照片整理
- [x] 日程创建、查询与忙闲分析
- [x] 个人信息管理：通讯录、日历、提醒事项、剪贴板、健康数据
- [ ] 本地知识库检索
- [x] 语音输入 / 语音播报
- [x] 联网搜索 / 网页读取
- [x] 翻译

### 3. 串联更多本地模型

- [x] 视觉 / 多模态模型
- [ ] OCR 模型
- [x] 语音识别模型
- [x] 语音合成模型
- [ ] Embedding / Reranker 模型
- [ ] 更小的工具参数提取模型
- [ ] 多模型协作与规划链路

### 4. 跨 App 自动化

- [x] LiveLand 快捷指令与桌面 / 锁屏 / 控制中心小组件启动
- [ ] 通用跨 App App Intents / Shortcuts 编排
- [ ] URL Scheme / Deep Link 跨 App 跳转
- [ ] Share Sheet / 分享扩展
- [x] 剪贴板中转
- [x] 系统提醒通知
- [ ] 系统通知唤起与跨 App 调度

### 5. 外部硬件与视觉扩展

- [x] LIVE 摄像头实时识别
- [ ] 外部视频输入
- [ ] 屏幕画面理解
- [ ] 外部硬件联动

## 参考链接

- [Hugging Face CLI 文档](https://huggingface.co/docs/huggingface_hub/guides/cli)
- [Hugging Face 下载文档](https://huggingface.co/docs/huggingface_hub/en/guides/download)
- [Gemma 4 E2B LiteRT 模型](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm)
- [Gemma 4 E4B LiteRT 模型](https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm)
- [Gemma 4 E2B (ModelScope 国内镜像)](https://modelscope.cn/models/litert-community/gemma-4-E2B-it-litert-lm)
- [Gemma 4 E4B (ModelScope 国内镜像)](https://modelscope.cn/models/litert-community/gemma-4-E4B-it-litert-lm)
- [MiniCPM-V 4.6 模型](https://huggingface.co/openbmb/MiniCPM-V-4_6)
- [OpenBMB MiniCPM-V iOS Demo](https://github.com/OpenBMB/MiniCPM-V-Apps)

## License

Apache 2.0
