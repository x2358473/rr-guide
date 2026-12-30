#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RR_DIR="${ROOT_DIR}/files/initrd/opt/rr"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local NAME="$1"
  local EXPECTED="$2"
  local ACTUAL="$3"
  if [ "${ACTUAL}" != "${EXPECTED}" ]; then
    fail "${NAME}: expected '${EXPECTED}', got '${ACTUAL}'"
  fi
}

# Source modules.sh and functions.sh in a safe way (functions.sh pulls consts/configFile/i18n/addons/modules)
WORK_PATH="${RR_DIR}"
. "${RR_DIR}/include/modules.sh"

# 1. moduleInList exact matching
moduleInList "r8168" "e1000e r8168 igc" || fail "moduleInList failed exact match"
if moduleInList "r8168" "e1000e r8168_extra"; then fail "moduleInList falsely matched prefix"; fi
if moduleInList "foo.bar" "fooxbar"; then fail "moduleInList treated dot as regex wildcard"; fi
moduleInList "update/i915" "drm update/i915" || fail "moduleInList failed update/ path match"
if moduleInList "i915" "drm update/i915"; then fail "moduleInList falsely matched scoped module"; fi

# 2. filterPreservedModules
assert_eq "empty old falls back to full new" \
  $'a\nb\nc' \
  "$(filterPreservedModules "" "c a b")"
assert_eq "subset old preserves deselections" \
  $'a\nc' \
  "$(filterPreservedModules $'a\nc\nremoved' $'a\nb\nc')"
assert_eq "disjoint old falls back to full new" \
  $'x\ny' \
  "$(filterPreservedModules "old1 old2" "y x")"

# 3. resolveModuleDepsFromDir with fake modinfo (transitive, update/, hyphen/underscore, cycle)
FIXTURE="$(mktemp -d)"
trap 'rm -rf "${FIXTURE}"' EXIT
mkdir -p "${FIXTURE}/mods/update" "${FIXTURE}/bin"
touch "${FIXTURE}/mods/alpha.ko" \
      "${FIXTURE}/mods/update/beta_mod.ko" \
      "${FIXTURE}/mods/gamma.ko" \
      "${FIXTURE}/mods/cyc_a.ko" \
      "${FIXTURE}/mods/cyc_b.ko"

cat >"${FIXTURE}/bin/modinfo" <<'EOF'
#!/usr/bin/env bash
TARGET="$3"
case "${TARGET}" in
  */alpha.ko) echo "beta-mod,gamma" ;;
  */update/beta_mod.ko) echo "gamma" ;;
  */gamma.ko) echo "" ;;
  */cyc_a.ko) echo "cyc_b" ;;
  */cyc_b.ko) echo "cyc_a" ;;
esac
EOF
chmod +x "${FIXTURE}/bin/modinfo"

DEPS_OUT="$(PATH="${FIXTURE}/bin:${PATH}" resolveModuleDepsFromDir "${FIXTURE}/mods" alpha)"
assert_eq "transitive deps across update/ and hyphen alias" \
  $'alpha\nbeta-mod\ngamma' \
  "${DEPS_OUT}"

CYC_OUT="$(PATH="${FIXTURE}/bin:${PATH}" resolveModuleDepsFromDir "${FIXTURE}/mods" cyc_a)"
assert_eq "cycle terminates cleanly" \
  $'cyc_a\ncyc_b' \
  "${CYC_OUT}"

# Load functions.sh helpers (stubbing i18n if needed)
CHROOT_PATH="${FIXTURE}"
mkdir -p "${FIXTURE}/mnt/p1" "${FIXTURE}/mnt/p2" "${FIXTURE}/mnt/p3" "${FIXTURE}/tmp"
. "${RR_DIR}/include/functions.sh"

