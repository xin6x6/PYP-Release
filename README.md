# PYP · Pet Your Pet

PYP 是一个 macOS 菜单栏桌宠。Codex 和 ChatGPT 共用角色动作，各自维护状态。Codex 的发饰和电脑徽标使用蓝紫色 Codex 图案。Claude、Gemini 和 DeepSeek 各有自己的角色。

## 启动

需要 macOS 13 或更新版本，以及包含 Swift 5.9 或更新版本的 Xcode 或 Command Line Tools。

```sh
./scripts/build-app.sh
open dist/PYP.app
```

菜单栏爪印里的「桌宠大小」可以实时将桌宠缩放到 50%–180%。PYP 会保存设置，应用到所有角色。菜单也可以显示、隐藏、召回桌宠或预览动作。拖动角色时，鼠标按下的头部、胸部、腿脚、左侧或右侧会成为抓取点，并触发对应的两帧姿势和弹簧摆动。左、右以屏幕上看到的方向为准。松手后，角色会恢复原来的工作或休息姿势。右键角色可以打开角色菜单。

默认闲置 5 分钟后，桌宠会沿屏幕边缘离开、在底边走动、沿侧边攀爬，或到顶部倒挂。因额度低而坐在椅子上的角色会停留在原地，仍可手动拖动。在菜单栏关闭「随机走动、攀爬和倒挂」后，站立的桌宠仍会在闲置时走出屏幕。新任务或「召回桌宠」会让它回来。

快速拖动并松手，桌宠会顺着甩动方向飞出去，碰到屏幕边缘时轻弹。开启重力后，桌宠落到底边会沿甩动方向继续滑行，逐渐停下。慢拖或停稳再松手可以精确摆放，飞行中的角色也可以再抓起来。

每个 AI 的客户端进程没有运行时（Codex 以 Codex 应用或 `codex` 进程为准），对应桌宠会沿底边走出屏幕；客户端重新启动后，桌宠会从屏幕边缘走回原位。未被手动隐藏的角色在首次连接时也会自动走进屏幕。角色菜单顶部显示连接状态。

单击角色会在头顶弹出胶囊，显示「5h 剩余 / 周剩余」百分比，约 4 秒后自动消失，再次单击可立即收起。目前 Codex 和 Claude 能自动读到额度，其他客户端显示 `--`。

爪印菜单的「开启重力」默认关闭。打开后，悬空的桌宠会落到所在显示器的底边。拿起时仍可拖动，靠在边缘或正在攀爬、倒挂时有边缘支撑。

## IP 和 DNS 泄漏检测

在「爪印 → 设置 → 网络检测」选择泄漏地区，再开启「自动检测公网 IP 和 DNS」。PYP 逐一检查系统可用的 IPv4 和 IPv6 出口，用 Cloudflare 和 Net.Coffee 确认归属。主探测未取得公网 IP 时，通过 IPIP 补测当前路径的公网 IP 和地区。任一检测到的出口命中该地区时，PYP 立即弹出该地区配置的所有 AI，并结束本轮检测。至少测到一个出口、且每个测到的 IP 都已确认归属未命中时，即可继续检测 DNS。没有测到出口或测到的 IP 归属未知时，仍会跳过 DNS。没有返回 IP 的线路保留「未确认」标记。

IP 确认无命中后，PYP 向 Net.Coffee 的随机域名发送 HTTPS 测试请求。这一步让 Shadowrocket 的 Fake IP 模式真正连到目标，单做地址解析可能只收到合成地址。Net.Coffee 没观测到解析器时由 dnscheck.tools 或 DNSLeak.dev 补测。若已观测到解析器但部分地区未知，结果保持待确认，设置会标明来源。系统 DNS 告警只说明探测域名使用了命中地区的解析器，AI 域名的实际路径仍需分别确认。检测服务可看到各自收到的出口 IP。

每轮检测最多等待 30 秒。超时时保留已经返回的结果，并标记尚未确认的部分，可以立即重试。

## Shadowrocket Kill Switch

从「爪印 → 设置 → Kill Switch」添加网址或软件进程。默认网址包括 ChatGPT、Claude、Gemini 的常用域名。网址规则匹配域名及其子域名。进程规则接受应用签名标识、可执行文件绝对路径，或通过「选择应用」添加整个 .app（含包内辅助进程）。

1. 在 Shadowrocket 连接 VPN，将「全局路由」切为「代理」，开启无需认证的「代理共享」。在 PYP 填入共享端口。PYP 只连接本机 IPv4 环回地址。
2. 在 PYP 点「开启 Kill Switch」，按 macOS 提示允许系统网络扩展和代理配置。状态显示「系统代理运行中」后，重启受保护的应用，以关闭启用之前建立的连接。
3. 规则可以随时编辑。保护已经开启时，关闭再开启 Kill Switch 才会应用本次修改。

