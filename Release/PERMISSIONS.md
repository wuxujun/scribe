# Scribe 权限说明

Scribe 是一款非沙盒、启用 Hardened Runtime 的 macOS 菜单栏应用。为了在本机实时采集「系统声音（对方）」与「麦克风（我）」，Scribe 需要 macOS 的两项隐私权限。本文档说明各项权限的用途、授权后重启机制、撤销方法以及开发期代码签名与权限的关系。

---

## 1. 所需权限及各自用途

| 权限名称（macOS 系统设置） | 对应系统框架 / Entitlement | 用途 | 隐私边界 |
|---|---|---|---|
| **屏幕与系统音频录制**<br>*(Screen & System Audio Recording)* | `ScreenCaptureKit` (`SCStream`) | 捕获 Mac 播放的系统声音（或你在「设置… → 音频 → 采集范围」中指定的会议软件 / 浏览器声音），作为「对方」声道输入 | macOS 将系统音频采集归入此权限下。Scribe **只读取音频采样流**，不处理、不录制、不保存任何屏幕画面。 |
| **麦克风**<br>*(Microphone)* | `ScreenCaptureKit` 麦克风通道 / `AVFoundation`<br>Entitlement: `com.apple.security.device.audio-input` | 捕获你选定的麦克风输入（可在「设置… → 音频 → 麦克风输入」中选择「系统默认」或指定麦克风），作为「我」声道输入 | 音频仅在本机内存中实时送入本地语音识别引擎，绝不上传。 |

> **关于全局快捷键权限**：Scribe 的全局快捷键（如 `⌃⌥⌘R` 开始/停止录制）基于 macOS 原生 Carbon `RegisterEventHotKey` 实现，**不需要**申请「辅助功能（Accessibility）」或「输入监控（Input Monitoring）」权限。

---

## 2. 如何授权与「授权后需要重启」的说明

### 2.1 首次授权流程

当 Scribe 启动或你点击「开始录制」时，如果检测到任一权限尚未授予，会自动弹出**「欢迎使用 Scribe」权限引导窗口**：

1. **屏幕与系统音频录制**：
   - 点击引导窗口中的**「请求授权」**（调用 `CGRequestScreenCaptureAccess()` 触发系统授权提示）或**「打开系统设置」**（直接跳转到「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」）。
   - 在系统设置列表中找到 **Scribe** 并打开右侧开关。
2. **麦克风**：
   - 首次未决（`未授权`）时，点击**「请求授权」**会直接弹出 macOS 系统麦克风授权对话框，点击「允许」即可；
   - 若此前曾点击过拒绝（状态显示为`已拒绝`），macOS 不允许应用再次弹窗，请点击**「打开系统设置」**跳转到「系统设置 → 隐私与安全性 → 麦克风」，手动开启 **Scribe** 的开关。

### 2.2 为什么开启「屏幕与系统音频录制」后需要重启 Scribe？

- 在 macOS 的 TCC（Transparency, Consent, and Control）权限机制下，当你在「系统设置」中为一个**已经在运行中**的进程开启「屏幕与系统音频录制」权限时，系统通常会提示「退出并重新打开」，且运行中进程调用 `CGPreflightScreenCaptureAccess()` 往往不会立即变为已授权状态。
- **Scribe 的引导处理**：
  - 当你从引导窗口点击「请求授权」或「打开系统设置」前往系统设置，再切回 Scribe 时，如果检测到「屏幕与系统音频录制」仍为未授权状态，引导窗口会自动显示橙色提示横幅：
    > **「在系统设置中开启后，需要重新启动 Scribe 才能生效」**
  - 点击横幅右侧的**「重新启动 Scribe」**按钮，Scribe 会自动安全退出并重新启动（若当前有正在进行的录制，会先正常停止并等待数据落盘完成后再重启）。重启后权限即可立即生效。

---

## 3. 如何在系统设置中撤销或重置权限

### 3.1 在 macOS 系统设置中撤销

1. 打开 macOS **「系统设置」** → **「隐私与安全性」**。
2. 分别进入 **「屏幕与系统音频录制」** 或 **「麦克风」**。
3. 找到 **Scribe**：
   - 将右侧开关**关闭**，即可随时暂停 Scribe 的对应采集权限；
   - 或选中 **Scribe** 后点击列表左下角的 **`-`（减号）**，将其从授权列表中移除。

> 如果在录制进行中撤销了权限，Scribe 会在 2 秒内检测到权限丢失，自动停止当前采集并弹出权限引导提示。

### 3.2 使用命令行重置（通过 `tccutil`）

如果你需要彻底清空 macOS 记录的 Scribe 授权状态（使其回到首次安装时的「未授权」状态），可以在「终端」中执行：

```bash
# 重置 Scribe 的屏幕与系统音频录制权限
tccutil reset ScreenCapture com.scribe.app

# 重置 Scribe 的麦克风权限
tccutil reset Microphone com.scribe.app
```

---

## 4. 开发期签名与授权的关系（KI-3）

> 本节面向从源码自行编译运行 Scribe 的开发者；使用官方 Developer ID 签名并公证的正式发布版（DMG）用户不受此问题影响。

### 4.1 现象（KI-3）

在本地用 Xcode 或 `xcodebuild` 重新编译运行 Scribe 后，虽然「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」里 **Scribe 的开关依然显示为开启**，但 Scribe 启动后仍然弹出权限引导窗口并显示「未授权」。

### 4.2 原因

- 仓库提交的默认配置 `App/Signing.xcconfig` 为保证无证书环境与 CI 均可直接编译，使用的是 **ad-hoc 签名**（`CODE_SIGN_IDENTITY = -`）。
- ad-hoc 签名的应用没有固定的开发者证书身份，macOS 的 TCC 子系统只能通过可执行文件的哈希值（**cdhash**）来绑定权限。
- **每次修改代码重新构建，二进制的 cdhash 都会改变**。TCC 会把新构建出的 `Scribe.app` 视为一个未知的新应用，之前在系统设置中勾选的旧记录对新二进制不再生效。
- 在 Debug 构建下，如果检测到当前运行的是 ad-hoc 签名，Scribe 权限引导窗口底部也会显示提示：
  > `当前为 ad-hoc 签名，每次重新构建都需要重新授权，见 App/README.md`

### 4.3 解决方法：配置本地固定签名

只要使用固定的代码签名证书（**Apple Development 证书**或**本机钥匙串创建的自签名代码签名证书**），TCC 就会按「Bundle ID (`com.scribe.app`) + 证书身份」来识别应用，此后重新编译不再丢失权限：

1. 在仓库中复制本地签名配置模板（`App/Signing.local.xcconfig` 已加入 `.gitignore`，不会提交到 Git）：
   ```bash
   cp App/Signing.local.xcconfig.example App/Signing.local.xcconfig
   ```
2. 按 **[App/README.md](../App/README.md)** 中的说明，在 `App/Signing.local.xcconfig` 中填入你的 `Apple Development` 团队配置，或本机自签名证书 `Scribe Dev`。
3. 首次从 ad-hoc 切换到固定证书后，先执行一次 `tccutil reset ScreenCapture com.scribe.app` 清除旧的 cdhash 记录，再重新构建并在引导窗口中完成一次授权与重启。之后重复构建将始终保持授权有效。
