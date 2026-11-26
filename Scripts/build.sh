#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ENV_FILE="${SCRIPT_DIR}/release.env"
OUTPUT_DIR="${REPO_ROOT}/Release/build"
DRY_RUN=false
ARCHIVE_ONLY=false

usage() {
  cat <<'EOF'
用法: Scripts/build.sh [选项]

选项:
  --dry-run        仅打印将执行的命令，不实际构建或签名
  --archive-only   仅执行 xcodebuild archive 与本地归档校验（不执行 developer-id 导出）
  --env <path>     指定环境变量文件（默认: Scripts/release.env）
  --output <dir>   指定输出目录（默认: Release/build）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --archive-only)
      ARCHIVE_ONLY=true
      shift
      ;;
    --env)
      ENV_FILE="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DIR="$2"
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
TEAM_ID="${TEAM_ID:-}"

ARCHIVE_PATH="${OUTPUT_DIR}/Scribe.xcarchive"
EXPORT_DIR="${OUTPUT_DIR}/export"
EXPORT_OPTIONS_PLIST="${OUTPUT_DIR}/ExportOptions.plist"
PROJECT_PATH="${REPO_ROOT}/App/Scribe.xcodeproj"
SCHEME="Scribe"
CONFIGURATION="Release"

run_cmd() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

verify_app_signature() {
  local app_path="$1"
  local require_timestamp="$2"

  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[dry-run] codesign --verify --deep --strict --verbose=2 %q\n' "${app_path}"
    printf '[dry-run] codesign -dv --verbose=4 %q (检查 Hardened Runtime 与 Timestamp=%s)\n' "${app_path}" "${require_timestamp}"
    printf '[dry-run] codesign -d --entitlements - --xml %q (校验仅含 com.apple.security.device.audio-input)\n' "${app_path}"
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

  if [[ "${require_timestamp}" == "true" ]]; then
    if ! printf '%s\n' "${codesign_info}" | grep -qE '^Timestamp='; then
      printf '错误: 未检测到安全时间戳 (Timestamp=)\n' >&2
      exit 1
    fi
    printf '✓ 安全时间戳已启用\n'
  fi

  local entitlements_xml
  entitlements_xml="$(codesign -d --entitlements - --xml "${app_path}" 2>/dev/null || true)"
  if [[ -z "${entitlements_xml}" ]]; then
    printf '错误: 无法读取应用 entitlements\n' >&2
    exit 1
  fi

  local entitlement_keys
  entitlement_keys="$(printf '%s' "${entitlement_keys:-${entitlements_xml}}" | python3 -c '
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
}

if [[ "${DRY_RUN}" != "true" && "${ARCHIVE_ONLY}" != "true" ]]; then
  if [[ -z "${DEVELOPER_ID_APPLICATION}" || -z "${TEAM_ID}" ]]; then
    cat >&2 <<EOF
错误: 缺少发布签名配置（拒绝静默降级为 ad-hoc 签名）。
请在 ${ENV_FILE} 中设置以下变量：
  DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)"
  TEAM_ID="YOUR_TEAM_ID"

若当前仅持有 Apple Development 证书、仅需验证归档构建，可使用：
  Scripts/build.sh --archive-only
EOF
    exit 1
  fi

  if ! security find-identity -v -p codesigning | grep -Fq "${DEVELOPER_ID_APPLICATION}"; then
    cat >&2 <<EOF
错误: 钥匙串中未找到匹配的 Developer ID 证书: ${DEVELOPER_ID_APPLICATION}
请确认：
  1. 已加入付费 Apple Developer Program 并安装 Developer ID Application 证书与私钥；
  2. Apple Development 证书无法用于 developer-id 导出。
当前可用签名身份：
$(security find-identity -v -p codesigning || true)
EOF
    exit 1
  fi
fi

if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run] mkdir -p %q\n' "${OUTPUT_DIR}"
else
  mkdir -p "${OUTPUT_DIR}"
fi

printf '==> 步骤 1/3: Archive (%s / %s)\n' "${SCHEME}" "${CONFIGURATION}"
run_cmd xcodebuild archive \
  -project "${PROJECT_PATH}" \
  -scheme "${SCHEME}" \
  -configuration "${CONFIGURATION}" \
  -archivePath "${ARCHIVE_PATH}"

if [[ "${ARCHIVE_ONLY}" == "true" ]]; then
  printf '==> (--archive-only) 校验归档内应用\n'
  verify_app_signature "${ARCHIVE_PATH}/Products/Applications/Scribe.app" "false"
  printf '==> 完成（已跳过 developer-id 导出）\n'
  exit 0
fi

DISPLAY_CERT="${DEVELOPER_ID_APPLICATION:-<DEVELOPER_ID_APPLICATION>}"
DISPLAY_TEAM="${TEAM_ID:-<TEAM_ID>}"

printf '==> 步骤 2/3: 生成 ExportOptions.plist 并导出 Developer ID 包\n'
if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run] 写入 %q (method=developer-id, teamID=%s, signingCertificate=%s)\n' \
    "${EXPORT_OPTIONS_PLIST}" "${DISPLAY_TEAM}" "${DISPLAY_CERT}"
else
  cat > "${EXPORT_OPTIONS_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>${DEVELOPER_ID_APPLICATION}</string>
</dict>
</plist>
EOF
fi

run_cmd rm -rf "${EXPORT_DIR}"
run_cmd xcodebuild -exportArchive \
  -archivePath "${ARCHIVE_PATH}" \
  -exportOptionsPlist "${EXPORT_OPTIONS_PLIST}" \
  -exportPath "${EXPORT_DIR}"

printf '==> 步骤 3/3: 校验导出产物\n'
verify_app_signature "${EXPORT_DIR}/Scribe.app" "true"
printf '==> 构建与签名校验完成: %s/Scribe.app\n' "${EXPORT_DIR}"