# 4. sanitizeUserConfig
cat >"${FIXTURE}/raw-config.yml" <<'YAML'
model: SA6400
platform: epyc7002
sn: "2270W1RABCDEF"
mac1: "001132AABBCC"
mac2: "001132AABBCD"
webhookurl: "https://hook.example.com/secret?token=xyz"
global_proxy: "http://alice:s3cr3t@10.0.0.1:7890/"
github_proxy: "https://user:pass@proxy.example.com/"
nested_note: "http://bob:pw123@internal.local/test"
YAML
sanitizeUserConfig "${FIXTURE}/raw-config.yml" "${FIXTURE}/sanitized.yml"
grep -qF 'model: SA6400' "${FIXTURE}/sanitized.yml" || fail "sanitizeUserConfig dropped model"
grep -qF 'platform: epyc7002' "${FIXTURE}/sanitized.yml" || fail "sanitizeUserConfig dropped platform"
for SECRET in 2270W1RABCDEF 001132AABBCC 001132AABBCD secret token=xyz s3cr3t alice proxy.example.com pw123 bob; do
  if grep -qF "${SECRET}" "${FIXTURE}/sanitized.yml"; then
    fail "sanitizeUserConfig leaked secret: ${SECRET}"
  fi
done
grep -qF 'nested_note: "http://***:***@internal.local/test"' "${FIXTURE}/sanitized.yml" \
  || fail "sanitizeUserConfig failed to redact inline URL credentials"

# 5. detectPreflightWarnings
W_VMD="$(detectPreflightWarnings "5.10.55" "true" "false" "0" "00:0e.0 RAID bus controller [0104]: Intel Corporation Volume Management Device NVMe RAID Controller [8086:9a0b]" "" "" "1" "0" "0" "20" "500")"
printf '%s\n' "${W_VMD}" | grep -qF "Intel VMD" || fail "missing Intel VMD warning"

W_DT_NVME="$(detectPreflightWarnings "5.10.55" "true" "false" "0" "" "" "" "0" "1" "0" "20" "500")"
if printf '%s\n' "${W_DT_NVME}" | grep -qF "SATA"; then
  fail "DT model with NVMe should not warn about missing SATA disk"
fi

W_EMMC="$(detectPreflightWarnings "4.4.302" "false" "true" "0" "" "" "" "0" "0" "0" "20" "500")"
printf '%s\n' "${W_EMMC}" | grep -qF "eMMC" || fail "missing eMMC warning"

W_NIC="$(detectPreflightWarnings "5.10.55" "true" "false" "0" "" "10ec:8125 10ec:8126 8086:125c" "e1000e" "1" "0" "0" "20" "500")"
printf '%s\n' "${W_NIC}" | grep -qF "r8125" || fail "missing r8125 warning"
printf '%s\n' "${W_NIC}" | grep -qF "r8126" || fail "missing r8126 warning"
printf '%s\n' "${W_NIC}" | grep -qF "igc" || fail "missing igc warning"

W_SPACE="$(detectPreflightWarnings "5.10.55" "true" "false" "0" "" "" "" "1" "0" "0" "2" "64")"
printf '%s\n' "${W_SPACE}" | grep -qF "loader partition p1" || fail "missing p1 low-space warning"
printf '%s\n' "${W_SPACE}" | grep -qF "loader partition p3" || fail "missing p3 low-space warning"

# 6. backupBootImages & restoreBootImages
printf 'zimg-v1' >"${MOD_ZIMAGE_FILE}"
printf 'rdgz-v1' >"${MOD_RDGZ_FILE}"
printf 'model: SA6400\n' >"${USER_CONFIG_FILE}"

# Low space skips backup quietly
df() { printf 'Filesystem 1M-blocks Used Available Capacity Mounted on\n/dev/loop 100 50 50 50%% /mnt/p3\n'; }
backupBootImages
unset -f df
[ ! -e "${MOD_ZIMAGE_FILE}.bak" ] || fail "backupBootImages should skip when free space < 256MB"

