# Sparkle 2 密钥管理与 App 集成说明

> 截至 2026-11-26，Sparkle 2 最新稳定版为 **2.10.1**（`https://github.com/sparkle-project/Sparkle`）。

## 1. EdDSA 密钥生成与备份（发布者操作）

Sparkle 2 使用 Ed25519 (EdDSA) 签名验证更新包完整性。**私钥只保存在 macOS 钥匙串中，绝不可提交到 Git 仓库。**

### 1.1 生成密钥对

在获取到 Sparkle 2.10.1 的 `bin/` 目录后（来自 SPM `artifacts/sparkle/Sparkle/bin/` 或 GitHub Release 压缩包）：

```sh
# 使用默认 account 生成密钥（若需指定 account，可加 --account <name>）
/path/to/Sparkle/bin/generate_keys
```

执行后：
- 私钥自动存入当前用户的 macOS 登录钥匙串；
- 终端会输出一行公钥（Base64 字符串），用于写入 `App/Resources/Info.plist` 的 `SUPublicEDKey`。

随时查看当前公钥：

```sh
/path/to/Sparkle/bin/generate_keys -p
```

### 1.2 私钥备份与恢复

为防止更换电脑或重装系统后无法为后续版本签名（会导致旧版用户无法自动更新），请立即导出私钥并离线保存（如密码管理器 / 加密 U 盘，**严禁放入仓库**）：

```sh
# 导出私钥到临时文件（交互提示设置或确认访问）
/path/to/Sparkle/bin/generate_keys -x ~/Desktop/scribe-sparkle-private-key.txt
```

保存到安全位置后，立即删除桌面临时文件。新机器恢复命令：

```sh
/path/to/Sparkle/bin/generate_keys -f /path/to/scribe-sparkle-private-key.txt
```

---

## 2. 给 Agent-F 的变更请求与补丁说明

因 Agent-G 无权修改 `App/`，请 Agent-F 按以下说明完成 Sparkle 2.10.1 集成：

### 2.1 `App/project.yml`

1. 在 `packages:` 下新增 Sparkle 依赖（`2.10.1` 起）：

```yaml
packages:
  Sparkle:
    url: https://github.com/sparkle-project/Sparkle
    from: 2.10.1
```

2. 在 `targets.Scribe.dependencies` 中加入：

```yaml
      - package: Sparkle
        product: Sparkle
```

3. 修改后执行 `cd App && xcodegen generate` 重新生成 `Scribe.xcodeproj`。

### 2.2 `App/Resources/Info.plist`

新增 `SUFeedURL` 与 `SUPublicEDKey`（由项目负责人提供公钥与最终托管地址）：

```xml
    <key>SUFeedURL</key>
    <string>https://example.com/scribe/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>REPLACE_WITH_PUBLIC_ED_KEY</string>
```

> 若使用独立检查更新间隔或后台自动检查，可按需添加 `SUEnableAutomaticChecks`（默认 `YES`）。

### 2.3 `SPUStandardUpdaterController` 集成（`App/Sources/`）

在 SwiftUI `@main` App 入口中持有 `SPUStandardUpdaterController`，并在菜单栏菜单中暴露「检查更新…」按钮：

```swift
import Sparkle
import SwiftUI

// 在 App 或状态持有者中初始化：
private let updaterController = SPUStandardUpdaterController(
    startingUpdater: true,
    updaterDelegate: nil,
    userDriverDelegate: nil
)

// 在菜单中触发：
Button("检查更新…") {
    updaterController.updater.checkForUpdates()
}
```

### 2.4 验收建议

- 使用 `Scripts/appcast.sh` 生成测试 `appcast.xml`，本地起 HTTP 服务验证低版本升级到高版本（**未实测**）。
- 篡改更新包任意字节后验证 Sparkle 拒绝安装（**未实测**）。
