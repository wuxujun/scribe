#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

OUTPUT_DIR="${REPO_ROOT}/Release/internal"
ARCHS="arm64 x86_64"
ADHOC=false
DRY_RUN=false
SOURCE_PACKAGES_DIR=""
FRESH_PACKAGES=false
OFFLINE=false
TARGET_VERSION=""
BUMP_BUILD=false
FORCE=false
CLEAN=false
KEEP_ARCHIVE=false
PLIST_MODIFIED=false

usage() {
  cat <<'EOF'
用法: Scripts/package-internal.sh [选项]

面向无付费 Developer ID 账号的内部分发一键打包脚本（Release 构建 + 校验 + DMG + SHA256）。
产物输出到 Release/internal/，不污染 build/ 与 Release/build/。

选项:
  --arch <archs>            指定构建架构（默认: "arm64 x86_64"；若某架构失败可回退为 --arch arm64）
  --adhoc                   强制使用 ad-hoc 签名（由内而外对 Sparkle.framework 与 App 签名，不使用 --deep）
  --version <x.y.z>         设置 App/Resources/Info.plist 的 CFBundleShortVersionString（格式须为 x.y.z）
  --bump-build              打包前将 App/Resources/Info.plist 的 CFBundleVersion 加 1（仅接受纯整数）
  --force                   若目标 DMG 已存在，允许覆盖（默认报错退出）
  --clean                   DMG 与 sha256 生成并校验后，删除 DerivedData、Scribe.xcarchive 与 Scribe.app，仅保留分发产物
  --keep-archive            与 --clean 同用时保留 Scribe.xcarchive（保留 dSYM 便于符号化崩溃日志）
  --output <dir>            指定输出目录（默认: Release/internal）
  --source-packages <dir>   指定 SwiftPM 依赖缓存目录（默认: 仓库 build/SourcePackages，不存在时自动创建并拉取）
  --fresh-packages          清空并使用 Release/internal/SourcePackages 全新拉取依赖（不可与 --source-packages / --offline 同用）
  --offline                 离线模式：向 xcodebuild 传递 -disableAutomaticPackageResolution，缓存缺失时直接报错而非联网
                            （若 Package.resolved 与缓存版本不一致，xcodebuild 会直接报解析失败而非自动联网更新）
  --dry-run                 仅打印全部将执行的命令，不实际构建或打包
  -h, --help                显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      if [[ $# -lt 2 ]]; then
        printf '错误: --arch 缺少参数\n' >&2
        exit 1
      fi
      ARCHS="$2"
      shift 2
      ;;
    --adhoc)
      ADHOC=true
      shift
      ;;
    --version)
      if [[ $# -lt 2 ]]; then
        printf '错误: --version 缺少参数\n' >&2
        exit 1
      fi
      if [[ ! "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '错误: --version 格式无效（应为 x.y.z，如 1.0.0），实际为: %s\n' "$2" >&2
        exit 1
      fi
      TARGET_VERSION="$2"
      shift 2
      ;;
    --bump-build)
      BUMP_BUILD=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    --clean)
      CLEAN=true
      shift
      ;;
    --keep-archive)
      KEEP_ARCHIVE=true
      shift
      ;;
    --output)
      if [[ $# -lt 2 ]]; then
        printf '错误: --output 缺少参数\n' >&2
        exit 1
      fi
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --source-packages)
      if [[ $# -lt 2 ]]; then
        printf '错误: --source-packages 缺少参数\n' >&2
        exit 1
      fi
      SOURCE_PACKAGES_DIR="$2"
      shift 2
      ;;
    --fresh-packages)
      FRESH_PACKAGES=true
      shift
      ;;
    --offline)
      OFFLINE=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf '未知参数: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "${FRESH_PACKAGES}" == "true" && -n "${SOURCE_PACKAGES_DIR}" ]]; then
  printf '错误: --fresh-packages 与 --source-packages 不可同时使用\n' >&2
  exit 1
fi

if [[ "${FRESH_PACKAGES}" == "true" && "${OFFLINE}" == "true" ]]; then
  printf '错误: --fresh-packages 与 --offline 不可同时使用\n' >&2
  exit 1
fi

if [[ "${FRESH_PACKAGES}" == "true" ]]; then
  SOURCE_PACKAGES_DIR="${OUTPUT_DIR}/SourcePackages"
elif [[ -z "${SOURCE_PACKAGES_DIR}" ]]; then
  SOURCE_PACKAGES_DIR="${REPO_ROOT}/build/SourcePackages"
fi

PROJECT_PATH="${REPO_ROOT}/App/Scribe.xcodeproj"
SCHEME="Scribe"
CONFIGURATION="Release"
ENTITLEMENTS_PATH="${REPO_ROOT}/App/Resources/Scribe.entitlements"
INFO_PLIST_FALLBACK="${REPO_ROOT}/App/Resources/Info.plist"

ARCHIVE_PATH="${OUTPUT_DIR}/Scribe.xcarchive"
DERIVED_DATA_PATH="${OUTPUT_DIR}/DerivedData"
APP_PATH="${OUTPUT_DIR}/Scribe.app"

run_cmd() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

read_plist_value() {
  local plist_path="$1"
  local key="$2"
  local fallback="$3"
  if [[ -f "${plist_path}" ]]; then
    /usr/libexec/PlistBuddy -c "Print :${key}" "${plist_path}" 2>/dev/null || printf '%s' "${fallback}"
  else
    printf '%s' "${fallback}"
  fi
}

format_kb() {
  local kb="$1"
  if (( kb >= 1048576 )); then
    awk -v kb="${kb}" 'BEGIN { printf "%.2f GB", kb / 1048576 }'
  elif (( kb >= 1024 )); then
    awk -v kb="${kb}" 'BEGIN { printf "%.1f MB", kb / 1024 }'
  else
    printf '%d KB' "${kb}"
  fi
}

write_build_info_txt() {
  local info_file="$1"
  local version="$2"
  local build_num="$3"
  local dmg_name="$4"
  local dmg_sha256="$5"
  local git_commit built_at

  git_commit="$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  if [[ -n "$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null || true)" ]]; then
    git_commit="${git_commit}-dirty"
    printf '警告: Git 工作区存在未提交改动，构建信息 commit hash 已标记为 %s\n' "${git_commit}" >&2
  fi
  built_at="$(date '+%Y-%m-%d %H:%M:%S %z')"

  cat > "${info_file}" <<EOF
Product: Scribe (internal)
Version: ${version}
Build: ${build_num}
Commit: ${git_commit}
Built-At: ${built_at}
Archs: ${ARCHS}
DMG: ${dmg_name}
SHA256: ${dmg_sha256}
EOF
}

sign_adhoc_inside_out() {
  local app_path="$1"
  local sparkle_fw="${app_path}/Contents/Frameworks/Sparkle.framework"

  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] # 由内而外 ad-hoc 签名（禁止 --deep）:\n'
    printf '[dry-run] codesign --force --options runtime --sign - %q/Versions/B/XPCServices/Downloader.xpc\n' "${sparkle_fw}"
    printf '[dry-run] codesign --force --options runtime --sign - %q/Versions/B/XPCServices/Installer.xpc\n' "${sparkle_fw}"
    printf '[dry-run] codesign --force --options runtime --sign - %q/Versions/B/Updater.app\n' "${sparkle_fw}"
    printf '[dry-run] codesign --force --options runtime --sign - %q/Versions/B/Autoupdate\n' "${sparkle_fw}"
    printf '[dry-run] codesign --force --options runtime --sign - %q\n' "${sparkle_fw}"
    printf '[dry-run] codesign --force --options runtime --entitlements %q --sign - %q\n' "${ENTITLEMENTS_PATH}" "${app_path}"
    return 0
  fi

  if [[ -d "${sparkle_fw}" ]]; then
    printf '==> 由内而外 ad-hoc 签名 Sparkle.framework 组件\n'

    # 1. XPC Services
    while IFS= read -r -d '' xpc_bundle; do
      codesign --force --options runtime --sign - "${xpc_bundle}"
    done < <(find "${sparkle_fw}/Versions" -type d -name "*.xpc" -print0)

    # 2. Nested .app (e.g. Updater.app)
    while IFS= read -r -d '' nested_app; do
      codesign --force --options runtime --sign - "${nested_app}"
    done < <(find "${sparkle_fw}/Versions" -type d -name "*.app" -print0)

    # 3. Standalone helper executables (e.g. Autoupdate)
    while IFS= read -r -d '' helper_bin; do
      codesign --force --options runtime --sign - "${helper_bin}"
    done < <(find "${sparkle_fw}/Versions" -maxdepth 2 -type f -name "Autoupdate" -print0)

    # 4. Sparkle.framework itself
    codesign --force --options runtime --sign - "${sparkle_fw}"
  fi

  # 5. Any other embedded frameworks or dylibs if present
  if [[ -d "${app_path}/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' other_item; do
      if [[ "${other_item}" != "${sparkle_fw}" ]]; then
        codesign --force --options runtime --sign - "${other_item}"
      fi
    done < <(find "${app_path}/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0)
  fi

  # 6. Main App bundle with entitlements
  printf '==> ad-hoc 签名主应用包（含 entitlements）: %s\n' "${app_path}"
  codesign --force --options runtime --entitlements "${ENTITLEMENTS_PATH}" --sign - "${app_path}"
}

verify_app_signature_and_archs() {
  local app_path="$1"
  local exe_path="${app_path}/Contents/MacOS/Scribe"

  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] codesign --verify --deep --strict --verbose=2 %q\n' "${app_path}"
    printf '[dry-run] codesign -dv --verbose=4 %q (检查 Hardened Runtime)\n' "${app_path}"
    printf '[dry-run] codesign -d --entitlements - --xml %q (校验仅含 com.apple.security.device.audio-input)\n' "${app_path}"
    printf '[dry-run] lipo -archs %q\n' "${exe_path}"
    return 0
  fi

  if [[ ! -d "${app_path}" ]]; then
    printf '错误: 未找到应用包: %s\n' "${app_path}" >&2
    exit 1
  fi

  printf '==> 校验代码签名: %s\n' "${app_path}"
  codesign --verify --deep --strict --verbose=2 "${app_path}"

  local codesign_info
  codesign_info="$(codesign -dv --verbose=4 "${app_path}" 2>&1)"

  if ! printf '%s\n' "${codesign_info}" | grep -q 'runtime'; then
    printf '错误: 未检测到 Hardened Runtime 标志 (flags=...runtime)\n' >&2
    printf '%s\n' "${codesign_info}" >&2
    exit 1
  fi
  printf '✓ Hardened Runtime 已启用\n'

  local entitlements_xml
  entitlements_xml="$(codesign -d --entitlements - --xml "${app_path}" 2>/dev/null || true)"
  if [[ -z "${entitlements_xml}" ]]; then
    printf '错误: 无法读取应用 entitlements\n' >&2
    exit 1
  fi

  local entitlement_keys
  entitlement_keys="$(printf '%s' "${entitlements_xml}" | python3 -c '
import plistlib, sys
data = sys.stdin.buffer.read()
plist = plistlib.loads(data)
for k in sorted(plist.keys()):
    print(f"{k}={plist[k]}")
')"

  if [[ "${entitlement_keys}" != "com.apple.security.device.audio-input=True" ]]; then
    printf '错误: entitlements 不符合最小化要求（应仅包含 com.apple.security.device.audio-input=True），实际为:\n%s\n' "${entitlement_keys}" >&2
    exit 1
  fi
  printf '✓ Entitlements 最小化校验通过 (仅 com.apple.security.device.audio-input)\n'

  if [[ ! -f "${exe_path}" ]]; then
    printf '错误: 未找到可执行文件: %s\n' "${exe_path}" >&2
    exit 1
  fi

  local built_archs
  built_archs="$(lipo -archs "${exe_path}")"
  printf '✓ 二进制架构 (lipo -archs): %s\n' "${built_archs}"

  local expected_arch
  for expected_arch in ${ARCHS}; do
    if ! printf '%s\n' "${built_archs}" | grep -qw "${expected_arch}"; then
      printf '错误: 期望架构 %s 未出现在产物中（实际: %s）。\n' "${expected_arch}" "${built_archs}" >&2
      exit 1
    fi
  done
}

write_install_instructions() {
  local target_file="$1"
  cat > "${target_file}" <<'EOF'
Scribe 内部分发版 — 安装与使用说明
====================================

【系统要求】
- macOS 15.0 及以上版本（Apple Speech 引擎需要 macOS 26.0+；macOS 15 使用本地 Whisper 引擎）。

【安装步骤】
1. 将本镜像中的 Scribe.app 拖入「Applications（应用程序）」文件夹。
2. 首次打开：由于内部分发包未经 Apple 公证，首次双击打开可能被 Gatekeeper 拦截。
   请任选以下一种方式放行：
   - 方法 A（图形界面）：打开「系统设置 → 隐私与安全性」，在底部安全性提示中点击「仍要打开」。
   - 方法 B（终端命令）：打开「终端」，执行：
     xattr -dr com.apple.quarantine /Applications/Scribe.app
3. 授予系统权限：
   - 首次启动或开始录制时，按引导窗口提示开启「麦克风」与「屏幕与系统音频录制」权限。
   - 授权完成后，需点击引导窗口中的「重新启动 Scribe」按钮（或手动退出重开）使权限生效。
4. 模型下载提示（macOS 15）：
   - macOS 15 首次使用 Whisper 引擎转写时，需要联网自动下载 base 模型（约 140 MB），之后即可完全离线使用。

【已知限制】
- 本安装包未经过 Apple 公证（Notarization）。
- 不支持 Sparkle 自动更新（菜单中「检查更新…」保持禁用状态）。
- 若本包使用 ad-hoc 签名，重新打包覆盖安装后可能需要重新授权「屏幕与系统音频录制」。

--------------------------------------------------------------------

Scribe Internal Distribution — Installation Guide
=================================================

[System Requirements]
- macOS 15.0 or later (Apple Speech requires macOS 26.0+; macOS 15 uses local Whisper).

[Installation Steps]
1. Drag Scribe.app into the "Applications" folder.
2. First Launch: This internal build is not notarized by Apple. If Gatekeeper blocks it:
   - Option A (GUI): Open "System Settings -> Privacy & Security" and click "Open Anyway".
   - Option B (Terminal): Run:
     xattr -dr com.apple.quarantine /Applications/Scribe.app
3. Permissions:
   - Grant "Microphone" and "Screen & System Audio Recording" when prompted.
   - Restart Scribe after granting permissions for them to take effect.
4. Model Download (macOS 15):
   - On macOS 15, the first Whisper transcription requires an internet connection to download
     the base model (~140 MB). Subsequent runs work offline.

[Known Limitations]
- Not notarized by Apple.
- Automatic updates (Sparkle) are disabled.
- If ad-hoc signed, replacing the app with a newer build may require re-granting Screen Recording permission.
EOF
}

print_package_resolution_hints() {
  local git_http_proxy git_https_proxy
  git_http_proxy="$(git config --get http.proxy 2>/dev/null || true)"
  git_https_proxy="$(git config --get https.proxy 2>/dev/null || true)"

  cat >&2 <<EOF

若失败原因为 SwiftPM 依赖拉取/解析失败，请排查（脚本不会自动修改你的 git 或代理配置）：
  1. 检查 git 代理设置（如指向失效的本地代理端口会导致 curl/git 超时或连接失败）：
     git config --get http.proxy    (当前: ${git_http_proxy:-<未设置>})
     git config --get https.proxy   (当前: ${git_https_proxy:-<未设置>})
  2. 检查环境变量代理：
     http_proxy=${http_proxy:-<未设置>}  https_proxy=${https_proxy:-<未设置>}  all_proxy=${all_proxy:-<未设置>}
  3. 若本机已有完整依赖缓存（如日常构建生成的 build/SourcePackages），可指定缓存目录或启用离线模式：
     Scripts/package-internal.sh --source-packages "${REPO_ROOT}/build/SourcePackages"
     Scripts/package-internal.sh --offline
EOF
}

if [[ ! -f "${INFO_PLIST_FALLBACK}" ]]; then
  printf '错误: 未找到 Info.plist: %s\n' "${INFO_PLIST_FALLBACK}" >&2
  exit 1
fi

CURRENT_VERSION="$(read_plist_value "${INFO_PLIST_FALLBACK}" "CFBundleShortVersionString" "")"
CURRENT_BUILD="$(read_plist_value "${INFO_PLIST_FALLBACK}" "CFBundleVersion" "")"

if [[ -z "${CURRENT_VERSION}" ]]; then
  printf '错误: 无法读取 %s 中的 CFBundleShortVersionString\n' "${INFO_PLIST_FALLBACK}" >&2
  exit 1
fi

if [[ ! "${CURRENT_BUILD}" =~ ^[0-9]+$ ]]; then
  printf '错误: %s 中的 CFBundleVersion 必须是纯整数，实际为: %s\n' "${INFO_PLIST_FALLBACK}" "${CURRENT_BUILD:-<空>}" >&2
  exit 1
fi

PLANNED_VERSION="${CURRENT_VERSION}"
if [[ -n "${TARGET_VERSION}" ]]; then
  PLANNED_VERSION="${TARGET_VERSION}"
fi

PLANNED_BUILD="${CURRENT_BUILD}"
if [[ "${BUMP_BUILD}" == "true" ]]; then
  PLANNED_BUILD="$(( 10#${CURRENT_BUILD} + 1 ))"
fi

PLANNED_DMG="${OUTPUT_DIR}/Scribe-${PLANNED_VERSION}-${PLANNED_BUILD}-internal.dmg"
if [[ -f "${PLANNED_DMG}" && "${FORCE}" != "true" ]]; then
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] 注意: 目标 DMG 已存在: %s（正式执行时将报错退出，需使用 --bump-build 或 --force）\n' "${PLANNED_DMG}"
  else
    printf '错误: 目标 DMG 已存在: %s\n' "${PLANNED_DMG}" >&2
    printf '提示: 请使用 --bump-build 递增 build 号，或使用 --force 覆盖现有产物。\n' >&2
    exit 1
  fi
fi

if [[ -n "${TARGET_VERSION}" ]]; then
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] /usr/libexec/PlistBuddy -c %q %q  # CFBundleShortVersionString: %s -> %s\n' \
      "Set :CFBundleShortVersionString ${PLANNED_VERSION}" "${INFO_PLIST_FALLBACK}" "${CURRENT_VERSION}" "${PLANNED_VERSION}"
  else
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${PLANNED_VERSION}" "${INFO_PLIST_FALLBACK}"
    printf '==> 更新 CFBundleShortVersionString: %s → %s\n' "${CURRENT_VERSION}" "${PLANNED_VERSION}"
    if [[ "${PLANNED_VERSION}" != "${CURRENT_VERSION}" ]]; then
      PLIST_MODIFIED=true
    fi
  fi
