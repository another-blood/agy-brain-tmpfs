#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${AGY_CONFIG_FILE:-/etc/default/agy-brain-tmpfs}"
MAIN_SERVICE="agy-brain-tmpfs.service"
SYNC_SERVICE="agy-brain-tmpfs-sync.service"
SYNC_TIMER="agy-brain-tmpfs-sync.timer"

TARGET_USER="${SUDO_USER:-}"
TARGET_MODE="auto"
DESKTOP_SIZE="8G"
CLI_SIZE="4G"
SYNC_INTERVAL="5min"
SYNC_DELETE="0"
DRY_RUN_VALIDATE_ONLY=0

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]

Options:
  --user <USER>         Target Linux user (default: $SUDO_USER)
  --target <MODE>       desktop | cli | both | auto (default: auto)
  --size <SIZE>         Desktop tmpfs capacity limit (default: 8G; must be > 0)
  --cli-size <SIZE>     CLI tmpfs capacity limit (default: 4G; must be > 0)
  --interval <DURATION> Periodic sync interval (default: 5min)
  --enable-delete       Enable SYNC_DELETE=1 (default: 0 for safety)
  --validate-only       Validate arguments, targets, and capacity without modifying the system
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) TARGET_USER="$2"; shift 2 ;;
    --target) TARGET_MODE="$2"; shift 2 ;;
    --size) DESKTOP_SIZE="$2"; shift 2 ;;
    --cli-size) CLI_SIZE="$2"; shift 2 ;;
    --interval) SYNC_INTERVAL="$2"; shift 2 ;;
    --enable-delete) SYNC_DELETE="1"; shift ;;
    --validate-only) DRY_RUN_VALIDATE_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

validate_positive_size() {
  # Reject 0, 0G, 0M, 00G, etc. because tmpfs size=0 removes the capacity limit!
  [[ "$1" =~ ^[1-9][0-9]*[GMK]?$ ]]
}

size_to_bytes() {
  local sz="$1"
  local num suffix
  if [[ "${sz}" =~ ^([1-9][0-9]*)([GMK]?)$ ]]; then
    num="${BASH_REMATCH[1]}"
    suffix="${BASH_REMATCH[2]}"
  else
    return 1
  fi
  case "${suffix}" in
    G) echo $((num * 1024 * 1024 * 1024)) ;;
    M) echo $((num * 1024 * 1024)) ;;
    K) echo $((num * 1024)) ;;
    "") echo "${num}" ;;
  esac
}

for sz in "${DESKTOP_SIZE}" "${CLI_SIZE}"; do
  if ! validate_positive_size "${sz}"; then
    echo "错误：容量参数无效 '${sz}'（必须为正数，禁止 0/0G，示例：8G、16G、4096M）。" >&2
    exit 2
  fi
done

