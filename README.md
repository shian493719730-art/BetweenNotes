# 间响

一件常驻后台的 macOS 音乐作品。首次设置后，应用在未来 1–30 天内选一个时刻，播放一首原创纯音乐。默认窗口为 7 天，每个窗口播放一次。最低系统版本为 macOS 14。

## 首次设置

1. 按下方步骤构建，然后打开《间响》。
2. 点击「申请 API 密钥」，在 Anthropic Console 创建 Developer API key。若需要额度，到「查看与购买 API 额度」处理。Claude 聊天订阅和 API 用量独立计费。回到应用的密码框粘贴，点击「验证并保存」。通过界面设置的密钥默认保存在本机钥匙串。安装者也可在应用数据目录提供仅当前用户可读的 `anthropic.key`，应用优先使用该配置。验证读取模型元数据，额度是否满足生成要等首次推理才能确认。
3. 在「连接 Stable Audio」输入自己的 Stability API 密钥，验证后存入《间响》的钥匙串。生成与 CueSpool 共用 Stable Audio 3.0 的提示、异步请求和 WAV 母带处理。本机启用 CueSpool 账户共享时，《间响》直接读取同一条钥匙串记录，权限由 macOS 管理。
4. 从设置窗或菜单栏「间响 → 来源与记忆」逐个开启需要的来源。首次安装或从旧版迁移时，开关等待明确选择。相册和日历还需 macOS 授权。点击「立即生成试听」会单独创作一首，使用这次采集到的线索。选时间窗口后点击「开始等待」，设置窗关闭。Mac 在触发时休眠且唤醒时仍在窗口内，可以补播。越过窗口才醒来会记为过期。
5. 成品 WAV 在 `~/Library/Application Support/BetweenNotes/works/` 下对应作品的目录里。了解来源或失败阶段可以查看同层的 `runtime.jsonl`，日志只记状态、计数、调用结果和播放信息。