fi

if [[ "${BUMP_BUILD}" == "true" ]]; then
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] /usr/libexec/PlistBuddy -c %q %q  # CFBundleVersion: %s -> %s\n' \
      "Set :CFBundleVersion ${PLANNED_BUILD}" "${INFO_PLIST_FALLBACK}" "${CURRENT_BUILD}" "${PLANNED_BUILD}"
  else
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${PLANNED_BUILD}" "${INFO_PLIST_FALLBACK}"
    printf '==> 更新 CFBundleVersion: %s → %s\n' "${CURRENT_BUILD}" "${PLANNED_BUILD}"
    PLIST_MODIFIED=true
  fi
fi

printf '==> 步骤 1/4: Release 构建 (ARCHS=%s, ONLY_ACTIVE_ARCH=NO, adhoc=%s, sourcePackages=%s, freshPackages=%s, offline=%s)\n' \
  "${ARCHS}" "${ADHOC}" "${SOURCE_PACKAGES_DIR}" "${FRESH_PACKAGES}" "${OFFLINE}"
run_cmd mkdir -p "${OUTPUT_DIR}"
run_cmd rm -rf "${ARCHIVE_PATH}" "${APP_PATH}"

if [[ "${FRESH_PACKAGES}" == "true" ]]; then
  run_cmd rm -rf "${SOURCE_PACKAGES_DIR}"
  run_cmd mkdir -p "${SOURCE_PACKAGES_DIR}"
