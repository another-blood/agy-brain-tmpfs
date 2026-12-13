#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_BIN="${SCRIPT_DIR}/agy-brain-tmpfs-sync"
INSTALL_BIN="${SCRIPT_DIR}/install.sh"

TMP_ROOT="$(mktemp -d /tmp/agy-brain-tmpfs-test.XXXXXX)"
cleanup() {
  # Restore permissions on any read-only test dir before removal
  chmod -R u+w "${TMP_ROOT}" 2>/dev/null || true
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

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
  AGY_TEST_FSTYPE_OVERRIDE="${TEST_FSTYPE:-tmpfs}" \
  AGY_LOCK_TIMEOUT="${TEST_LOCK_TIMEOUT:-5}" \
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
if TEST_FSTYPE="btrfs" run_sync_env "${SYNC_BIN}" load >/dev/null 2>&1; then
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

echo "=== 4. Sentinel write failure must fail load (even under || subshell) ==="
RO_HOME="${TMP_ROOT}/ro-home"
RO_BASE="${RO_HOME}/.gemini/antigravity"
mkdir -p "${RO_BASE}/brain" "${RO_BASE}/brain.disk"
# Make both brain.disk and brain read-only so rsync -a preserves 0500 and sentinel write fails
chmod 0500 "${RO_BASE}/brain" "${RO_BASE}/brain.disk"
if AGY_TARGET_USER="$(id -un)" AGY_TARGET_HOME="${RO_HOME}" AGY_TARGETS="desktop" \
   AGY_CONFIG_FILE="${TMP_ROOT}/no-config" AGY_TEST_FSTYPE_OVERRIDE="tmpfs" \
   "${SYNC_BIN}" load >/dev/null 2>&1; then
  chmod 0700 "${RO_BASE}/brain" "${RO_BASE}/brain.disk"
  fail "load MUST fail when sentinel cannot be written"
fi
chmod 0700 "${RO_BASE}/brain" "${RO_BASE}/brain.disk"
[[ ! -f "${RO_BASE}/brain/.agy_tmpfs_loaded" ]] || fail "sentinel must not exist"
pass "Sentinel creation failure returns non-zero and aborts load"

echo "=== 5. Normal multi-target load + old & new session task log exclusion ==="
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

echo "=== 6. Lock timeout MUST abort sync-strict without writing to disk ==="
echo "must-not-sync-while-locked" > "${DESKTOP_RAM}/conv-new/locked-write.md"
# Hold an exclusive flock on desktop's lockfile in a background subshell
(
  exec 8>"${DESKTOP_BASE}/.brain-sync.lock"
  flock -x 8
  sleep 3
) &
LOCK_HOLDER_PID=$!
sleep 0.2

if TEST_TARGETS="desktop" TEST_LOCK_TIMEOUT=1 run_sync_env "${SYNC_BIN}" sync-strict >/dev/null 2>&1; then
  wait "${LOCK_HOLDER_PID}" || true
  fail "sync-strict MUST fail when flock times out"
fi
wait "${LOCK_HOLDER_PID}" || true
[[ ! -e "${DESKTOP_DISK}/conv-new/locked-write.md" ]] || fail "disk MUST NOT be written when lock acquisition failed!"
rm -f "${DESKTOP_RAM}/conv-new/locked-write.md"
pass "flock timeout aborts sync-strict cleanly without writing to disk"

echo "=== 7. Same-second equal-size overwrite detection (--modify-window=-1) ==="
printf 'AAAA' > "${DESKTOP_RAM}/conv-new/same.txt"
run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ "$(cat "${DESKTOP_DISK}/conv-new/same.txt")" == "AAAA" ]] || fail "initial sync failed"
printf 'BBBB' > "${DESKTOP_RAM}/conv-new/same.txt"
run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ "$(cat "${DESKTOP_DISK}/conv-new/same.txt")" == "BBBB" ]] || fail "same-second equal-size overwrite was skipped!"
pass "Same-second equal-size overwrite synced accurately"

echo "=== 8. Default SYNC_DELETE=0 vs opt-in SYNC_DELETE=1 ==="
rm -f "${DESKTOP_RAM}/conv-new/plan.md"
run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ -f "${DESKTOP_DISK}/conv-new/plan.md" ]] || fail "SYNC_DELETE=0 must NOT delete disk files"
AGY_SYNC_DELETE=1 run_sync_env "${SYNC_BIN}" sync >/dev/null
[[ ! -e "${DESKTOP_DISK}/conv-new/plan.md" ]] || fail "SYNC_DELETE=1 should propagate deletion"
[[ -f "${DESKTOP_DISK}/conv-old/.system_generated/tasks/task-1.log" ]] || fail "SYNC_DELETE=1 must keep excluded disk task logs"
pass "SYNC_DELETE=0 default safe; SYNC_DELETE=1 propagates deletes safely"