if [[ "${DRY_RUN_VALIDATE_ONLY}" -eq 0 && "$(id -u)" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo $0" >&2
  exit 1
fi

if [[ -z "${TARGET_USER}" ]]; then
  if [[ "${DRY_RUN_VALIDATE_ONLY}" -eq 1 ]]; then
    TARGET_USER="$(id -un)"
  else
    echo "错误：无法自动确定普通用户名，请使用 --user <username> 指定。" >&2
    exit 1
  fi
fi

if [[ "${DRY_RUN_VALIDATE_ONLY}" -eq 0 && "${TARGET_USER}" == "root" ]]; then
  echo "错误：请使用 --user <username> 指定普通桌面用户，不要直接针对 root 安装。" >&2
  exit 1
fi

if ! id "${TARGET_USER}" >/dev/null 2>&1; then
  echo "错误：用户 '${TARGET_USER}' 不存在。" >&2
  exit 1
fi

for cmd in rsync findmnt flock systemctl runuser systemd-escape; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "错误：缺少依赖命令 '${cmd}'，请先安装后重试。" >&2
    exit 1
  fi
done

TARGET_UID="$(id -u "${TARGET_USER}")"
TARGET_GID="$(id -g "${TARGET_USER}")"
TARGET_GROUP="$(id -gn "${TARGET_USER}")"
TARGET_HOME="${AGY_TARGET_HOME:-$(getent passwd "${TARGET_USER}" | cut -d: -f6)}"

if [[ -z "${TARGET_HOME}" || ! -d "${TARGET_HOME}" ]]; then
  echo "错误：未找到用户 '${TARGET_USER}' 的家目录。" >&2
  exit 1
fi

check_not_running() {
  if [[ "${DRY_RUN_VALIDATE_ONLY}" -eq 1 ]]; then
    return 0
  fi
  if pgrep -f '/antigravity/antigravity([[:space:]]|$)' >/dev/null 2>&1 \
    || pgrep -f 'language_server.*--override_ide_name[[:space:]]+antigravity' >/dev/null 2>&1 \
    || pgrep -f '/resources/bin/language_server' >/dev/null 2>&1 \
    || pgrep -x 'antigravity' >/dev/null 2>&1 \
    || pgrep -x 'agy' >/dev/null 2>&1; then
    echo "错误：检测到 Antigravity 或 agy CLI 仍在运行！" >&2
    echo "请先完全退出 Antigravity（例如 Ctrl+Q）后再执行本脚本。" >&2
    exit 1
  fi
}

kernel_supports_noswap() {
  local ver major minor
  ver="$(uname -r)"
  major="${ver%%.*}"
  minor="${ver#*.}"
  minor="${minor%%[^0-9]*}"
  [[ "${major}" -gt 6 || ( "${major}" -eq 6 && "${minor}" -ge 4 ) ]]
}

is_tmpfs_mounted_at() {
  local dir="$1"
  if [[ -n "${AGY_TEST_FSTYPE_OVERRIDE:-}" ]]; then
    [[ "${AGY_TEST_FSTYPE_OVERRIDE}" == "tmpfs" ]]
    return
  fi
  [[ "$(findmnt -n -o FSTYPE --target "${dir}" 2>/dev/null || true)" == "tmpfs" ]] \
    && [[ "$(findmnt -n -o TARGET --target "${dir}" 2>/dev/null || true)" == "${dir}" ]]
}

is_paused_bind_mounted_at() {
  local ram_dir="$1" disk_dir="$2"
  [[ -d "${ram_dir}" && -d "${disk_dir}" ]] && ! is_tmpfs_mounted_at "${ram_dir}" \
    && [[ "$(stat -c '%d:%i' "${ram_dir}" 2>/dev/null || true)" == "$(stat -c '%d:%i' "${disk_dir}" 2>/dev/null || true)" ]]
}

in_list() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    [[ "${item}" == "${needle}" ]] && return 0
  done
  return 1
}

check_not_running

# Resolve targets
TARGETS_LIST=()
DESKTOP_BASE="${TARGET_HOME}/.gemini/antigravity"
CLI_BASE="${TARGET_HOME}/.gemini/antigravity-cli"

case "${TARGET_MODE}" in
  desktop)
    TARGETS_LIST=(desktop)
    ;;
  cli)
    TARGETS_LIST=(cli)
    ;;
  both)
    TARGETS_LIST=(desktop cli)
    ;;
  auto)
    if [[ -d "${DESKTOP_BASE}/brain" || -d "${DESKTOP_BASE}/brain.disk" ]]; then
      TARGETS_LIST+=(desktop)
    fi
    if [[ -d "${CLI_BASE}/brain" || -d "${CLI_BASE}/brain.disk" ]]; then
      TARGETS_LIST+=(cli)
    fi
    if [[ "${#TARGETS_LIST[@]}" -eq 0 ]]; then
      echo "错误：在 ${TARGET_HOME}/.gemini/ 下未找到 Antigravity Desktop 或 CLI 的 brain 目录。" >&2
      echo "请先至少运行一次 Antigravity 或用 --target desktop|cli 指定。" >&2
      exit 1
    fi
    ;;
  *)
    echo "错误：未知 --target 模式 '${TARGET_MODE}'（可选：desktop | cli | both | auto）。" >&2
    exit 2
    ;;
esac

