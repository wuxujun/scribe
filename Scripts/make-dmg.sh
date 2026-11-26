#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ENV_FILE="${SCRIPT_DIR}/release.env"
APP_PATH="${REPO_ROOT}/Release/build/export/Scribe.app"
OUTPUT_DMG=""
DRY_RUN=false
SKIP_NOTARIZE=false

usage() {
  cat <<'EOF'
用法: Scripts/make-dmg.sh [选项]

选项:
  --dry-run        仅打印将执行的命令，不生成或签名 DMG
  --skip-notarize  跳过 DMG 公证与 staple（仅本地打包并签名）
  --app <path>     指定已签名公证的 .app 路径（默认: Release/build/export/Scribe.app）
  --output <path>  指定输出 DMG 路径（默认: Release/build/Scribe-<version>.dmg）
  --env <path>     指定环境变量文件（默认: Scripts/release.env）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=true
      shift
      ;;
    --app)
      APP_PATH="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DMG="$2"
      shift 2
      ;;
    --env)
      ENV_FILE="$2"
      shift 2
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

if [[ -f "${ENV_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
fi

DEVELOPER_ID_APPLICATION="${DEVELOPER_ID_APPLICATION:-}"

VERSION="1.0.0"
if [[ -f "${APP_PATH}/Contents/Info.plist" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || printf '1.0.0')"
elif [[ -f "${REPO_ROOT}/App/Resources/Info.plist" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${REPO_ROOT}/App/Resources/Info.plist" 2>/dev/null || printf '1.0.0')"
fi

if [[ -z "${OUTPUT_DMG}" ]]; then
  OUTPUT_DMG="${REPO_ROOT}/Release/build/Scribe-${VERSION}.dmg"
fi

if [[ "${DRY_RUN}" != "true" ]]; then
  if [[ ! -d "${APP_PATH}" ]]; then
    printf '错误: 未找到应用包: %s\n请先运行 Scripts/build.sh 并完成 .app 公证。\n' "${APP_PATH}" >&2
    exit 1
  fi
  if [[ -z "${DEVELOPER_ID_APPLICATION}" ]]; then
    printf '错误: 缺少 DEVELOPER_ID_APPLICATION 配置，请在 %s 中设置。\n' "${ENV_FILE}" >&2
    exit 1
  fi
fi

CERT_DISPLAY="${DEVELOPER_ID_APPLICATION:-<DEVELOPER_ID_APPLICATION>}"

if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run] 创建临时暂存目录 <STAGING_DIR>\n'
  printf '[dry-run] ditto %q <STAGING_DIR>/Scribe.app\n' "${APP_PATH}"
  printf '[dry-run] ln -s /Applications <STAGING_DIR>/Applications\n'
  printf '[dry-run] mkdir -p %q\n' "$(dirname "${OUTPUT_DMG}")"
  printf '[dry-run] hdiutil create -volname %q -srcfolder <STAGING_DIR> -ov -format UDZO %q\n' \
    "Scribe" "${OUTPUT_DMG}"
  printf '[dry-run] codesign --force --timestamp --sign %q %q\n' "${CERT_DISPLAY}" "${OUTPUT_DMG}"
  printf '[dry-run] codesign --verify --verbose=2 %q\n' "${OUTPUT_DMG}"
  if [[ "${SKIP_NOTARIZE}" != "true" ]]; then
    printf '[dry-run] %q --env %q %q\n' "${SCRIPT_DIR}/notarize.sh" "${ENV_FILE}" "${OUTPUT_DMG}"
  fi
  exit 0
fi

STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

mkdir -p "$(dirname "${OUTPUT_DMG}")"

printf '==> 步骤 1/4: 准备 DMG 内容（含 /Applications 快捷方式）\n'
ditto "${APP_PATH}" "${STAGING_DIR}/Scribe.app"
ln -s /Applications "${STAGING_DIR}/Applications"

printf '==> 步骤 2/4: 使用 hdiutil 生成只读压缩 DMG\n'
hdiutil create \
  -volname "Scribe" \
  -srcfolder "${STAGING_DIR}" \
  -ov \
  -format UDZO \
  "${OUTPUT_DMG}"

printf '==> 步骤 3/4: 签名 DMG\n'
codesign --force --timestamp --sign "${DEVELOPER_ID_APPLICATION}" "${OUTPUT_DMG}"
codesign --verify --verbose=2 "${OUTPUT_DMG}"

if [[ "${SKIP_NOTARIZE}" != "true" ]]; then
  printf '==> 步骤 4/4: 公证并 staple DMG\n'
  "${SCRIPT_DIR}/notarize.sh" --env "${ENV_FILE}" "${OUTPUT_DMG}"
else
  printf '==> 步骤 4/4: 已跳过 DMG 公证 (--skip-notarize)\n'
fi

printf '==> DMG 生成完成: %s\n' "${OUTPUT_DMG}"