echo "=== 9. Strict sync rejects rc=24; live sync tolerates rc=24 ==="
if PATH="${FAKE_BIN}:${PATH}" run_sync_env "${SYNC_BIN}" sync-strict >/dev/null 2>&1; then
  fail "sync-strict MUST fail on rsync rc=24"
fi
if ! PATH="${FAKE_BIN}:${PATH}" run_sync_env "${SYNC_BIN}" sync >/dev/null 2>&1; then
  fail "live sync should tolerate rsync rc=24"
fi
grep -q 'LAST_SYNC_RC=24' "${DESKTOP_BASE}/.brain-sync.state" || fail "desktop state should record LAST_SYNC_RC=24"
grep -q 'LAST_SYNC_RC=24' "${CLI_BASE}/.brain-sync.state" || fail "cli state should record LAST_SYNC_RC=24"
pass "sync-strict rejects rc=24; live sync tolerates rc=24 and records state"

echo "=== 10. Dual-target partial failure (desktop mounted, cli not mounted) ==="
echo "desktop-partial-ok" > "${DESKTOP_RAM}/conv-new/partial.md"
if TEST_FSTYPE="desktop:tmpfs,cli:btrfs" run_sync_env "${SYNC_BIN}" sync-strict >/dev/null 2>&1; then
  fail "sync-strict MUST return non-zero when one target fails"
fi
[[ -f "${DESKTOP_DISK}/conv-new/partial.md" ]] || fail "healthy target should still have synced"
grep -q 'CONSECUTIVE_FAILURES=1' "${CLI_BASE}/.brain-sync.state" || fail "failed cli target should increment failure counter"
pass "Dual-target partial failure returns non-zero and records failure counter"

echo "=== 11. Zero capacity rejection (resize & install.sh) ==="
for bad in 0 0G 0M 0K 00G; do
  if "${SYNC_BIN}" resize "${bad}" >/dev/null 2>&1; then
    fail "resize must reject zero size '${bad}'"
  fi
  if "${INSTALL_BIN}" --validate-only --size "${bad}" >/dev/null 2>&1; then
    fail "install.sh must reject zero --size '${bad}'"
  fi
  if "${INSTALL_BIN}" --validate-only --cli-size "${bad}" >/dev/null 2>&1; then
    fail "install.sh must reject zero --cli-size '${bad}'"
  fi
done
pass "Zero capacities (0, 0G, 0M, 0K, 00G) rejected by resize and install.sh"

echo "=== 12. Reinstall target shrinkage guard & capacity pre-check ==="
FAKE_CFG="${TMP_ROOT}/agy-brain-tmpfs.conf"
cat > "${FAKE_CFG}" <<EOF
TARGET_USER=$(id -un)
TARGET_HOME=${FAKE_HOME}
TARGETS="desktop cli"
SYNC_DELETE=0
EOF

# Attempting to shrink from "desktop cli" to "desktop" must fail!
if AGY_CONFIG_FILE="${FAKE_CFG}" AGY_TARGET_HOME="${FAKE_HOME}" AGY_TEST_FSTYPE_OVERRIDE="tmpfs" \
   "${INSTALL_BIN}" --validate-only --target desktop >/dev/null 2>&1; then
  fail "install.sh MUST refuse shrinking active targets from 'desktop cli' to 'desktop'"
fi

# Keeping "both" with sufficient size must pass validation!
AGY_CONFIG_FILE="${FAKE_CFG}" AGY_TARGET_HOME="${FAKE_HOME}" AGY_TEST_FSTYPE_OVERRIDE="tmpfs" \
  "${INSTALL_BIN}" --validate-only --target both --size 1G --cli-size 1G >/dev/null

# Setting capacity smaller than required headroom (256 MiB) must fail!
if AGY_CONFIG_FILE="${FAKE_CFG}" AGY_TARGET_HOME="${FAKE_HOME}" AGY_TEST_FSTYPE_OVERRIDE="tmpfs" \
   "${INSTALL_BIN}" --validate-only --target both --size 10M --cli-size 1G >/dev/null 2>&1; then
  fail "install.sh MUST reject insufficient tmpfs size"
fi
pass "Target shrinkage guard and capacity headroom pre-check verified"