# CRITICAL: Guard against shrinking active/managed targets on reinstall!
# Removing an active target from TARGETS would leave its tmpfs mounted without sync, risking data loss on reboot.
EXISTING_TARGETS=()
if [[ -r "${CONFIG_FILE}" ]]; then
  existing_targets_str="$(grep -E '^TARGETS=' "${CONFIG_FILE}" | tail -n1 | sed -E 's/^TARGETS=//; s/^"//; s/"$//' || true)"
  for et in ${existing_targets_str}; do
    EXISTING_TARGETS+=("${et}")
  done
fi
for candidate in desktop cli; do
  cbase="${DESKTOP_BASE}"
  [[ "${candidate}" == "cli" ]] && cbase="${CLI_BASE}"
  if is_tmpfs_mounted_at "${cbase}/brain" || [[ -d "${cbase}/brain.disk" ]]; then
    if ! in_list "${candidate}" "${EXISTING_TARGETS[@]:-}"; then
      EXISTING_TARGETS+=("${candidate}")
    fi
  fi
done

DROPPED_TARGETS=()
for et in "${EXISTING_TARGETS[@]:-}"; do
  [[ -z "${et}" ]] && continue
  if ! in_list "${et}" "${TARGETS_LIST[@]}"; then
    DROPPED_TARGETS+=("${et}")
  fi
done

if [[ "${#DROPPED_TARGETS[@]}" -gt 0 ]]; then
  echo "错误：检测到已启用/已迁移的目标被缩减移除：${DROPPED_TARGETS[*]}" >&2
  echo "直接缩减 --target 会导致被移除目标的 tmpfs 失去同步保护，重启时可能丢失数据！" >&2
  echo "请二选一：" >&2
  echo "  1) 保持完整目标重新安装（例如 --target both 或 --target auto）；" >&2
  echo "  2) 先执行 sudo ./uninstall.sh 安全回滚全部目标后，再按新目标重新安装。" >&2
  exit 1
fi

TARGETS_STR="${TARGETS_LIST[*]}"
echo "目标用户: ${TARGET_USER} (uid=${TARGET_UID}, gid=${TARGET_GID}, home=${TARGET_HOME})"
echo "托管目标: ${TARGETS_STR} (desktop=${DESKTOP_SIZE}, cli=${CLI_SIZE}, interval=${SYNC_INTERVAL}, delete=${SYNC_DELETE})"

# Pre-flight validation & capacity check across all selected targets before mutating anything
for t in "${TARGETS_LIST[@]}"; do
  base="${DESKTOP_BASE}"
  sz="${DESKTOP_SIZE}"
  if [[ "${t}" == "cli" ]]; then
    base="${CLI_BASE}"
    sz="${CLI_SIZE}"
  fi
  ram_dir="${base}/brain"
  disk_dir="${base}/brain.disk"

  if is_paused_bind_mounted_at "${ram_dir}" "${disk_dir}"; then
    echo "错误：[${t}] 当前处于暂停（临时切回 SSD）状态，请先执行 sudo agy-brain-tmpfs-sync resume。" >&2
    exit 1
  fi

  src_for_size="${ram_dir}"
  if is_tmpfs_mounted_at "${ram_dir}"; then
    src_for_size="${disk_dir}"
  else
    if [[ -e "${disk_dir}" ]]; then
      echo "错误：[${t}] 磁盘副本 ${disk_dir} 已存在但 ${ram_dir} 未挂载为 tmpfs，已中止以防覆盖数据。" >&2
      exit 1
    fi
    if [[ -L "${ram_dir}" ]]; then
      echo "错误：[${t}] ${ram_dir} 是符号链接，已中止安装。" >&2
      exit 1
    fi
    if [[ ! -d "${ram_dir}" ]]; then
      echo "错误：[${t}] 未找到源目录 ${ram_dir}。" >&2
      exit 1
    fi
  fi

  # Check that requested tmpfs size can fit existing non-task data + safety headroom (>= 256 MiB or 10%)
  if [[ -d "${src_for_size}" ]]; then
    limit_bytes="$(size_to_bytes "${sz}")"
    data_bytes="$(du -sb --exclude='*/.system_generated/tasks' "${src_for_size}" 2>/dev/null | awk '{print $1}')"
    data_bytes="${data_bytes:-0}"
    headroom=$((256 * 1024 * 1024))
    ten_pct=$((data_bytes / 10))
    (( ten_pct > headroom )) && headroom="${ten_pct}"
    required_bytes=$((data_bytes + headroom))
    if (( limit_bytes < required_bytes )); then
      echo "错误：[${t}] 设定容量 ${sz} 不足！现有非任务数据约 $((data_bytes / 1024 / 1024)) MiB，至少建议预留 $((required_bytes / 1024 / 1024)) MiB。" >&2
      exit 1
    fi
  fi