elif [[ "${OFFLINE}" == "true" ]]; then
  if [[ "${DRY_RUN}" != "true" ]]; then
    if [[ ! -d "${SOURCE_PACKAGES_DIR}" || ! -f "${SOURCE_PACKAGES_DIR}/workspace-state.json" ]]; then
      printf '错误: --offline 模式下未找到有效的 SwiftPM 缓存目录: %s\n' "${SOURCE_PACKAGES_DIR}" >&2
      printf '提示: 请先在联网环境下构建以生成缓存，或使用 --source-packages <dir> 指向已有缓存（如 %s/build/SourcePackages），或去掉 --offline。\n' "${REPO_ROOT}" >&2
      exit 1
    fi
  fi
else
  run_cmd mkdir -p "${SOURCE_PACKAGES_DIR}"
fi

XCODEBUILD_ARGS=(
  archive
  -project "${PROJECT_PATH}"
  -scheme "${SCHEME}"
  -configuration "${CONFIGURATION}"
  -archivePath "${ARCHIVE_PATH}"
  -derivedDataPath "${DERIVED_DATA_PATH}"
  -clonedSourcePackagesDirPath "${SOURCE_PACKAGES_DIR}"
  "ARCHS=${ARCHS}"
  "ONLY_ACTIVE_ARCH=NO"
)

