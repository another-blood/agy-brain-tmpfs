#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="/etc/default/agy-brain-tmpfs"
MAIN_SERVICE="agy-brain-tmpfs.service"
SYNC_SERVICE="agy-brain-tmpfs-sync.service"
SYNC_TIMER="agy-brain-tmpfs-sync.timer"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo $0" >&2
  exit 1
fi

if pgrep -f '/antigravity/antigravity([[:space:]]|$)' >/dev/null 2>&1 \
  || pgrep -f 'language_server.*--override_ide_name[[:space:]]+antigravity' >/dev/null 2>&1 \
  || pgrep -f '/resources/bin/language_server' >/dev/null 2>&1 \
  || pgrep -x 'antigravity' >/dev/null 2>&1 \
  || pgrep -x 'agy' >/dev/null 2>&1; then
  echo "错误：检测到 Antigravity 或 agy CLI 仍在运行！" >&2
  echo "请先完全退出 Antigravity 后再执行卸载回滚。" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
TARGET_HOME=""
TARGETS=""

if [[ -r "${CONFIG_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${CONFIG_FILE}"
fi

if [[ -z "${TARGET_HOME}" && -n "${TARGET_USER}" ]]; then
  TARGET_HOME="$(getent passwd "${TARGET_USER}" 2>/dev/null | cut -d: -f6 || true)"
fi

if [[ -z "${TARGET_HOME}" ]]; then
  echo "错误：未找到 ${CONFIG_FILE} 且无法确定目标用户家目录。" >&2
  exit 1
fi

if [[ -z "${TARGETS}" ]]; then
  [[ -d "${TARGET_HOME}/.gemini/antigravity/brain.disk" ]] && TARGETS="${TARGETS} desktop"
  [[ -d "${TARGET_HOME}/.gemini/antigravity-cli/brain.disk" ]] && TARGETS="${TARGETS} cli"
  TARGETS="${TARGETS# }"
fi

is_tmpfs_mounted_at() {
  local dir="$1"
  [[ "$(findmnt -n -o FSTYPE --target "${dir}" 2>/dev/null || true)" == "tmpfs" ]] \
    && [[ "$(findmnt -n -o TARGET --target "${dir}" 2>/dev/null || true)" == "${dir}" ]]
}

is_paused_bind_mounted_at() {
  local ram_dir="$1" disk_dir="$2"
  [[ -d "${ram_dir}" && -d "${disk_dir}" ]] && ! is_tmpfs_mounted_at "${ram_dir}" \
    && [[ "$(stat -c '%d:%i' "${ram_dir}" 2>/dev/null || true)" == "$(stat -c '%d:%i' "${disk_dir}" 2>/dev/null || true)" ]]
}

target_base() {
  case "$1" in
    desktop) echo "${TARGET_HOME}/.gemini/antigravity" ;;
    cli)     echo "${TARGET_HOME}/.gemini/antigravity-cli" ;;
    *)       echo "错误：未知目标 $1" >&2; exit 1 ;;
  esac
}

SYNC_BIN="/usr/local/bin/agy-brain-tmpfs-sync"
if [[ ! -x "${SYNC_BIN}" && -x "${SCRIPT_DIR}/agy-brain-tmpfs-sync" ]]; then
  SYNC_BIN="${SCRIPT_DIR}/agy-brain-tmpfs-sync"
fi

echo "1/4 校验挂载状态并安全回盘（目标：${TARGETS:-无}）..."
NEED_STRICT_SYNC=0
for t in ${TARGETS}; do
  base="$(target_base "${t}")"
  ram_dir="${base}/brain"
  disk_dir="${base}/brain.disk"
  sentinel="${ram_dir}/.agy_tmpfs_loaded"

  if is_tmpfs_mounted_at "${ram_dir}"; then
    # CRITICAL: Before unmounting tmpfs, verify disk copy, sentinel, and sync tool.
    # On ANY failure, abort uninstall and KEEP tmpfs mounted so no RAM data is lost!
    if [[ ! -d "${disk_dir}" ]]; then
      echo "错误：[${t}] 缺少磁盘副本 ${disk_dir}！已中止卸载并保留内存盘，请先手动备份 ${ram_dir}。" >&2
      exit 1
    fi
    if [[ ! -f "${sentinel}" ]]; then
      echo "错误：[${t}] 缺少加载标记 ${sentinel}！为防丢失内存中的未同步数据，已中止卸载并保留内存盘。" >&2
      exit 1
    fi
    if [[ ! -x "${SYNC_BIN}" ]]; then
      echo "错误：未找到可执行的同步脚本！已中止卸载并保留内存盘。" >&2
      exit 1
    fi
    NEED_STRICT_SYNC=1
  fi