done

if [[ "${DRY_RUN_VALIDATE_ONLY}" -eq 1 ]]; then
  echo "校验通过（--validate-only 未修改系统）。"
  exit 0
fi

NOSWAP_OPT=""
if kernel_supports_noswap; then
  NOSWAP_OPT=",noswap"
else
  echo "提示：当前内核 $(uname -r) < 6.4，自动省略 tmpfs 的 noswap 挂载选项。"
fi

MOUNT_UNITS=()
CREATED_BACKUPS=()
NEWLY_MIGRATED_TARGETS=()
NEWLY_CREATED_MOUNT_UNITS=()
FRESH_INSTALL=0
[[ ! -f "${CONFIG_FILE}" ]] && FRESH_INSTALL=1

# Snapshot existing config & systemd units before overwriting so failed updates/expansions roll back cleanly.
ROLLBACK_ETC_BACKUP="$(mktemp -d /tmp/agy-brain-install-backup.XXXXXX)"
cleanup_backup_tmp() {
  rm -rf "${ROLLBACK_ETC_BACKUP}" 2>/dev/null || true
}
if [[ "${FRESH_INSTALL}" -eq 0 ]]; then
  mkdir -p "${ROLLBACK_ETC_BACKUP}/default" "${ROLLBACK_ETC_BACKUP}/systemd"
  [[ -f "${CONFIG_FILE}" ]] && cp -a "${CONFIG_FILE}" "${ROLLBACK_ETC_BACKUP}/default/"
  for existing_unit in \
    "/etc/systemd/system/${MAIN_SERVICE}" \
    "/etc/systemd/system/${SYNC_SERVICE}" \
    "/etc/systemd/system/${SYNC_TIMER}"; do
    [[ -f "${existing_unit}" ]] && cp -a "${existing_unit}" "${ROLLBACK_ETC_BACKUP}/systemd/"
  done
  for et in "${EXISTING_TARGETS[@]:-}"; do
    [[ -z "${et}" ]] && continue
    ebase="${DESKTOP_BASE}"
    [[ "${et}" == "cli" ]] && ebase="${CLI_BASE}"
    emu="$(systemd-escape -p --suffix=mount "${ebase}/brain")"
    [[ -f "/etc/systemd/system/${emu}" ]] && cp -a "/etc/systemd/system/${emu}" "${ROLLBACK_ETC_BACKUP}/systemd/"
  done
fi