[密钥申请](https://platform.claude.com/docs/en/get-api-key) · [官方账单](https://platform.claude.com/spending/billing) · [API 单独计费说明](https://support.claude.com/en/articles/9876003-why-is-claude-api-usage-billed-separately-from-my-paid-claude-plan) · [Stable Audio 3.0](https://docs.stability.ai/api-reference/stable-audio/text-to-audio)

## 来源审查

| 来源 | 首版结论 | 授权、稳定性、情感价值与成本 |
|---|---|---|
| Mac 授权目录 | 纳入 | 开启后检查桌面、文稿、下载和应用导入目录第一层近期变动的 TXT／Markdown，受系统文件夹权限约束。内容能支持主题与事件。由于无法识别作者，降权处理情绪词。 |
| macOS 日历、同步到 Mac 的 iPhone 日历 | 纳入 | EventKit 读取需要系统的完整日历访问许可，应用只使用最近事件标题做本机分类。同步可复用用户已有配置，计划事件的情感价值中等。 |
| Mac 相册、同步到 Mac 的 iPhone 相册 | 纳入 | PhotoKit 系统授权，Vision 本机分类。获准后，每批最多读 96 张本机图片或视频缩略图，读过的位置会记录。只存在云端的原件不会主动下载。 |
| iPhone 备忘录、健康及其他应用 | 暂不纳入 | 备忘录的应用脚本字典提供明文内容和修改时间，仍需通过系统自动化授权及产品级验证，所以当前未接入。HealthKit 框架在 Mac 上没有本地 HealthKit 数据仓库。 |
| 微信个人聊天 | 预览与逐条实验 | 可选择 Mac 微信的可见预览，或使用独立的 Agent WeChat 本机服务订阅普通私聊和群聊的新文字事件。 |
| 网易云音乐 Mac | 降级 | 自动定位已知的本机客户端存储，只读实际播放历史表。客户端内部格式和时效无承诺，回补当前可读播放表，记录时间、曲名、艺人和听歌时长档。完整播放次数和流派依赖更可靠的源数据，当前不推测。歌名和艺人只存加密本机记忆。 |
| ChatGPT、Claude 对话 | 降级 | 开启后读取常见的官方导出和本机 Codex、Claude Code 会话文件。用户发言和 AI 回复分别保存为用户证据和内容背景，排除工具、系统和密钥片段。Codex 的内部格式可能随版本变化。网页账户的历史同步还未接入。 |

[EventKit](https://developer.apple.com/documentation/eventkit/accessing-the-event-store) · [PhotoKit](https://developer.apple.com/videos/play/wwdc2022/10132/) · [Vision](https://developer.apple.com/documentation/vision/vnclassifyimagerequest) · [HealthKit](https://developer.apple.com/documentation/healthkit/about-the-healthkit-framework) · [微信服务协议](https://weixin.qq.com/agreement?lang=zh_CN) · [ChatGPT 导出](https://help.openai.com/en/articles/7260999-exporting-your-chatgpt-history-and-data) · [Claude 导出](https://support.claude.com/en/articles/9450526-export-your-claude-data)

### 相册模型选择

采用系统自带的 Vision 分类器。它能在 Mac 上直接运行，无需下载权重，首版仅需车辆、自然、室内、户外等粗粒度线索。对识别家庭成员、具体事件或判断照片中的情绪没有做准确性验证。

| 参考实现 | 适合做什么 | 本机代价与许可 |
|---|---|---|
| OpenCLIP | 标签相似度与图片聚类，可细分场景和物体 | Python、PyTorch 和具体权重。代码 MIT，部署前需按所选权重另查许可。 |
| Florence-2-base | 可生成描述并定位物体，证据更丰富 | 模型卡标为 MIT，需要权重和推理环境。自由描述也更容易加入照片里没有的细节。 |
| MobileCLIP2 | 紧凑的图文相似度模型 | 代码 MIT，官方权重限研究用途。 |

[OpenCLIP](https://github.com/mlfoundations/open_clip) · [Florence-2-base](https://huggingface.co/microsoft/Florence-2-base) · [MobileCLIP 权重条款](https://github.com/apple-aiml-research/ml-mobileclip/blob/main/LICENSE_MODELS)

## 后台链路

```mermaid
flowchart LR
  A[用户授权的本机来源] --> B[本机提取类别与出处]
  B --> C[SQLite 加密记忆]
  C --> D[有限脱敏标签]
  D --> E[Claude 合并线索并给出情绪及反证]
  E --> F[通用音乐描述]
  F --> G[Stable Audio 3.0 输出 WAV]
  G --> H[CueSpool 音轨检查与母带处理]
  H --> I[到时播放一次]
```

- 本机先分批回补近 180 天的可读历史，网易云当前播放表可完整回补。会话按文件字节位置增量读取，先后批次和持久化游标一起写入 SQLite。照片和视频缩略图记录已处理资产。后台在回补中每 45 秒继续处理，常规每 10 分钟刷新。播放完成后继续采集。
- 证据以 AES-GCM 加密保存，包含时间、去重标识、标签及原始出处。创作查阅近 365 天本机记录，区分近 3 天、两周、三个月和更早的线索，从各时间段保留来源代表，最多发送 36 条脱敏线索。Claude 使用来源类别、相对时间档、标签、次数档和是否跨日反复来推断情绪与证据。生成请求经有限词汇转换为通用音乐描述，Stable Audio 只接收曲风、配器、速度、时长、编曲与音乐情绪。用户原文、照片、录音、人名和路径留在 Mac。
- 音乐沿用 CueSpool 的第一拍进入动机、低声部或和声立即支撑、桥段及第一次推进前置、自然收束和无人声要求。正式作品请求 120 秒，立即试听请求 60 秒。沿用 WAV 时长、静音、削波与电平检查，以及 18 毫秒边缘渐变母带处理。主观听感需试听。
- Claude 暂不可用时，有独立双源支持的长期主题可继续；普通情绪型后台候选保持安静。Stable Audio 音轨未通过验证、连接失败或额度不足时，该次不能用本机合成代替。

- 播放意向先持久化再打开音频，重复启动不会重播。若在这两步之间崩溃，系统无法准确判定观众是否已经听见。避免重复优先，因此可能漏播一次。

[Claude 结构化输出](https://platform.claude.com/docs/en/build-with-claude/structured-outputs) · [Claude 错误响应](https://platform.claude.com/docs/en/api/errors) · [macOS 登录项](https://developer.apple.com/documentation/servicemanagement/smappservice)

## 微信逐条接入（实验）

需要你自行安装、启动并登录 [Agent WeChat](https://github.com/thisnick/agent-wechat)。间响只连接本机默认地址 `127.0.0.1:6174`。在 Agent WeChat 为指定账号创建单独的 `read` 令牌。账号 ID 与令牌可在「来源与记忆 → 微信逐条（实验）」保存。令牌保存在 macOS 钥匙串，保存后须单独开启读取。

连接或断线重连时从最新事件开始，逐条核对来源方向和原始发送时间，只接收普通私聊与群聊的新文字。间响跳过发送、补收、文件传输助手和无法归类的会话，正文仅在本机用于提取标签。间响仅调用查询和订阅接口。关闭来源或令牌失效会停止监听并取消相关待播。记忆列表支持删除单条或清空此渠道。

Agent WeChat 是独立客户端，拥有自己的权限与存储。实测登录后它仍会自动补收消息，所以**此方案仅把间响的采集限制在新消息，无法保证上游不保留补收或其他同步数据**。退出间响、关闭此来源或清除间响的记忆时，Agent WeChat 的连接和存储由它自己管理。普通私聊和群聊的真实新消息连续到达仍待端到端验证。

原有「微信新消息」来源使用 macOS 辅助功能，只能读可见会话的最新预览。试用逐条路线时可暂停预览来源，避免重复记录。

[Agent WeChat 登录流程](https://thisnick.github.io/agent-wechat/zh-cn/start/connect/) · [事件接口](https://thisnick.github.io/agent-wechat/zh-cn/reference/http/events/) · [令牌权限](https://thisnick.github.io/agent-wechat/zh-cn/api/tokens/)

## 构建与验证

使用 macOS 14 或更新版本及 Xcode Command Line Tools。执行以下命令构建本机临时签名的应用，并运行合成样本验证。

```sh
bash scripts/build.sh
"dist/间响.app/Contents/MacOS/BetweenNotes" --verify "$(mktemp -d)"
open "dist/间响.app"
```

源码采用 [MIT 许可证](LICENSE)。沿用的 CueSpool 音频代码保留 [CueSpool 许可证](LICENSE-CueSpool)。Claude、Stability 与 Agent WeChat 各自遵守对应服务或项目的条款。
