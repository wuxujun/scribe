# Scribe 发布清单（Release Checklist）

本文档描述从零发布一版 Scribe（Developer ID 签名 + 公证 + DMG + Sparkle appcast）的完整流程。

---

## 0. 前置条件（一次性准备）

- [ ] 已加入付费 Apple Developer Program，并在钥匙串安装 **Developer ID Application** 证书及私钥。
- [ ] 已配置 `notarytool` 钥匙串凭据：
  ```sh
  xcrun notarytool store-credentials "ScribeNotary" \
    --apple-id "<your-apple-id>" \
    --team-id "<your-team-id>" \
    --password "<app-specific-password>"
  ```
- [ ] 已生成并离线备份 Sparkle EdDSA 私钥（见 [SPARKLE.md](SPARKLE.md)），公钥已写入 `App/Resources/Info.plist` 的 `SUPublicEDKey`。
- [ ] 已复制 `Scripts/release.env.example` 为 `Scripts/release.env` 并填写真实值（确认 `git status` 未追踪 `Scripts/release.env`）。
- [ ] `swift build && swift test` 全部通过。

---

## 1. 版本号更新

- [ ] 更新 `App/Resources/Info.plist` 中的：
  - `CFBundleShortVersionString`（例如 `1.0.0`）
  - `CFBundleVersion`（单调递增整数，例如 `2`）
- [ ] 更新变更日志 / 发布说明（用于 GitHub Release 与 `appcast.xml`）。
- [ ] 提交版本号变更并打 Git Tag（例如 `git tag v1.0.0`）。

---

## 2. 构建与 Developer ID 签名（G-1）

```sh
# 可先预览命令
Scripts/build.sh --dry-run

# 正式构建、导出并校验 Hardened Runtime / entitlements / codesign
Scripts/build.sh
```

验收检查：
- [ ] 输出 `Release/build/export/Scribe.app`。
- [ ] Hardened Runtime 已启用（`flags=...runtime`）。
- [ ] Entitlements 仅包含 `com.apple.security.device.audio-input`。
- [ ] `codesign --verify --deep --strict` 通过。

---

## 3. 公证与 Gatekeeper 校验（G-2）

```sh
Scripts/notarize.sh Release/build/export/Scribe.app
```

验收检查：
- [ ] `notarytool submit --wait` 返回 `Accepted`。
- [ ] `stapler validate` 通过。
- [ ] `spctl --assess --type execute -vv` 通过。
- [ ] 公证日志已归档在 `Release/logs/`。

---

## 4. 生成、签名并公证 DMG（G-3）

```sh
Scripts/make-dmg.sh
```

验收检查：
- [ ] 生成 `Release/build/Scribe-<version>.dmg`。
- [ ] DMG 内包含 `Scribe.app` 与 `/Applications` 快捷方式。
- [ ] DMG 已完成 Developer ID 签名、公证与 `stapler staple`。

---

## 5. 生成 Sparkle Appcast（G-4）

```sh
Scripts/appcast.sh
```

验收检查：
- [ ] 生成 `Release/appcast.xml`，`enclosure` 包含正确的 `url`、`length` 与 `sparkle:edSignature`。
- [ ] `sparkle:shortVersionString` 与 `sparkle:version` 与 `Info.plist` 一致。

---

## 6. 上传与发布

- [ ] 上传 `Release/build/Scribe-<version>.dmg` 到分发服务器 / GitHub Releases（与 `DOWNLOAD_URL_PREFIX` 一致）。
- [ ] 上传 `Release/appcast.xml` 到 `APPCAST_URL` 对应地址。
- [ ] 在**未安装开发证书的干净 Mac** 上下载 DMG：
  - [ ] 双击挂载并拖入 `/Applications`，首次启动无 Gatekeeper 拦截警告。
  - [ ] 引导页可正常请求「屏幕与系统录音」与「麦克风」权限，重启 App 后授权保持有效。
  - [ ] 从上一版本通过 Sparkle「检查更新…」可正常下载、验签并完成升级。

---

## 7. 回滚预案

若新版本上线后发现严重回归：
1. 立即从分发服务器 / GitHub Releases 撤下新版本 `appcast.xml` 条目，恢复上一版本 `appcast.xml`（保留旧版 DMG 下载地址可用）。
2. 如需彻底阻止新版本继续运行，在 Apple Developer 后台评估是否吊销特定构建（通常只需从 `appcast.xml` 下架并发布更高 `CFBundleVersion` 的修复版）。
3. 在 `Docs/known-issues.md` 记录问题现象与受影响版本号。

---

## 8. 内部分发（无付费 Developer ID 账号）

