#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RR_DIR="${ROOT_DIR}/files/initrd/opt/rr"
. "${RR_DIR}/include/modules.sh"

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

# 1. mergeModBlacklist unit tests (bash 3.2+ compatible)
assert_eq "empty merge" "" "$(mergeModBlacklist "" "")"
assert_eq "single list" "evbug,cdc_ether" "$(mergeModBlacklist "evbug,cdc_ether")"
assert_eq "trim and drop blanks" "evbug,cdc_ether" "$(mergeModBlacklist " evbug , , cdc_ether , ")"
assert_eq "dedupe preserving order" "evbug,r8169_lk,cdc_ether,mpt3sas" \
  "$(mergeModBlacklist "evbug,r8169_lk" "r8169_lk,cdc_ether,evbug" "mpt3sas,cdc_ether")"
assert_eq "exact token r8169 vs r8169_lk" "r8169,r8169_lk" \
  "$(mergeModBlacklist "r8169" "r8169_lk")"
assert_eq "combine auto and user blacklist" "evbug,cdc_ether,mpt3sas,r8169_lk,custom_mod" \
  "$(mergeModBlacklist "evbug,cdc_ether,mpt3sas,r8169_lk" "custom_mod,evbug")"

# 2. zimage-patch.sh custom kernel error handling (sandboxed fixture)
FIXTURE="$(mktemp -d)"
trap 'rm -rf "${FIXTURE}"' EXIT
mkdir -p "${FIXTURE}/opt/rr/include" "${FIXTURE}/mnt/p1" "${FIXTURE}/mnt/p2" "${FIXTURE}/mnt/p3/cks" "${FIXTURE}/tmp"
cp "${RR_DIR}/zimage-patch.sh" "${FIXTURE}/opt/rr/zimage-patch.sh"
cat >"${FIXTURE}/opt/rr/include/functions.sh" <<'EOF'
WORK_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORI_ZIMAGE_FILE="${FIXTURE_ROOT}/mnt/p2/zImage"
MOD_ZIMAGE_FILE="${FIXTURE_ROOT}/mnt/p3/zImage-dsm"
CKS_PATH="${FIXTURE_ROOT}/mnt/p3/cks"
TMP_PATH="${FIXTURE_ROOT}/tmp"
LOG_FILE="${FIXTURE_ROOT}/tmp/log.txt"
USER_CONFIG_FILE="${FIXTURE_ROOT}/mnt/p1/user-config.yml"
readConfigKey() {
  awk -F': ' -v k="$1" '$1 == k { print $2; exit }' "$2"
}
writeConfigKey() {
  printf '%s: %s\n' "$1" "$2" >>"${FIXTURE_ROOT}/tmp/writes.log"
}
EOF
touch "${FIXTURE}/mnt/p2/zImage"
cat >"${FIXTURE}/mnt/p1/user-config.yml" <<'EOF'
platform: geminilake
kernel: custom
kver: 4.4.302
kpre: 7.2
EOF

if FIXTURE_ROOT="${FIXTURE}" bash "${FIXTURE}/opt/rr/zimage-patch.sh" >/dev/null 2>&1; then
  fail "zimage-patch.sh must fail when custom bzImage is missing"
fi
[ ! -e "${FIXTURE}/mnt/p3/zImage-dsm" ] || fail "zimage-patch.sh left zImage-dsm when custom bzImage is missing"
[ ! -e "${FIXTURE}/tmp/writes.log" ] || fail "zimage-patch.sh updated zimage-hash on failure"

# Corrupt gzip custom bzImage
printf 'not-a-gzip' >"${FIXTURE}/mnt/p3/cks/bzImage-geminilake-7.2-4.4.302.gz"
if FIXTURE_ROOT="${FIXTURE}" bash "${FIXTURE}/opt/rr/zimage-patch.sh" >/dev/null 2>&1; then
  fail "zimage-patch.sh must fail on corrupt custom bzImage"
