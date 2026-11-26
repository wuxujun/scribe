# Scribe App

SwiftUI 菜单栏应用(Agent-F)。工程由 XcodeGen 从 `project.yml` 生成:

```sh
cd App && xcodegen generate
```

只改 `project.yml` 后重新生成,不要直接在 Xcode 中改工程设置。

## 开发期代码签名(KI-3)

### 为什么需要固定签名

默认配置([Signing.xcconfig](Signing.xcconfig))使用 **ad-hoc 签名**(`CODE_SIGN_IDENTITY = -`),
CI 和没有本地配置的机器都按这个方式构建。

ad-hoc 签名没有证书,系统(TCC)只能用 **cdhash** 识别 App。每次重新构建 cdhash 都会变化,
系统把新构建当成另一个 App,之前授予的「屏幕与系统录音」权限对它无效:系统设置里仍显示已开启,
`CGPreflightScreenCaptureAccess()` 却返回未授权,引导窗口一直显示「未授权」。

用证书签名后,TCC 按「Bundle ID + 证书」识别 App,重新构建不会丢失授权。

可以这样确认当前构建的签名:

```sh
codesign -dv --verbose=2 /path/to/Scribe.app 2>&1 | grep -E "Signature|Authority|TeamIdentifier"
```

`Signature=adhoc` 表示 ad-hoc;固定签名时会显示 `Authority=...`。
Debug 构建在 ad-hoc 签名时,权限引导窗口底部也会显示一行开发提示。

### 设置方法

签名设置放在本地文件 `App/Signing.local.xcconfig` 中。该文件已加入 `.gitignore`,
**不会提交**;`Signing.xcconfig` 末尾的 `#include? "Signing.local.xcconfig"` 在文件存在时才包含它。

```sh
cp App/Signing.local.xcconfig.example App/Signing.local.xcconfig
```

然后二选一:

#### 方案 A:Apple Development 证书(有 Apple ID)

1. Xcode → Settings → Accounts 登录 Apple ID(免费账号也可以),在 Manage Certificates 中
   创建 **Apple Development** 证书。
2. 在 [Apple Developer 账号页](https://developer.apple.com/account) 或 Xcode 的账号详情中找到 Team ID。
3. 编辑 `App/Signing.local.xcconfig`,只保留:

   ```
   CODE_SIGN_IDENTITY = Apple Development
   CODE_SIGN_STYLE = Automatic
   DEVELOPMENT_TEAM = <你的 Team ID>
   ```

#### 方案 B:本机自签名证书(无需开发者账号)

1. 打开「钥匙串访问」→ 菜单「钥匙串访问 → 证书助理 → 创建证书…」。
2. 名称填 `Scribe Dev`,身份类型选「自签名根证书」,证书类型选「代码签名」,创建到「登录」钥匙串。
3. 确认可用:`security find-identity -p codesigning`,列表中应出现 `Scribe Dev`。
4. 编辑 `App/Signing.local.xcconfig`,只保留:

   ```
   CODE_SIGN_IDENTITY = Scribe Dev
   CODE_SIGN_STYLE = Manual
   ```

   首次签名时钥匙串可能询问是否允许 `codesign` 使用该私钥,选「始终允许」。

### 改签名后重新授权一次

从 ad-hoc 切换到证书签名(或更换证书)后,旧的授权记录对应的是旧身份,需要清掉后重新授权一次:

```sh
tccutil reset ScreenCapture com.scribe.app
```

然后重新构建并启动 Scribe,在引导窗口点击「请求授权」或「打开系统设置」,在系统设置中开启
「屏幕与系统录音」,再点引导窗口中的「重新启动 Scribe」。之后重新构建不再需要重新授权。

> 屏幕录制授权在运行中的进程里通常不会立即生效。引导窗口会在你从系统设置回到 Scribe、
> 状态仍为未授权时,提示需要重新启动并提供「重新启动 Scribe」按钮;
> 如果正在录制,会先确认,再正常停止并保存会话后重启。

### CI

CI 不存在 `Signing.local.xcconfig`,按 ad-hoc 构建,并额外传入 `CODE_SIGNING_ALLOWED=NO`。
发布签名(Developer ID、公证)由 `Scripts/`(G-1 / G-2)负责,与这里的开发期配置无关。