done

if [[ "${NEED_STRICT_SYNC}" -eq 1 ]]; then
  systemctl stop "${SYNC_TIMER}" 2>/dev/null || true
  while systemctl is-active --quiet "${SYNC_SERVICE}"; do
    sleep 0.5
  done

  if ! "${SYNC_BIN}" sync-strict; then
    echo "错误：最终严格回盘失败！已中止卸载并保留内存盘，请检查磁盘空间和日志。" >&2
    systemctl start "${SYNC_TIMER}" 2>/dev/null || true
    exit 1
  fi
fi

systemctl disable --now "${SYNC_TIMER}" 2>/dev/null || true
systemctl disable --now "${MAIN_SERVICE}" 2>/dev/null || true

MOUNT_UNITS_TO_REMOVE=()
for t in ${TARGETS}; do
  base="$(target_base "${t}")"
  ram_dir="${base}/brain"
  disk_dir="${base}/brain.disk"
  mount_unit="$(systemd-escape -p --suffix=mount "${ram_dir}")"
  MOUNT_UNITS_TO_REMOVE+=("${mount_unit}")

  systemctl disable --now "${mount_unit}" 2>/dev/null || true
  if is_paused_bind_mounted_at "${ram_dir}" "${disk_dir}"; then
    echo "  [${t}] 解除暂停状态的 SSD 临时绑定..."
    umount "${ram_dir}"
  fi

  if [[ "$(findmnt -n -o TARGET --target "${ram_dir}" 2>/dev/null || true)" == "${ram_dir}" ]]; then
    echo "错误：[${t}] ${ram_dir} 仍处于挂载状态，请检查占用进程（lsof +D ${ram_dir}）。已保留 ${disk_dir}。" >&2
    exit 1
  fi
done

echo "2/4 恢复磁盘目录..."
for t in ${TARGETS}; do
  base="$(target_base "${t}")"
  ram_dir="${base}/brain"
  disk_dir="${base}/brain.disk"

  if [[ -d "${disk_dir}" ]]; then
    if [[ -d "${ram_dir}" ]]; then
      if ! rmdir "${ram_dir}"; then
        echo "错误：[${t}] 卸载后的 ${ram_dir} 非空！已中止迁移以防覆盖，请手动检查 ${ram_dir} 和 ${disk_dir}。" >&2
        exit 1
      fi
    fi
    mv "${disk_dir}" "${ram_dir}"
    echo "  [${t}] 已还原 ${ram_dir}"
  fi
  rm -f "${base}/.brain-sync.lock" "${base}/.brain-sync.state"
done

echo "3/4 清理已安装的脚本与 systemd 单元..."
for mu in "${MOUNT_UNITS_TO_REMOVE[@]}"; do
  rm -f "/etc/systemd/system/${mu}"
done
rm -f \
  "/etc/systemd/system/${MAIN_SERVICE}" \
  "/etc/systemd/system/${SYNC_SERVICE}" \
  "/etc/systemd/system/${SYNC_TIMER}" \
  "${CONFIG_FILE}" \
  /usr/lib/systemd/system-sleep/agy-brain-tmpfs-sleep \
  /usr/local/bin/agy-brain-tmpfs-sync

echo "4/4 重载 systemd..."
systemctl daemon-reload
echo "回滚完成！所有托管目录已恢复为普通磁盘目录。"
for t in ${TARGETS}; do
  base="$(target_base "${t}")"
  if [[ -d "${base}/brain.pre-tmpfs-backup" ]]; then
    echo "提示：首次安装创建的独立备份 ${base}/brain.pre-tmpfs-backup 仍保留，如不再需要可自行删除。"
  fi
done