fi
[ ! -e "${FIXTURE}/mnt/p3/zImage-dsm" ] || fail "zimage-patch.sh left zImage-dsm on corrupt custom bzImage"
[ ! -e "${FIXTURE}/tmp/writes.log" ] || fail "zimage-patch.sh updated zimage-hash on corrupt custom bzImage"

# Empty valid gzip custom bzImage
printf '' | gzip -c >"${FIXTURE}/mnt/p3/cks/bzImage-geminilake-7.2-4.4.302.gz"
if FIXTURE_ROOT="${FIXTURE}" bash "${FIXTURE}/opt/rr/zimage-patch.sh" >/dev/null 2>&1; then
  fail "zimage-patch.sh must fail on empty custom bzImage payload"
fi
[ ! -e "${FIXTURE}/mnt/p3/zImage-dsm" ] || fail "zimage-patch.sh left 0-byte zImage-dsm"
[ ! -e "${FIXTURE}/tmp/writes.log" ] || fail "zimage-patch.sh updated zimage-hash on empty payload"

# Valid custom bzImage
printf 'kernel-bytes' | gzip -c >"${FIXTURE}/mnt/p3/cks/bzImage-geminilake-7.2-4.4.302.gz"
FIXTURE_ROOT="${FIXTURE}" bash "${FIXTURE}/opt/rr/zimage-patch.sh" >/dev/null 2>&1 \
  || fail "zimage-patch.sh failed on valid custom bzImage"
[ "$(cat "${FIXTURE}/mnt/p3/zImage-dsm")" = "kernel-bytes" ] || fail "unexpected custom bzImage content"

# 3. Targeted static assertions for P0 fixes
grep -q 'RR_REPO=' "${RR_DIR}/include/consts.sh" || fail "consts.sh missing RR_REPO"
grep -q '"\${WORK_PATH}/menu.sh" reconfiguringM' "${RR_DIR}/boot.sh" || fail "boot.sh still uses relative ./menu.sh"
grep -q '"\${WORK_PATH}/menu.sh" reconfiguringV' "${RR_DIR}/boot.sh" || fail "boot.sh still uses relative ./menu.sh"
grep -q 'mergeModBlacklist "\${CMDLINE\[\${KEY}\]}" "\${VALUE}"' "${RR_DIR}/boot.sh" || fail "boot.sh does not merge modprobe.blacklist"
grep -q 'grub-editenv "\${USER_GRUBENVFILE}" set dsm_cmdline="\${CMDLINE_DIRECT}" next_entry="direct"' "${RR_DIR}/boot.sh" || fail "boot.sh missing guarded grubenv write"
grep -q 'S41dhcpcd restart' "${RR_DIR}/boot.sh" || fail "boot.sh missing dhcpcd startup check"
grep -q 'sys_dmi="\${DMI:0:120}"' "${RR_DIR}/boot.sh" || fail "boot.sh missing DMI cap for rsysenv"

grep -qF 'export PRODUCTVER=\"${PRODUCTVER}\"' "${RR_DIR}/ramdisk-patch.sh" || fail "ramdisk-patch.sh missing PRODUCTVER export"
grep -qF 'export PRODUCTVERL=\"${PRODUCTVER}\"' "${RR_DIR}/ramdisk-patch.sh" || fail "ramdisk-patch.sh still uses undefined PRODUCTVERL"
grep -qF '[ -f "${RAMDISK_PATH}/linuxrc.syno.impl" ]' "${RR_DIR}/ramdisk-patch.sh" || fail "ramdisk-patch.sh missing guard for linuxrc.syno.impl"

# findDSMRoot fallback pattern matches sd*, sata*, nvme*, mmcblk*
for DEV in sda1 sata1p1 nvme0n1p1 mmcblk0p1; do
  printf '%s\n' "${DEV}" | grep -Eq '(sd[a-z]{1,2}1|sata[0-9]+p?1|nvme[0-9]+n[0-9]+p1|mmcblk[0-9]+p1)' \
    || fail "findDSMRoot pattern failed for ${DEV}"