# Sufficient space creates backup
df() { printf 'Filesystem 1M-blocks Used Available Capacity Mounted on\n/dev/loop 2048 500 1024 30%% /mnt/p3\n'; }
backupBootImages
unset -f df
[ "$(cat "${MOD_ZIMAGE_FILE}.bak")" = "zimg-v1" ] || fail "backupBootImages did not back up zImage"
[ "$(cat "${MOD_RDGZ_FILE}.bak")" = "rdgz-v1" ] || fail "backupBootImages did not back up ramdisk"
[ "$(cat "${USER_CONFIG_FILE}.bak")" = "model: SA6400" ] || fail "backupBootImages did not back up user-config.yml"

# Simulate broken rebuild and restore
printf 'zimg-bad' >"${MOD_ZIMAGE_FILE}"
printf 'rdgz-bad' >"${MOD_RDGZ_FILE}"
printf 'model: BROKEN\n' >"${USER_CONFIG_FILE}"
touch "${PART1_PATH}/.build" "${PART1_PATH}/.upgraded"
restoreBootImages || fail "restoreBootImages failed"
[ "$(cat "${MOD_ZIMAGE_FILE}")" = "zimg-v1" ] || fail "restoreBootImages did not restore zImage"
[ "$(cat "${MOD_RDGZ_FILE}")" = "rdgz-v1" ] || fail "restoreBootImages did not restore ramdisk"
[ "$(cat "${USER_CONFIG_FILE}")" = "model: SA6400" ] || fail "restoreBootImages did not restore user-config.yml"
[ ! -e "${PART1_PATH}/.build" ] && [ ! -e "${PART1_PATH}/.upgraded" ] || fail "restoreBootImages left .build/.upgraded"

# 7. writeBootSummaryLog rotation, redaction, low-space skip
writeBootSummaryLog "${FIXTURE}/logs" "2" "SHOULD_SKIP"
[ ! -e "${FIXTURE}/logs/last-boot.log" ] || fail "writeBootSummaryLog should skip on low p1 space"
writeBootSummaryLog "${FIXTURE}/logs" "20" "BOOT1 wpa.psk=supersecret ok"
writeBootSummaryLog "${FIXTURE}/logs" "20" "BOOT2 wpa.psk=anothersecret ok"
grep -qF "BOOT2" "${FIXTURE}/logs/last-boot.log" || fail "latest summary missing BOOT2"
grep -qF "BOOT1" "${FIXTURE}/logs/last-boot.prev.log" || fail "rotated prev summary missing BOOT1"
if grep -qF "supersecret" "${FIXTURE}/logs/last-boot.prev.log" || grep -qF "anothersecret" "${FIXTURE}/logs/last-boot.log"; then
  fail "writeBootSummaryLog leaked wpa.psk"
fi

# 8. Wiring checks in grub.cfg, boot.sh, and menu.sh
grep -qF "rr_rollback" "${ROOT_DIR}/files/mnt/p1/boot/grub/grub.cfg" || fail "grub.cfg missing rr_rollback entry"
grep -qF "Boot DSM (Previous)" "${ROOT_DIR}/files/mnt/p1/boot/grub/grub.cfg" || fail "grub.cfg missing rollback label"
grep -qF "detectPreflightWarnings" "${RR_DIR}/boot.sh" || fail "boot.sh missing detectPreflightWarnings"
grep -qF "writeBootSummaryLog" "${RR_DIR}/boot.sh" || fail "boot.sh missing writeBootSummaryLog"
grep -qF "backupBootImages" "${RR_DIR}/boot.sh" || fail "boot.sh missing backupBootImages"
grep -qF "ROLLBACK_MODE" "${RR_DIR}/boot.sh" || fail "boot.sh missing ROLLBACK_MODE handling"
grep -qF "sanitizeUserConfig" "${RR_DIR}/menu.sh" || fail "menu.sh missing sanitizeUserConfig"
grep -qF "filterPreservedModules" "${RR_DIR}/menu.sh" || fail "menu.sh missing filterPreservedModules"
grep -qF "restoreBootImages" "${RR_DIR}/menu.sh" || fail "menu.sh missing restoreBootImages"

echo "P1 feature checks passed"
