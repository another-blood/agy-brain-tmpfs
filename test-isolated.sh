#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_BIN="${SCRIPT_DIR}/agy-brain-tmpfs-sync"

TMP_ROOT="$(mktemp -d /tmp/agy-brain-tmpfs-test.XXXXXX)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

FAKE_HOME="${TMP_ROOT}/home"
DESKTOP_BASE="${FAKE_HOME}/.gemini/antigravity"
DESKTOP_RAM="${DESKTOP_BASE}/brain"
DESKTOP_DISK="${DESKTOP_BASE}/brain.disk"
CLI_BASE="${FAKE_HOME}/.gemini/antigravity-cli"
CLI_RAM="${CLI_BASE}/brain"
CLI_DISK="${CLI_BASE}/brain.disk"
FAKE_BIN="${TMP_ROOT}/fakebin"

mkdir -p "${DESKTOP_RAM}" "${DESKTOP_DISK}" "${CLI_RAM}" "${CLI_DISK}" "${FAKE_BIN}"

run_sync_env() {
  AGY_TARGET_USER="$(id -un)" \
  AGY_TARGET_HOME="${FAKE_HOME}" \
  AGY_TARGETS="${TEST_TARGETS:-desktop cli}" \
  AGY_CONFIG_FILE="${TMP_ROOT}/no-config" \
  AGY_TEST_FSTYPE_OVERRIDE="tmpfs" \
  "$@"
}

pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*" >&2; exit 1; }

echo "=== 1. Syntax check ==="
for f in agy-brain-tmpfs-sync agy-brain-tmpfs-sleep install.sh uninstall.sh test-isolated.sh; do
  bash -n "${SCRIPT_DIR}/${f}"
done
pass "All bash scripts pass bash -n"

echo "=== 2. Non-tmpfs mount rejection ==="
if AGY_TARGET_USER="$(id -un)" AGY_TARGET_HOME="${FAKE_HOME}" AGY_TARGETS="desktop cli" \
   AGY_CONFIG_FILE="${TMP_ROOT}/no-config" AGY_TEST_FSTYPE_OVERRIDE="btrfs" \
   "${SYNC_BIN}" load >/dev/null 2>&1; then
  fail "load should fail when mount is not tmpfs"
fi
pass "load rejects non-tmpfs mount"

echo "=== 3. Load failure (rsync rc=24) must NOT create sentinel and must BLOCK reverse sync ==="
mkdir -p "${DESKTOP_DISK}/conv-old" "${CLI_DISK}/cli-old"
echo "important-desktop" > "${DESKTOP_DISK}/conv-old/keep.md"
echo "important-cli" > "${CLI_DISK}/cli-old/keep.md"

cat > "${FAKE_BIN}/rsync" <<'EOF'
#!/usr/bin/env bash
exit 24
EOF
chmod +x "${FAKE_BIN}/rsync"

if PATH="${FAKE_BIN}:${PATH}" run_sync_env "${SYNC_BIN}" load >/dev/null 2>&1; then
  fail "load MUST fail on rsync rc=24"
fi
[[ ! -f "${DESKTOP_RAM}/.agy_tmpfs_loaded" ]] || fail "desktop sentinel must NOT exist after failed load"
[[ ! -f "${CLI_RAM}/.agy_tmpfs_loaded" ]] || fail "cli sentinel must NOT exist after failed load"

if AGY_SYNC_DELETE=1 run_sync_env "${SYNC_BIN}" sync >/dev/null 2>&1; then
  fail "reverse sync MUST be blocked when sentinel is missing"
fi
[[ -f "${DESKTOP_DISK}/conv-old/keep.md" ]] || fail "desktop disk file must remain untouched"
[[ -f "${CLI_DISK}/cli-old/keep.md" ]] || fail "cli disk file must remain untouched"
pass "Failed load (rc=24) blocks sentinel & protects both desktop and cli brain.disk"

echo "=== 4. Normal multi-target load + old & new session task log exclusion ==="
mkdir -p "${DESKTOP_DISK}/conv-old/.system_generated/tasks" "${CLI_DISK}/cli-old/.system_generated/tasks"
echo "old-desktop-task" > "${DESKTOP_DISK}/conv-old/.system_generated/tasks/task-1.log"
echo "old-cli-task" > "${CLI_DISK}/cli-old/.system_generated/tasks/task-2.log"