done
grep -qF 'nvme[0-9]+n[0-9]+p1' "${RR_DIR}/include/functions.sh" || fail "functions.sh findDSMRoot missing nvme pattern"

# menu.sh P0 checks
PARSE_PAT_LINE="$(grep -nF 'setConfigFromDSM "${UNTAR_PAT_PATH}"' "${RR_DIR}/menu.sh" | head -n 1 | cut -d: -f1)"
COPY_PAT_LINE="$(grep -nF 'cp -f "${PAT_PATH}" "${PART3_PATH}/dl/${MODEL}-${PRODUCTVER}.pat"' "${RR_DIR}/menu.sh" | head -n 1 | cut -d: -f1)"
[ -n "${PARSE_PAT_LINE}" ] && [ -n "${COPY_PAT_LINE}" ] && [ "${PARSE_PAT_LINE}" -lt "${COPY_PAT_LINE}" ] \
  || fail "ParsePat must call setConfigFromDSM before copying PAT"

grep -qF 'once.d/resetDSMPassword.sh' "${RR_DIR}/include/dsmTools.sh" || fail "resetDSMPassword must write resetDSMPassword.sh"
grep -qF 's|list=.*$|list=|; s|type=.*$|type=none|' "${RR_DIR}/include/dsmTools.sh" || fail "resetDSMPassword sed regex not fixed"
grep -qF 'blockdev --getsize64 "${TODESK}"' "${RR_DIR}/menu.sh" || fail "cloneBootloaderDisk must use blockdev --getsize64"
if grep -qF 'opkg install failed' "${RR_DIR}/menu.sh" && grep 'opkg install failed' "${RR_DIR}/menu.sh" | grep -qF 'DTC_ERRLOG'; then
  fail "InstallDevTools still references DTC_ERRLOG"
fi
grep 'opkg install failed' "${RR_DIR}/menu.sh" | grep -qF 'LOG_FILE' || fail "InstallDevTools must reference LOG_FILE"
grep -qF 'RR_UPDATE_REPO=' "${RR_DIR}/include/update.sh" || fail "updateMenu must use configurable RR_UPDATE_REPO"
grep -qF 'rm -f ${PART3_PATH}/update*.zip ${TMP_PATH}/update*.zip' "${RR_DIR}/include/update.sh" || fail "updateMenu local upload cleanup not fixed"

# Check updateRR runs sha256sum before rm -f "${1}"
UPDATE_RR_BLOCK="$(awk '/^function updateRR\(\)/{f=1} /^function updateAddons\(\)/{f=0} f' "${RR_DIR}/include/update.sh")"
SHA_LINE="$(printf '%s\n' "${UPDATE_RR_BLOCK}" | grep -nF 'sha256sum --status -c sha256sum' | head -n 1 | cut -d: -f1)"
RM_LINE="$(printf '%s\n' "${UPDATE_RR_BLOCK}" | grep -nF 'rm -f "${1}"' | head -n 1 | cut -d: -f1)"
[ -n "${SHA_LINE}" ] && [ -n "${RM_LINE}" ] && [ "${SHA_LINE}" -lt "${RM_LINE}" ] \
  || fail "updateRR must validate sha256sum before deleting update archive"

# Check changePassword allows empty input
CHANGE_PW_BLOCK="$(awk '/^function changePassword\(\)/{f=1} /^function changePorts\(\)/{f=0} f' "${RR_DIR}/menu.sh")"
if printf '%s\n' "${CHANGE_PW_BLOCK}" | grep -qF '[ -z "${resp}" ] && return 1'; then
  fail "changePassword still rejects empty input"
fi