if [[ "${OFFLINE}" == "true" ]]; then
  XCODEBUILD_ARGS+=(-disableAutomaticPackageResolution)
fi

if [[ "${ADHOC}" == "true" ]]; then
  XCODEBUILD_ARGS+=(
    "CODE_SIGN_IDENTITY=-"
    "CODE_SIGN_STYLE=Manual"
    "DEVELOPMENT_TEAM="
    "CODE_SIGNING_ALLOWED=NO"
  )
fi

if [[ "${DRY_RUN}" == "true" ]]; then
  run_cmd xcodebuild "${XCODEBUILD_ARGS[@]}"
else
  if ! xcodebuild "${XCODEBUILD_ARGS[@]}"; then
    printf '\n错误: Release 构建失败（当前架构: %s）。\n' "${ARCHS}" >&2
    if [[ "${ARCHS}" != "arm64" ]]; then
      printf '提示: 任一架构失败不会静默降级；如需仅构建 Apple Silicon 版本，请执行:\n  Scripts/package-internal.sh --arch arm64\n' >&2
    fi
    print_package_resolution_hints
    exit 1
  fi
fi

ARCHIVED_APP="${ARCHIVE_PATH}/Products/Applications/Scribe.app"
run_cmd ditto "${ARCHIVED_APP}" "${APP_PATH}"