rollback_on_error() {
  local rc=$?
  trap - ERR
  local rollback_failed=0
  echo >&2
  echo "错误：安装中途失败（exit=${rc}），正在自动回滚本次变更..." >&2

  if [[ "${FRESH_INSTALL}" -eq 1 ]]; then
    systemctl disable --now "${SYNC_TIMER}" 2>/dev/null || true
    systemctl disable --now "${MAIN_SERVICE}" 2>/dev/null || true
  fi

  local t base ram_dir disk_dir mu
  for t in "${NEWLY_MIGRATED_TARGETS[@]:-}"; do
    [[ -z "${t}" ]] && continue
    base="${DESKTOP_BASE}"
    [[ "${t}" == "cli" ]] && base="${CLI_BASE}"
    ram_dir="${base}/brain"
    disk_dir="${base}/brain.disk"
    mu="$(systemd-escape -p --suffix=mount "${ram_dir}")"

    systemctl disable --now "${mu}" 2>/dev/null || true

    if [[ "$(findmnt -n -o TARGET --target "${ram_dir}" 2>/dev/null || true)" == "${ram_dir}" ]]; then
      echo "  [${t}] 错误：${ram_dir} 卸载失败，仍处于挂载状态！将保留挂载单元与恢复工具。" >&2
      rollback_failed=1
      continue
    fi

    rm -f "/etc/systemd/system/${mu}" 2>/dev/null || true

    if [[ -d "${disk_dir}" ]]; then
      if [[ ! -e "${ram_dir}" ]]; then
        if mv "${disk_dir}" "${ram_dir}"; then
          echo "  [${t}] 已恢复原磁盘目录 ${ram_dir}" >&2
        else
          echo "  [${t}] 错误：无法将 ${disk_dir} 还原到 ${ram_dir}！" >&2
          rollback_failed=1
        fi
      elif [[ -d "${ram_dir}" ]]; then
        if rmdir "${ram_dir}" 2>/dev/null && mv "${disk_dir}" "${ram_dir}"; then
          echo "  [${t}] 已恢复原磁盘目录 ${ram_dir}" >&2
        else
          echo "  [${t}] 错误：无法清理空挂载点或还原 ${disk_dir} -> ${ram_dir}！" >&2
          rollback_failed=1
        fi
      else
        echo "  [${t}] 错误：${ram_dir} 状态异常，无法还原 ${disk_dir}！" >&2
        rollback_failed=1
      fi
    fi
  done

  for mu in "${NEWLY_CREATED_MOUNT_UNITS[@]:-}"; do
    [[ -z "${mu}" ]] && continue
    local mu_path="/etc/systemd/system/${mu}"
    local mu_where=""
    [[ -f "${mu_path}" ]] && mu_where="$(grep -E '^Where=' "${mu_path}" | head -n1 | cut -d= -f2 || true)"
    if [[ -n "${mu_where}" && "$(findmnt -n -o TARGET --target "${mu_where}" 2>/dev/null || true)" == "${mu_where}" ]]; then
      echo "  警告：${mu_where} 仍处于挂载状态，保留 ${mu} 以便人工恢复。" >&2
      rollback_failed=1
      continue
    fi
    systemctl disable --now "${mu}" 2>/dev/null || true
    rm -f "${mu_path}" 2>/dev/null || true
  done

  if [[ "${rollback_failed}" -eq 0 ]]; then
    if [[ "${FRESH_INSTALL}" -eq 1 ]]; then
      rm -f \
        "/etc/systemd/system/${MAIN_SERVICE}" \
        "/etc/systemd/system/${SYNC_SERVICE}" \
        "/etc/systemd/system/${SYNC_TIMER}" \
        "${CONFIG_FILE}" \
        /usr/lib/systemd/system-sleep/agy-brain-tmpfs-sleep \
        /usr/local/bin/agy-brain-tmpfs-sync 2>/dev/null || true
    else
      # Restore previous config and systemd units on failed expansion/update
      if [[ -f "${ROLLBACK_ETC_BACKUP}/default/$(basename "${CONFIG_FILE}")" ]]; then
        cp -a "${ROLLBACK_ETC_BACKUP}/default/$(basename "${CONFIG_FILE}")" "${CONFIG_FILE}"
        echo "  已恢复原配置文件 ${CONFIG_FILE}" >&2
      fi
      if [[ -d "${ROLLBACK_ETC_BACKUP}/systemd" ]]; then
        for bak in "${ROLLBACK_ETC_BACKUP}/systemd/"*; do
          [[ -f "${bak}" ]] || continue
          cp -a "${bak}" "/etc/systemd/system/$(basename "${bak}")"
        done
        echo "  已恢复原 systemd 单元配置" >&2
      fi
    fi
  else
    echo "  提示：因存在未卸载挂载点或未还原目录，已保留 ${CONFIG_FILE}、systemd 单元及 /usr/local/bin/agy-brain-tmpfs-sync 以便排查和恢复。" >&2
  fi

  cleanup_backup_tmp
  systemctl daemon-reload 2>/dev/null || true
  if [[ "${rollback_failed}" -eq 0 ]]; then
    echo "回滚完成，请根据上方报错信息排查后重试。" >&2
  else
    echo "警告：回滚未完成！请先检查 findmnt 与目录状态，处理残留挂载后手动恢复或重新运行卸载。" >&2
  fi
  exit "${rc}"
}
trap rollback_on_error ERR