run_sync_env "${SYNC_BIN}" load >/dev/null
[[ -f "${DESKTOP_RAM}/.agy_tmpfs_loaded" && -f "${CLI_RAM}/.agy_tmpfs_loaded" ]] || fail "sentinels should exist"
[[ -f "${DESKTOP_RAM}/conv-old/keep.md" && -f "${CLI_RAM}/cli-old/keep.md" ]] || fail "files should load into RAM"
[[ ! -e "${DESKTOP_RAM}/conv-old/.system_generated/tasks/task-1.log" ]] || fail "old desktop task log must NOT load"
[[ ! -e "${CLI_RAM}/cli-old/.system_generated/tasks/task-2.log" ]] || fail "old cli task log must NOT load"

mkdir -p "${DESKTOP_RAM}/conv-new/.system_generated/tasks" "${CLI_RAM}/cli-new/.system_generated/tasks"
echo "new-desktop-runaway" > "${DESKTOP_RAM}/conv-new/.system_generated/tasks/task-99.log"
echo "new-cli-runaway" > "${CLI_RAM}/cli-new/.system_generated/tasks/task-88.log"
echo "desktop-artifact" > "${DESKTOP_RAM}/conv-new/plan.md"
echo "cli-artifact" > "${CLI_RAM}/cli-new/notes.md"

run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ -f "${DESKTOP_DISK}/conv-new/plan.md" && -f "${CLI_DISK}/cli-new/notes.md" ]] || fail "new artifacts must sync"
[[ ! -e "${DESKTOP_DISK}/conv-new/.system_generated/tasks/task-99.log" ]] || fail "new desktop task log must be excluded"
[[ ! -e "${CLI_DISK}/cli-new/.system_generated/tasks/task-88.log" ]] || fail "new cli task log must be excluded"
[[ -f "${DESKTOP_DISK}/conv-old/.system_generated/tasks/task-1.log" ]] || fail "existing desktop disk task log must stay intact"
[[ -f "${CLI_DISK}/cli-old/.system_generated/tasks/task-2.log" ]] || fail "existing cli disk task log must stay intact"
pass "Desktop + CLI task logs excluded while artifacts sync cleanly"

echo "=== 5. Same-second equal-size overwrite detection (--modify-window=-1) ==="
printf 'AAAA' > "${DESKTOP_RAM}/conv-new/same.txt"
run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ "$(cat "${DESKTOP_DISK}/conv-new/same.txt")" == "AAAA" ]] || fail "initial sync failed"
printf 'BBBB' > "${DESKTOP_RAM}/conv-new/same.txt"
run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ "$(cat "${DESKTOP_DISK}/conv-new/same.txt")" == "BBBB" ]] || fail "same-second equal-size overwrite was skipped!"
pass "Same-second equal-size overwrite synced accurately"

echo "=== 6. Default SYNC_DELETE=0 vs opt-in SYNC_DELETE=1 ==="
rm -f "${DESKTOP_RAM}/conv-new/plan.md"
run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ -f "${DESKTOP_DISK}/conv-new/plan.md" ]] || fail "SYNC_DELETE=0 must NOT delete disk files"
AGY_SYNC_DELETE=1 run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ ! -e "${DESKTOP_DISK}/conv-new/plan.md" ]] || fail "SYNC_DELETE=1 should propagate deletion"
[[ -f "${DESKTOP_DISK}/conv-old/.system_generated/tasks/task-1.log" ]] || fail "SYNC_DELETE=1 must keep excluded disk task logs"
pass "SYNC_DELETE=0 default safe; SYNC_DELETE=1 propagates deletes safely"

echo "=== 7. Strict sync rejects rc=24 (protects uninstall/pause); live sync tolerates rc=24 ==="
if PATH="${FAKE_BIN}:${PATH}" run_sync_env "${SYNC_BIN}" sync-strict >/dev/null 2>&1; then
  fail "sync-strict MUST fail on rsync rc=24"
fi
if ! PATH="${FAKE_BIN}:${PATH}" run_sync_env "${SYNC_BIN}" sync >/dev/null 2>&1; then
  fail "live sync should tolerate rsync rc=24"
fi
grep -q 'LAST_SYNC_RC=24' "${DESKTOP_BASE}/.brain-sync.state" || fail "desktop state should record LAST_SYNC_RC=24"
grep -q 'LAST_SYNC_RC=24' "${CLI_BASE}/.brain-sync.state" || fail "cli state should record LAST_SYNC_RC=24"
pass "sync-strict rejects rc=24; live sync tolerates rc=24 and records state"

echo "=== ALL ISOLATED TESTS PASSED ==="