printf '==> 步骤 2/4: 代码签名与架构校验\n'
if [[ "${ADHOC}" == "true" ]]; then
  sign_adhoc_inside_out "${APP_PATH}"
else
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] # 沿用工程签名（App/Signing.local.xcconfig 若存在则为 Apple Development，否则为 ad-hoc）\n'
  fi
fi

verify_app_signature_and_archs "${APP_PATH}"

if [[ "${DRY_RUN}" == "true" ]]; then
  VERSION="${PLANNED_VERSION}"
  BUILD_NUM="${PLANNED_BUILD}"
else
  VERSION="$(read_plist_value "${APP_PATH}/Contents/Info.plist" "CFBundleShortVersionString" "${PLANNED_VERSION}")"
  BUILD_NUM="$(read_plist_value "${APP_PATH}/Contents/Info.plist" "CFBundleVersion" "${PLANNED_BUILD}")"
fi

OUTPUT_DMG="${OUTPUT_DIR}/Scribe-${VERSION}-${BUILD_NUM}-internal.dmg"
SHA256_FILE="${OUTPUT_DMG}.sha256"
INFO_TXT="${OUTPUT_DIR}/Scribe-${VERSION}-${BUILD_NUM}-internal.txt"

printf '==> 步骤 3/4: 生成内部分发 DMG (%s)\n' "${OUTPUT_DMG}"
if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run] 创建临时暂存目录 <STAGING_DIR>\n'
  printf '[dry-run] ditto %q <STAGING_DIR>/Scribe.app\n' "${APP_PATH}"
  printf '[dry-run] ln -s /Applications <STAGING_DIR>/Applications\n'
  printf '[dry-run] 写入 <STAGING_DIR>/安装说明.txt\n'
  printf '[dry-run] hdiutil create -volname %q -srcfolder <STAGING_DIR> -ov -format UDZO %q\n' "Scribe" "${OUTPUT_DMG}"
