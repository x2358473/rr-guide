#!/usr/bin/env bash
set -euo pipefail

RR_DIR="$(cd "$(dirname "$0")/../files/initrd/opt/rr" && pwd)"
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

# 1. Standard case: r8168 selected + 10ec:8168 present
assert_eq "standard 8168" \
  "evbug,cdc_ether,r8169_lk" \
  "$(resolveRealtekModBlacklist "evbug,cdc_ether" "e1000e r8168 r8169_lk" "10ec:8168")"

# 2. Uppercase/mixed-case and other r8168-covered PCI IDs
assert_eq "8161 uppercase" \
  "evbug,r8169_lk" \
  "$(resolveRealtekModBlacklist "evbug" "r8168" "10EC:8161")"
assert_eq "2600 id" \
  "evbug,r8169_lk" \
  "$(resolveRealtekModBlacklist "evbug" "r8168" "10ec:2600")"
assert_eq "2502 id" \
  "evbug,r8169_lk" \
  "$(resolveRealtekModBlacklist "evbug" "r8168" "10ec:2502")"

# 3. Empty blacklist must not gain a leading comma
assert_eq "empty blacklist" \
  "r8169_lk" \
  "$(resolveRealtekModBlacklist "" "r8168" "10ec:8168")"

# 4. Already blacklisted (idempotent)
assert_eq "already blacklisted" \
  "evbug,r8169_lk,cdc_ether" \
  "$(resolveRealtekModBlacklist "evbug,r8169_lk,cdc_ether" "r8168" "10ec:8168")"

# 5. Token matching: r8169 alone must not suppress appending r8169_lk
assert_eq "exact token match for r8169" \
  "evbug,r8169,r8169_lk" \
  "$(resolveRealtekModBlacklist "evbug,r8169" "r8168" "10ec:8168")"

# 6. Host with both 10ec:8168 and 10ec:8169 appends r8169_lk only
assert_eq "8168 plus 8169" \
  "evbug,r8169_lk" \
  "$(resolveRealtekModBlacklist "evbug" "r8168" "10ec:8168 10ec:8169")"

# 7. Host with 10ec:8168 and r8169_lk-only NIC must stay unchanged
assert_eq "8168 plus 8136" \
  "evbug,cdc_ether" \
  "$(resolveRealtekModBlacklist "evbug,cdc_ether" "r8168" "10ec:8168 10ec:8136")"

# 8. r8168 not selected must stay unchanged
assert_eq "r8168 not selected" \
  "evbug,cdc_ether" \
  "$(resolveRealtekModBlacklist "evbug,cdc_ether" "r8169_lk e1000e" "10ec:8168")"

# 9. Non-Realtek NICs must stay unchanged
assert_eq "non-realtek nics" \
  "evbug,cdc_ether" \
  "$(resolveRealtekModBlacklist "evbug,cdc_ether" "r8168" "8086:1533 1af4:1000")"

# Verify platforms.yml disables SATA deep sleep inside the top-level &synoinfo block
SYNOINFO_BLOCK="$(awk '/^synoinfo: &synoinfo$/ { in_block=1; next } in_block && /^[^[:space:]]/ { exit } in_block { print }' "${RR_DIR}/platforms.yml")"
printf '%s\n' "${SYNOINFO_BLOCK}" | grep -qx '  sata_deep_sleep_en: "no"' \
  || fail "platforms.yml &synoinfo missing 'sata_deep_sleep_en: \"no\"'"
printf '%s\n' "${SYNOINFO_BLOCK}" | grep -qx '  satadeepsleeptimer: "0"' \
  || fail "platforms.yml &synoinfo missing 'satadeepsleeptimer: \"0\"'"

# Verify boot.sh calls resolveRealtekModBlacklist
grep -q 'resolveRealtekModBlacklist' "${RR_DIR}/boot.sh" \
  || fail "boot.sh does not invoke resolveRealtekModBlacklist"

echo "Realtek blacklist checks passed"