echo "1/4 准备磁盘副本与挂载点..."
for t in "${TARGETS_LIST[@]}"; do
  base="${DESKTOP_BASE}"
  sz="${DESKTOP_SIZE}"
  if [[ "${t}" == "cli" ]]; then
    base="${CLI_BASE}"
    sz="${CLI_SIZE}"
  fi
  ram_dir="${base}/brain"
  disk_dir="${base}/brain.disk"
  backup_dir="${base}/brain.pre-tmpfs-backup"
  mount_unit="$(systemd-escape -p --suffix=mount "${ram_dir}")"
  MOUNT_UNITS+=("${mount_unit}")

  if is_tmpfs_mounted_at "${ram_dir}"; then
    echo "  [${t}] 已挂载为 tmpfs，将更新配置..."
  else
    if [[ ! -e "${backup_dir}" ]] \
      && [[ "$(findmnt -n -o FSTYPE --target "${ram_dir}" 2>/dev/null || true)" == "btrfs" ]]; then
      echo "  [${t}] 检测到 btrfs，创建零空间占用的首次 CoW 独立备份 ${backup_dir} ..."
      runuser -u "${TARGET_USER}" -- cp -a --reflink=always "${ram_dir}" "${backup_dir}"
      chmod 0700 "${backup_dir}"
      CREATED_BACKUPS+=("${backup_dir}")
    elif [[ ! -e "${backup_dir}" ]]; then
      echo "  [${t}] 提示：非 btrfs 文件系统，建议首次验收前保留一份独立备份。"
    fi

    echo "  [${t}] 迁移 ${ram_dir} -> ${disk_dir} ..."
    mv "${ram_dir}" "${disk_dir}"
    # Register rollback immediately after mv succeeds so any subsequent failure restores brain.disk -> brain!
    NEWLY_MIGRATED_TARGETS+=("${t}")
    chmod 0700 "${disk_dir}"
    install -d -m 0700 -o "${TARGET_USER}" -g "${TARGET_GROUP}" "${ram_dir}"
  fi

  if [[ ! -f "/etc/systemd/system/${mount_unit}" ]]; then
    NEWLY_CREATED_MOUNT_UNITS+=("${mount_unit}")
  fi

  cat > "/etc/systemd/system/${mount_unit}" <<EOF
[Unit]
Description=Tmpfs RAM disk for Antigravity ${t} brain directory
RequiresMountsFor=${base}
Before=display-manager.service ${MAIN_SERVICE}

[Mount]
What=tmpfs
Where=${ram_dir}
Type=tmpfs
Options=rw,nosuid,nodev,noatime${NOSWAP_OPT},size=${sz},uid=${TARGET_UID},gid=${TARGET_GID},mode=0700

[Install]
WantedBy=local-fs.target
EOF
  chmod 0644 "/etc/systemd/system/${mount_unit}"
done

echo "2/4 安装同步脚本、配置文件、systemd 单元与睡眠钩子..."
install -m 0755 "${SCRIPT_DIR}/agy-brain-tmpfs-sync" /usr/local/bin/agy-brain-tmpfs-sync
install -m 0755 "${SCRIPT_DIR}/agy-brain-tmpfs-sleep" /usr/lib/systemd/system-sleep/agy-brain-tmpfs-sleep

# Preserve existing SYNC_DELETE preference on re-install unless --enable-delete was passed
if [[ -r "${CONFIG_FILE}" && "${SYNC_DELETE}" == "0" ]]; then
  existing_delete="$(grep -E '^SYNC_DELETE=' "${CONFIG_FILE}" | tail -n1 | cut -d= -f2 || true)"
  [[ "${existing_delete}" == "1" ]] && SYNC_DELETE="1"
fi