else
  STAGING_DIR="$(mktemp -d)"
  cleanup() {
    rm -rf "${STAGING_DIR}"
  }
  trap cleanup EXIT

  ditto "${APP_PATH}" "${STAGING_DIR}/Scribe.app"
  ln -s /Applications "${STAGING_DIR}/Applications"
  write_install_instructions "${STAGING_DIR}/安装说明.txt"

  hdiutil create \
    -volname "Scribe" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    "${OUTPUT_DMG}"
fi

printf '==> 步骤 4/4: 计算与校验 SHA-256 并生成构建信息\n'
if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run] (cd %q && shasum -a 256 %q) > %q\n' "$(dirname "${OUTPUT_DMG}")" "$(basename "${OUTPUT_DMG}")" "${SHA256_FILE}"
  printf '[dry-run] cat %q\n' "${SHA256_FILE}"
  printf '[dry-run] (cd %q && shasum -a 256 -c %q)\n' "$(dirname "${OUTPUT_DMG}")" "$(basename "${SHA256_FILE}")"
  printf '[dry-run] 写入构建信息: %s (Version=%s, Build=%s, Commit=<git rev-parse --short HEAD[-dirty]>, Built-At=<timestamp>, SHA256=<hash>)\n' \
    "${INFO_TXT}" "${VERSION}" "${BUILD_NUM}"
