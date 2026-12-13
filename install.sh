#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="/etc/default/agy-brain-tmpfs"
MAIN_SERVICE="agy-brain-tmpfs.service"
SYNC_SERVICE="agy-brain-tmpfs-sync.service"
SYNC_TIMER="agy-brain-tmpfs-sync.timer"

TARGET_USER="${SUDO_USER:-}"
TARGET_MODE="auto"
DESKTOP_SIZE="8G"
CLI_SIZE="4G"
SYNC_INTERVAL="5min"
SYNC_DELETE="0"

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]

Options:
  --user <USER>         Target Linux user (default: $SUDO_USER)
  --target <MODE>       desktop | cli | both | auto (default: auto)
  --size <SIZE>         Desktop tmpfs capacity limit (default: 8G)
  --cli-size <SIZE>     CLI tmpfs capacity limit (default: 4G)
  --interval <DURATION> Periodic sync interval (default: 5min)
  --enable-delete       Enable SYNC_DELETE=1 (default: 0 for safety)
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
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ "$(id -u)" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo $0" >&2
  exit 1
fi

if [[ -z "${TARGET_USER}" || "${TARGET_USER}" == "root" ]]; then
  echo "错误：无法自动确定普通用户名，请使用 --user <username> 指定。" >&2
  exit 1
fi

if ! id "${TARGET_USER}" >/dev/null 2>&1; then
  echo "错误：用户 '${TARGET_USER}' 不存在。" >&2
  exit 1
fi

for sz in "${DESKTOP_SIZE}" "${CLI_SIZE}"; do
  if [[ ! "${sz}" =~ ^[0-9]+[GMK]?$ ]]; then
    echo "错误：容量格式无效 '${sz}'（示例：8G、16G、4096M）。" >&2
    exit 2
  fi
done

for cmd in rsync findmnt flock systemctl runuser systemd-escape; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "错误：缺少依赖命令 '${cmd}'，请先安装后重试。" >&2
    exit 1
  fi
done

TARGET_UID="$(id -u "${TARGET_USER}")"
TARGET_GID="$(id -g "${TARGET_USER}")"
TARGET_GROUP="$(id -gn "${TARGET_USER}")"
TARGET_HOME="$(getent passwd "${TARGET_USER}" | cut -d: -f6)"

if [[ -z "${TARGET_HOME}" || ! -d "${TARGET_HOME}" ]]; then
  echo "错误：未找到用户 '${TARGET_USER}' 的家目录。" >&2
  exit 1
fi

check_not_running() {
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
  [[ "$(findmnt -n -o FSTYPE --target "${dir}" 2>/dev/null || true)" == "tmpfs" ]] \
    && [[ "$(findmnt -n -o TARGET --target "${dir}" 2>/dev/null || true)" == "${dir}" ]]
}

is_paused_bind_mounted_at() {
  local ram_dir="$1" disk_dir="$2"
  [[ -d "${ram_dir}" && -d "${disk_dir}" ]] && ! is_tmpfs_mounted_at "${ram_dir}" \
    && [[ "$(stat -c '%d:%i' "${ram_dir}" 2>/dev/null || true)" == "$(stat -c '%d:%i' "${disk_dir}" 2>/dev/null || true)" ]]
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

TARGETS_STR="${TARGETS_LIST[*]}"
echo "目标用户: ${TARGET_USER} (uid=${TARGET_UID}, gid=${TARGET_GID}, home=${TARGET_HOME})"
echo "托管目标: ${TARGETS_STR} (desktop=${DESKTOP_SIZE}, cli=${CLI_SIZE}, interval=${SYNC_INTERVAL}, delete=${SYNC_DELETE})"

NOSWAP_OPT=""
if kernel_supports_noswap; then
  NOSWAP_OPT=",noswap"
else
  echo "提示：当前内核 $(uname -r) < 6.4，自动省略 tmpfs 的 noswap 挂载选项。"
fi

MOUNT_UNITS=()
CREATED_BACKUPS=()

# Pre-flight validation across all selected targets before mutating anything
for t in "${TARGETS_LIST[@]}"; do
  base="${DESKTOP_BASE}"
  [[ "${t}" == "cli" ]] && base="${CLI_BASE}"
  ram_dir="${base}/brain"
  disk_dir="${base}/brain.disk"

  if is_paused_bind_mounted_at "${ram_dir}" "${disk_dir}"; then
    echo "错误：[${t}] 当前处于暂停（临时切回 SSD）状态，请先执行 sudo agy-brain-tmpfs-sync resume。" >&2
    exit 1
  fi
  if ! is_tmpfs_mounted_at "${ram_dir}"; then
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
done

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
    chmod 0700 "${disk_dir}"
    install -d -m 0700 -o "${TARGET_USER}" -g "${TARGET_GROUP}" "${ram_dir}"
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
#   0 = do NOT propagate deletions to brain.disk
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
ExecStop=/usr/local/bin/agy-brain-tmpfs-sync sync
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
systemctl enable --now "${SYNC_TIMER}"

echo "4/4 检查状态："
/usr/local/bin/agy-brain-tmpfs-sync status
echo
echo "安装完成！现在可以重新打开 Antigravity。"
if [[ "${#CREATED_BACKUPS[@]}" -gt 0 ]]; then
  echo "提示：已创建首次独立 CoW 备份：${CREATED_BACKUPS[*]}（验收无误后可自行删除）。"
fi