若尚未加入付费 Apple Developer Program（`Scripts/release.env` 中 `DEVELOPER_ID_APPLICATION` / `TEAM_ID` / `NOTARY_PROFILE` 留空），可使用 `Scripts/package-internal.sh` 打包内部测试 DMG（不改动也替代不了正式的 Developer ID + 公证流程）。

- **打包命令**：
  ```sh
  # 预览全部命令
  Scripts/package-internal.sh --dry-run

  # 默认构建通用二进制（arm64 x86_64），优先沿用 App/Signing.local.xcconfig（Apple Development）
  Scripts/package-internal.sh

  # 若某架构失败，按提示显式回退（脚本不会静默降级）
  Scripts/package-internal.sh --arch arm64

  # 无证书环境强制 ad-hoc 签名（由内而外签名 Sparkle.framework 与 App，禁用 --deep）
  Scripts/package-internal.sh --adhoc

  # 指定已有 SwiftPM 依赖缓存目录（默认复用 build/SourcePackages）
  Scripts/package-internal.sh --source-packages /path/to/SourcePackages

  # 使用 Release/internal/SourcePackages 全新拉取依赖
  Scripts/package-internal.sh --fresh-packages

  # 离线模式（传递 -disableAutomaticPackageResolution，缓存缺失时直接报错）
  Scripts/package-internal.sh --offline

  # 递增 build 号、离线构建并在校验后清理中间产物（仅保留 dmg / sha256 / txt）
  Scripts/package-internal.sh --bump-build --offline --clean

  # 指定版本号并清理，同时保留 Scribe.xcarchive（保留 dSYM）
  Scripts/package-internal.sh --version 1.0.1 --bump-build --clean --keep-archive

  # 同名 DMG 已存在时强制覆盖
  Scripts/package-internal.sh --force --offline --clean
  ```
- **版本号与防重名**：
  - `--bump-build`：打包前将 `App/Resources/Info.plist` 的 `CFBundleVersion` 加 1（仅接受纯整数），不自动 git 提交；结束后提示单独提交并显示 `git diff --stat App/Resources/Info.plist`。
  - `--version <x.y.z>`：可选，同时设置 `CFBundleShortVersionString`（校验格式）。
  - 开始时检查 `Release/internal/` 下是否已存在同名 `Scribe-<version>-<build>-internal.dmg`，存在则报错退出，需使用 `--bump-build` 或 `--force` 覆盖。
- **依赖缓存与离线行为**：
  - 默认通过 `-clonedSourcePackagesDirPath` 共用仓库 `build/SourcePackages`（不存在时自动创建并拉取），避免每次重建 `Release/internal/DerivedData` 重复拉取依赖。
  - `--offline` 会传递 `-disableAutomaticPackageResolution`：若缓存缺失直接报错不联网；若 `Package.resolved` 版本与本地缓存不一致，`xcodebuild` 会报依赖解析失败而非自动联网更新（需在联网环境去掉 `--offline` 或用 `--fresh-packages` 刷新，或用 `--source-packages` 指定匹配缓存）。
  - 若遇到网络/代理导致的拉取失败，请检查 `git config --get http.proxy` 与环境变量 `http_proxy` / `https_proxy` / `all_proxy`（脚本不会自动修改 git 或代理配置）。
- **产物目录**：`Release/internal/`（不污染 `build/` 与 `Release/build/`）
  - `Scribe-<version>-<build>-internal.dmg`（卷名 `Scribe`，内含 `Scribe.app`、`/Applications` 快捷方式、中英文 `安装说明.txt`）
  - `Scribe-<version>-<build>-internal.dmg.sha256`
  - `Scribe-<version>-<build>-internal.txt`（版本、build、git commit hash、构建时间、sha256；工作区不干净时追加 `-dirty` 并警告）
  - 默认保留 `DerivedData`、`Scribe.xcarchive`、`Scribe.app`；加上 `--clean` 在 DMG 与 sha256 生成并校验后删除上述中间产物并打印释放空间（`--keep-archive` 可保留 `Scribe.xcarchive`；打包失败不清理以保留现场；`build/SourcePackages` 不受影响）
- **另一台 Mac 安装步骤**：
  1. 挂载 DMG 并将 `Scribe.app` 拖入 `/Applications`。
  2. 首次启动在「系统设置 → 隐私与安全性」点击「仍要打开」，或执行 `xattr -dr com.apple.quarantine /Applications/Scribe.app`。
  3. 授予「麦克风」与「屏幕与系统音频录制」权限后重启 Scribe。
  4. macOS 15 首次使用 Whisper 需联网下载 `base` 模型（约 140 MB）。
- **限制**：
  - 未公证，且不支持 Sparkle 自动更新（菜单中「检查更新…」自动保持禁用）。
  - TCC 权限需每台机器单独授权；使用 `--adhoc` 签名重新打包覆盖安装后，需重新授权「屏幕与系统音频录制」。