else
  (cd "$(dirname "${OUTPUT_DMG}")" && shasum -a 256 "$(basename "${OUTPUT_DMG}")") > "${SHA256_FILE}"
  cat "${SHA256_FILE}"
  (cd "$(dirname "${OUTPUT_DMG}")" && shasum -a 256 -c "$(basename "${SHA256_FILE}")")
  DMG_SHA256="$(awk '{print $1}' "${SHA256_FILE}")"
  write_build_info_txt "${INFO_TXT}" "${VERSION}" "${BUILD_NUM}" "$(basename "${OUTPUT_DMG}")" "${DMG_SHA256}"
  printf '✓ 构建信息已写入: %s\n' "${INFO_TXT}"
fi

if [[ "${CLEAN}" == "true" ]]; then
  printf '==> 清理构建中间产物 (--clean)\n'
  if [[ "${DRY_RUN}" == "true" ]]; then
    if [[ "${KEEP_ARCHIVE}" == "true" ]]; then
      printf '[dry-run] rm -rf %q %q\n' "${DERIVED_DATA_PATH}" "${APP_PATH}"
      printf '[dry-run] # 保留 xcarchive (--keep-archive): %s\n' "${ARCHIVE_PATH}"
    else
      printf '[dry-run] rm -rf %q %q %q\n' "${DERIVED_DATA_PATH}" "${ARCHIVE_PATH}" "${APP_PATH}"
    fi
    printf '[dry-run] # 保留 SwiftPM 依赖缓存: %s\n' "${SOURCE_PACKAGES_DIR}"
  else
    if [[ ! -s "${OUTPUT_DMG}" || ! -s "${SHA256_FILE}" || ! -s "${INFO_TXT}" ]]; then
      printf '错误: 分发产物不完整，跳过清理以保留现场\n' >&2
      exit 1
    fi

    CLEAN_TARGETS=("${DERIVED_DATA_PATH}" "${APP_PATH}")
    if [[ "${KEEP_ARCHIVE}" != "true" ]]; then
      CLEAN_TARGETS+=("${ARCHIVE_PATH}")
    fi

    TOTAL_KB=0
    for target in "${CLEAN_TARGETS[@]}"; do
      if [[ -e "${target}" ]]; then
        target_kb="$(du -sk "${target}" | awk '{print $1}')"
        TOTAL_KB=$(( TOTAL_KB + target_kb ))
        rm -rf "${target}"
      fi
    done

    printf '✓ 清理完成，释放空间: %s\n' "$(format_kb "${TOTAL_KB}")"
    if [[ "${KEEP_ARCHIVE}" == "true" ]]; then
      printf '✓ 已保留 Scribe.xcarchive (--keep-archive): %s\n' "${ARCHIVE_PATH}"
    fi
  fi
fi

printf '==> 内部分发打包完成: %s\n' "${OUTPUT_DMG}"

if [[ "${DRY_RUN}" == "true" ]]; then
  if [[ "${BUMP_BUILD}" == "true" || -n "${TARGET_VERSION}" ]]; then
    printf '[dry-run] 提示: Info.plist 版本已改,请单独提交\n'
    printf '[dry-run] git -C %q diff --stat App/Resources/Info.plist\n' "${REPO_ROOT}"
  fi
elif [[ "${PLIST_MODIFIED}" == "true" ]]; then
  printf '\n提示: Info.plist 版本已改,请单独提交\n'
  git -C "${REPO_ROOT}" diff --stat App/Resources/Info.plist
fi