# Check reconfiguringV does not reference undefined BASEMODEL/BASEPRODUCTVER
RECONF_V_BLOCK="$(awk '/^function reconfiguringV\(\)/{f=1} /^function setConfigFromDSM\(\)/{f=0} f' "${RR_DIR}/menu.sh")"
if printf '%s\n' "${RECONF_V_BLOCK}" | grep -qE 'BASEMODEL|BASEPRODUCTVER'; then
  fail "reconfiguringV references undefined BASEMODEL/BASEPRODUCTVER"
fi

# Check CI hardening
if grep -Eq 'issuetitle\s*=\s*"""\$\{\{|issuebody\s*=\s*"""\$\{\{|shell=True' "${ROOT_DIR}/.github/workflows/issues.yml"; then
  fail "issues.yml still contains unsafe interpolation or shell=True"
fi
grep -qF 'work/initrd_overlay/opt/rr/include/consts.sh' "${ROOT_DIR}/.github/workflows/build.yml" \
  || fail "build.yml must sync RR_VERSION in overlay consts.sh"
grep -qF -- "-name '*.po'" "${ROOT_DIR}/.github/workflows/build.yml" \
  || fail "build.yml must strip .po/.pot files from overlay"

# Check scripts/pve.sh supports --repo and defaults to fork
grep -q '^REPO="https://github.com/x2358473/rr-guide"' "${ROOT_DIR}/scripts/pve.sh" \
  || fail "pve.sh default REPO should point to rr-guide"
grep -q -- '--repo' "${ROOT_DIR}/scripts/pve.sh" \
  || fail "pve.sh should support --repo flag"

# 4. Execution test for repackInitrd (must return 0 on success and reject unsupported format)
(
  sudo() { "$@"; }
  export TMPDIR="${FIXTURE}/repack-tmp"
  mkdir -p "${TMPDIR}" "${FIXTURE}/rd-src" "${FIXTURE}/rd-overlay/opt" "${FIXTURE}/rd-verify"
  printf 'orig\n' >"${FIXTURE}/rd-src/hello.txt"
  printf 'overlay-ok\n' >"${FIXTURE}/rd-overlay/opt/added.txt"
  (cd "${FIXTURE}/rd-src" && find . | cpio -o -H newc 2>/dev/null | gzip -c >"${FIXTURE}/test-initrd.gz")
  . "${ROOT_DIR}/scripts/func.sh" ""
  # macOS BSD cpio rejects -R root:root without root privileges; test repackInitrd with a cpio shim that drops -R root:root
  if ! cpio --version 2>/dev/null | grep -qi 'GNU cpio'; then
    cpio() {
      local ARGS=() SKIP=0 A
      for A in "$@"; do
        if [ "${SKIP}" -eq 1 ]; then SKIP=0; continue; fi
        if [ "${A}" = "-R" ]; then SKIP=1; continue; fi
        ARGS+=("${A}")
      done
      command cpio "${ARGS[@]}"
    }
  fi
  repackInitrd "${FIXTURE}/test-initrd.gz" "${FIXTURE}/rd-overlay" \
    || fail "repackInitrd returned non-zero on valid gzip cpio initrd"
  [ -s "${FIXTURE}/test-initrd.gz" ] || fail "repackInitrd produced empty output"
  (cd "${FIXTURE}/rd-verify" && gzip -dc "${FIXTURE}/test-initrd.gz" | cpio -idm >/dev/null 2>&1)
  [ "$(cat "${FIXTURE}/rd-verify/opt/added.txt")" = "overlay-ok" ] \
    || fail "repackInitrd did not apply overlay file"
  [ -z "$(find "${TMPDIR}" -mindepth 1 -print)" ] || fail "repackInitrd leaked temp files"

  printf 'plain-text-not-initrd\n' >"${FIXTURE}/bad-initrd"
  if repackInitrd "${FIXTURE}/bad-initrd" "${FIXTURE}/rd-overlay" >/dev/null 2>&1; then
    fail "repackInitrd must fail on unsupported format"
  fi
  [ -z "$(find "${TMPDIR}" -mindepth 1 -print)" ] || fail "repackInitrd leaked temp files on error"
)

echo "P0 regression checks passed"
