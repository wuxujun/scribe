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