系统扩展将命中的 TCP 连接交给 Shadowrocket 的 SOCKS5。如果 VPN 断开或 SOCKS5 不可用，命中的连接会失败。扩展会拒绝命中的非 DNS UDP（包括 QUIC）。通过 macOS 域名规则捕获并识别的标准 DNS 查询才会进入此保护，转发时用 SOCKS5 访问原解析器的 TCP 端口。如果原解析器只能在本地访问，这类查询可能失败。开关不会调用公网 IP 或 DNS 检测服务。「网络检测」页的第三方自动探测默认关闭，可以单独开启。

域名规则取决于 macOS 能否提供流量的目标名称及 DNS 元数据。对桌面端或浏览器添加进程规则，可覆盖匹配进程发起的纯 IP 连接。浏览器或系统服务代发的 DNS、保护开启前的旧连接，以及未运行系统扩展时的流量，不应视为已保护。请保持 Shadowrocket 的「全局路由」为「代理」，该设置由 Shadowrocket 管理。[Apple 透明代理文档](https://developer.apple.com/documentation/networkextension/netransparentproxyprovider)

### 批量编辑配置

设置页的「打开配置文件」会打开 `~/Library/Application Support/PYP/kill-switch.txt`。PYP 首次创建文件时会导入此前保存的网址、进程和端口。使用 UTF-8，每行一条规则，`#` 开头的整行是注释。示例端口应换成 Shadowrocket 显示的实际端口。

```ini
[shadowrocket]
port=1080

[domains]
chatgpt.com
claude.ai
gemini.google.com

[processes]
/Applications/Claude.app
com.google.Chrome
```

保存后点「重新读取」。即使没有手动重读，开启 Kill Switch 时也会读取磁盘上的文件。格式出错时会显示行号，运行中的保护会继续使用上次成功启动时的规则。

### Developer ID 签名和公证

普通构建可以编辑和保存规则。启用阻断需要 Developer ID 签名的网络扩展。以下操作在具有相应权限的 Apple Developer Program 团队中完成。

1. 在 Apple Developer 的 **Certificates, Identifiers & Profiles → Identifiers → + → App IDs → App** 创建两个 **Explicit** ID。主应用是 `app.petyourpet.pyp`，扩展是 `app.petyourpet.pyp.killswitch`。为两个 ID 启用 **Network Extensions**。主应用还需要 **System Extension** 安装权限。可在对应 ID 的能力列表中启用 **System Extension**。[注册 App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id/) · [Network Extensions 权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension)
2. 在 **Profiles → + → Distribution → Developer ID** 为两个 ID 各生成一份描述文件。两次都选同一个团队下本机钥匙串已有的 **Developer ID Application** 证书。下载为 `PYP.provisionprofile` 和 `PYPKillSwitch.provisionprofile`。可以用 `security find-identity -v -p codesigning` 确认证书和私钥可用。脚本会检查两个描述文件中的 `app-proxy-provider-systemextension` 和主应用的 `com.apple.developer.system-extension.install`。[Developer ID 证书](https://developer.apple.com/help/account/certificates/create-developer-id-certificates) · [Developer ID 分发签名](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/)
3. 在仓库根目录运行以下命令。脚本会嵌入描述文件，并按扩展、主应用的顺序签名。若钥匙串中有多个 Developer ID Application 证书，可通过 `PYP_SIGN_IDENTITY` 指定完整证书名或其指纹。[Apple 描述文件位置](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)

```sh
PYP_KILL_SWITCH_APP_PROFILE="$HOME/Downloads/PYP.provisionprofile" \
PYP_KILL_SWITCH_EXTENSION_PROFILE="$HOME/Downloads/PYPKillSwitch.provisionprofile" \
./scripts/build-app.sh
```

4. 将公证凭据保存到钥匙串。下例中的邮箱和 Team ID 换成所选团队的实际值。按提示输入 Apple Account 的 App 专用密码。提交后等 Apple 返回 `Accepted`，再附上票据并将 `dist/PYP.app` 放入「应用程序」目录。第一次开启 Kill Switch 时，在 macOS 设置中批准网络扩展和代理配置。[Apple 公证步骤](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/)

```sh
xcrun notarytool store-credentials PYP --apple-id "你的 Apple Account 邮箱" --team-id "你的 Team ID"
ditto -c -k --keepParent dist/PYP.app dist/PYP-notary.zip
xcrun notarytool submit dist/PYP-notary.zip --keychain-profile PYP --wait
xcrun stapler staple dist/PYP.app
xcrun stapler validate dist/PYP.app
```

## 桌面客户端接入

| 客户端 | 状态来源 | 可以反映的状态 |
| --- | --- | --- |
| Codex Desktop 的本地任务 | 本机 Codex 会话事件。默认目录为 `~/.codex/sessions`，支持 `CODEX_HOME`。 | 开始、写代码、可见的网页搜索、操作终端、等待终端、输出文字、完成或取消。额度优先采用 5 小时窗口，只有缺少有效的 5 小时数据时才使用周窗口。 |
| ChatGPT Classic、Claude Desktop、Gemini Desktop | macOS 辅助功能树中客户端公开的停止生成按钮和进度控件 | 能识别的生成、结束和进度信息。具体细分状态取决于客户端公开的控件。 |
| 与 Codex 同一个应用里的 ChatGPT | 同上，同时检查界面是否公开了已选中的 Chat 模式 | 桌面端实验性支持。 |
| DeepSeek Desktop | 同上，识别名称为 DeepSeek 的窗口应用 | 已有完整角色和动作预览。实况识别取决于所用客户端的辅助功能支持。 |

「监测桌面客户端」默认开启。PYP 启动时如果尚未获得辅助功能权限，会自动向 macOS 发起申请。可在「系统设置 → 隐私与安全性 → 辅助功能」中允许 PYP，也可在爪印菜单里关闭桌面监测。Codex 本地日志接入无需此权限。`build-app.sh` 会用钥匙串里的 Developer ID 或 Apple Development 证书签名（也可用 `PYP_SIGN_IDENTITY` 指定），使授权在重新构建后依然有效；若只能临时签名，每次构建后都需重新授权。如果设置里已勾选 PYP 但仍提示需要权限，通常是授权属于另一个版本或副本，可在爪印菜单选择「已授权仍无效？重置授权并重新申请」。PYP 使用本地事件类型、工具名称、额度数字和公开控件状态来选择动画。

Claude 的连接状态显示在「爪印 → Claude」菜单。PYP 在获准监测后会识别 Claude Desktop 的停止生成控件，以及窗口公开的用量按钮和用量进度。额度优先使用 5 小时窗口，随后使用可见的全模型周额度。额度控件未显示时，菜单会等待数据或显示仍有效的上次读数。[Electron 辅助功能文档](https://github.com/electron/website/blob/main/docs/latest/tutorial/accessibility.md)

Codex 云端任务如果没有生成本地事件，PYP 无法显示对应的工作细节。Codex 和 Claude 的「剩余额度」菜单显示自动读到的窗口和剩余百分比。各客户端都可手动选档。额度未知时，桌宠在闲置时站立。

## 动作和额度

单击桌宠可查看 5 小时与周额度，以及显示当前动作的气泡。Codex 从本地会话事件读取助手输出。支持的桌面客户端会显示辅助功能明确标记为助手回复的片段。气泡打开时会随状态更新，再点一次可收起。

- 写代码、网页搜索、操作终端、等待终端、输出文字分别使用独立姿势。Codex 的网页或终端调用很快完成时，也会短暂显示对应动作。终端调用仍在等待回复时，约 1 秒后切到等待姿势。
- 「等待你回答」用问号姿势，「等待你授权」用捧锁姿势，点击桌宠可在气泡里区分。Codex 会识别本机日志中的提问和权限工具。启用桌面监测并授予辅助功能权限后，PYP 也会识别 Codex 的异步「问题」卡，以及 Claude 公开的提问卡、确认窗口和授权弹窗。Codex 和 Claude 切到后台时，PYP 会保留已识别的确认状态，直到回到前台确认卡片已关闭，或客户端退出。两种姿势都能在各角色的「预览动作」中查看。
- 任务完成后，剩余 **60%–100%** 时站立，**25%–不足 60%** 时站着打瞌睡，**大于 0%–不足 25%** 时坐在椅子上，**0%** 时瘫在椅子上流口水。
- 断网时，未手动隐藏且客户端仍在运行的角色会显示发呆、流口水和转圈的形象。恢复联网后继续跟随任务。联网检查通过固定 IP 建立 TLS 连接，无需查询 DNS。可在「设置 → 网络检测」关闭检查，只使用 macOS 的网络路径状态。

[静态动作总览](docs/animation-preview.webp) · [循环动画演示](docs/animation-demo.webp) · [移动动画视频](docs/motion-preview.mp4) · [分区域拖拽预览](docs/drag-preview.webp) · [修正后的 Gemini 过渡图](docs/gemini-transition-atlas-v2.png)

角色素材位于 `Sources/PYP/Assets`。内置 imagegen 参照 `docs/reference` 的三视图制作透明姿势图。走路保留落脚、承重、双腿交叉和蹬地抬脚。攀爬绘制手脚交替换位，倒挂绘制屈膝支撑和头发摆动。三个循环各用八张独立的透明 PNG 帧，按 12、10 和 6 帧/秒依序播放。移动时每次只显示一帧，避免手脚叠影。独立的动作过渡帧涵盖坐下、瘫坐、被拎起、落地、伸手工作和翻身倒挂。拖拽素材同样由内置 imagegen 参照各角色三视图和原拎起姿势生成，每个抓取位置绘制两帧围绕同一受力点摆动的透明角色。