cat > "${CONFIG_FILE}" <<EOF
# Managed by agy-brain-tmpfs install.sh
TARGET_USER=${TARGET_USER}
TARGET_GROUP=${TARGET_GROUP}
TARGET_HOME=${TARGET_HOME}
TARGETS="${TARGETS_STR}"

# Safe default before recovery flow is verified:
#   0 = do NOT propagate deletions to brain.disk (deleted files reappear after reload)
#   1 = propagate deletions from RAM to brain.disk via rsync --delete
SYNC_DELETE=${SYNC_DELETE}
EOF
chmod 0644 "${CONFIG_FILE}"

MOUNT_UNITS_STR="${MOUNT_UNITS[*]}"
cat > "/etc/systemd/system/${MAIN_SERVICE}" <<EOF
[Unit]
Description=Load and persist Antigravity brain tmpfs
Requires=${MOUNT_UNITS_STR}
After=${MOUNT_UNITS_STR}
Before=display-manager.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/agy-brain-tmpfs-sync load
ExecStop=/usr/local/bin/agy-brain-tmpfs-sync sync-strict
TimeoutStartSec=300
TimeoutStopSec=300

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "/etc/systemd/system/${MAIN_SERVICE}"

cat > "/etc/systemd/system/${SYNC_SERVICE}" <<EOF
[Unit]
Description=Periodic sync of Antigravity brain tmpfs to disk
Requires=${MAIN_SERVICE}
After=${MAIN_SERVICE}

[Service]
Type=oneshot
ExecStart=/usr/local/bin/agy-brain-tmpfs-sync sync
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
EOF
chmod 0644 "/etc/systemd/system/${SYNC_SERVICE}"

cat > "/etc/systemd/system/${SYNC_TIMER}" <<EOF
[Unit]
Description=Sync Antigravity brain tmpfs to disk every ${SYNC_INTERVAL}

[Timer]
OnBootSec=${SYNC_INTERVAL}
OnUnitActiveSec=${SYNC_INTERVAL}
AccuracySec=15s
Unit=${SYNC_SERVICE}

[Install]
WantedBy=timers.target
EOF
chmod 0644 "/etc/systemd/system/${SYNC_TIMER}"

echo "3/4 启用并启动 tmpfs 挂载与同步服务..."
systemctl daemon-reload
for mu in "${MOUNT_UNITS[@]}"; do
  systemctl enable --now "${mu}"
done
systemctl enable --now "${MAIN_SERVICE}"
# Explicitly run load so newly added targets (e.g. desktop -> both) are loaded even if RemainAfterExit service was already active!
/usr/local/bin/agy-brain-tmpfs-sync load
systemctl enable --now "${SYNC_TIMER}"

# Verify every configured target is mounted as tmpfs with a valid sentinel, and both service & timer are active.
for t in "${TARGETS_LIST[@]}"; do
  base="${DESKTOP_BASE}"
  [[ "${t}" == "cli" ]] && base="${CLI_BASE}"
  ram_dir="${base}/brain"
  if ! is_tmpfs_mounted_at "${ram_dir}"; then
    echo "错误：安装校验失败 — [${t}] ${ram_dir} 未挂载为 tmpfs！" >&2
    false
  fi
  if [[ ! -f "${ram_dir}/.agy_tmpfs_loaded" ]]; then
    echo "错误：安装校验失败 — [${t}] 缺少加载标记 ${ram_dir}/.agy_tmpfs_loaded！" >&2
    false
  fi
done
if ! systemctl is-active --quiet "${MAIN_SERVICE}" || ! systemctl is-active --quiet "${SYNC_TIMER}"; then
  echo "错误：安装校验失败 — ${MAIN_SERVICE} 或 ${SYNC_TIMER} 未处于 active 状态！" >&2
  false
fi

trap - ERR
cleanup_backup_tmp

echo "4/4 检查状态："
/usr/local/bin/agy-brain-tmpfs-sync status
echo
echo "安装完成！现在可以重新打开 Antigravity。"
if [[ "${#CREATED_BACKUPS[@]}" -gt 0 ]]; then
  echo "提示：已创建首次独立 CoW 备份：${CREATED_BACKUPS[*]}（验收无误后可自行删除）。"
fi