echo "=== 13. Non-empty tmpfs without sentinel MUST block load and preserve unsynced RAM data ==="
echo "saved" > "${DESKTOP_DISK}/conv-new/unsynced.txt"
echo "recent work" > "${DESKTOP_RAM}/conv-new/unsynced.txt"
rm -f "${DESKTOP_RAM}/.agy_tmpfs_loaded"

if TEST_TARGETS="desktop" run_sync_env "${SYNC_BIN}" load >/dev/null 2>&1; then
  fail "load MUST fail when mounted tmpfs is non-empty without sentinel!"
fi
[[ "$(cat "${DESKTOP_RAM}/conv-new/unsynced.txt")" == "recent work" ]] || fail "unsynced RAM data was overwritten by stale disk copy!"
[[ ! -f "${DESKTOP_RAM}/.agy_tmpfs_loaded" ]] || fail "sentinel must NOT be created when load is blocked"
# Restore sentinel for next test
date -Is > "${DESKTOP_RAM}/.agy_tmpfs_loaded"
pass "Non-empty tmpfs without sentinel blocks load and preserves unsynced RAM data"

echo "=== 14. Expanding desktop -> both loads new empty CLI target without touching desktop ==="
rm -rf "${CLI_RAM:?}/"* "${CLI_RAM}/.agy_tmpfs_loaded"
echo "cli-history-data" > "${CLI_DISK}/cli-old/history.md"
TEST_TARGETS="desktop cli" run_sync_env "${SYNC_BIN}" load >/dev/null
[[ -f "${CLI_RAM}/.agy_tmpfs_loaded" ]] || fail "expanded cli target must have sentinel after load"
[[ "$(cat "${CLI_RAM}/cli-old/history.md")" == "cli-history-data" ]] || fail "expanded cli history must be loaded"
[[ "$(cat "${DESKTOP_RAM}/conv-new/unsynced.txt")" == "recent work" ]] || fail "existing desktop RAM data must remain untouched"
pass "Target expansion loads newly added CLI target cleanly without overwriting desktop"

echo "=== 15. Capacity check accurately excludes */.system_generated/tasks ==="
CAP_HOME="${TMP_ROOT}/cap-home"
CAP_BRAIN="${CAP_HOME}/.gemini/antigravity/brain"
mkdir -p "${CAP_BRAIN}/conv-big/.system_generated/tasks"
# Create a 50 MiB task log (excluded) and tiny non-task data (<1 KiB)
truncate -s 50M "${CAP_BRAIN}/conv-big/.system_generated/tasks/huge.log"
echo "small" > "${CAP_BRAIN}/conv-big/note.md"
# With 256 MiB headroom, 300M should PASS if the 50M task log is excluded, and FAIL if included (306M > 300M)
# Make task log 60M so 60M + 256M = 316M > 300M if wrongly counted!
truncate -s 60M "${CAP_BRAIN}/conv-big/.system_generated/tasks/huge.log"
AGY_CONFIG_FILE="${TMP_ROOT}/no-config" AGY_TARGET_HOME="${CAP_HOME}" \
  "${INSTALL_BIN}" --validate-only --target desktop --size 300M >/dev/null
pass "Capacity check accurately excludes */.system_generated/tasks"

echo "=== 16. Unreadable RAM directory MUST NOT be misclassified as empty ==="
UNREAD_HOME="${TMP_ROOT}/unread-home"
UNREAD_BASE="${UNREAD_HOME}/.gemini/antigravity"
mkdir -p "${UNREAD_BASE}/brain" "${UNREAD_BASE}/brain.disk"
echo "saved" > "${UNREAD_BASE}/brain.disk/file.txt"
echo "recent work" > "${UNREAD_BASE}/brain/file.txt"
chmod 0000 "${UNREAD_BASE}/brain"
if AGY_TARGET_USER="$(id -un)" AGY_TARGET_HOME="${UNREAD_HOME}" AGY_TARGETS="desktop" \
   AGY_CONFIG_FILE="${TMP_ROOT}/no-config" AGY_TEST_FSTYPE_OVERRIDE="tmpfs" \
   "${SYNC_BIN}" load >/dev/null 2>&1; then
  chmod 0700 "${UNREAD_BASE}/brain"
  fail "load MUST fail when RAM dir is unreadable (find returns non-zero)"
fi
chmod 0700 "${UNREAD_BASE}/brain"
[[ "$(cat "${UNREAD_BASE}/brain/file.txt")" == "recent work" ]] || fail "unreadable RAM dir content was overwritten!"
pass "Unreadable RAM dir is not misclassified as empty and preserves data"

echo "=== ALL 16 ISOLATED TESTS PASSED ==="
