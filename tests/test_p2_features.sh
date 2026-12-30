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

# Source modular update.sh without side effects
. "${RR_DIR}/include/update.sh"

# 1. resolveLatestGithubTag - GitHub REST API latest
(
  curl() {
    local URL=""
    for ARG in "$@"; do URL="${ARG}"; done
    if [[ "${URL}" == *"api.github.com/repos/x2358473/rr-guide/releases/latest" ]]; then
      printf '{"tag_name":"v26.9.1"}\n'
      return 0
    fi
    return 1
  }
  OUT="$(resolveLatestGithubTag "https://github.com/x2358473/rr-guide" "false" "")"
  assert_eq "REST API latest" "26.9.1" "${OUT}"
)

# 2. resolveLatestGithubTag - GitHub REST API prerelease
(
  curl() {
    local URL=""
    for ARG in "$@"; do URL="${ARG}"; done
    if [[ "${URL}" == *"api.github.com/repos/x2358473/rr-guide/releases?per_page=10" ]]; then
      printf '[{"tag_name":"v26.9.1"},{"tag_name":"v26.10.0-rc1"},{"tag_name":"v26.8.0"}]\n'
      return 0
    fi
    return 1
  }
  OUT="$(resolveLatestGithubTag "https://github.com/x2358473/rr-guide" "true" "")"
  assert_eq "REST API prerelease" "26.10.0-rc1" "${OUT}"
)

# 3. resolveLatestGithubTag - fallback to redirect when API fails
(
  curl() {
    local URL=""
    for ARG in "$@"; do URL="${ARG}"; done
    if [[ "${URL}" == *"api.github.com"* ]]; then
      return 1
    fi
    if [[ "${URL}" == "https://github.com/x2358473/rr-guide/releases/latest" ]]; then
      printf 'https://github.com/x2358473/rr-guide/releases/tag/v26.9.2\n'
      return 0
    fi
    return 1
  }
  OUT="$(resolveLatestGithubTag "https://github.com/x2358473/rr-guide" "false" "")"
  assert_eq "redirect fallback" "26.9.2" "${OUT}"
)

# 4. resolveLatestGithubTag - proxy skips direct API
(
  curl() {
    local URL=""
    for ARG in "$@"; do URL="${ARG}"; done
    if [[ "${URL}" == *"api.github.com"* ]]; then
      echo "UNEXPECTED_DIRECT_API"
      return 0
    fi
    if [[ "${URL}" == "https://ghproxy.example/https://github.com/x2358473/rr-guide/releases/latest" ]]; then
      printf 'https://github.com/x2358473/rr-guide/releases/tag/26.9.3\n'
      return 0
    fi
    return 1
  }
  OUT="$(resolveLatestGithubTag "https://github.com/x2358473/rr-guide" "false" "https://ghproxy.example")"
  assert_eq "proxy skips API" "26.9.3" "${OUT}"
)

# 5. menu.sh modularity assertions
grep -qF '. "${WORK_PATH}/include/dsmTools.sh"' "${RR_DIR}/menu.sh" || fail "menu.sh must source include/dsmTools.sh"
grep -qF '. "${WORK_PATH}/include/update.sh"' "${RR_DIR}/menu.sh" || fail "menu.sh must source include/update.sh"
if grep -qE '^function (updateRR|resetDSMPassword)\(' "${RR_DIR}/menu.sh"; then
  fail "menu.sh still contains extracted updateRR/resetDSMPassword definitions"
fi
grep -qE '^function resetDSMPassword\(' "${RR_DIR}/include/dsmTools.sh" || fail "dsmTools.sh missing resetDSMPassword"
grep -qE '^function updateRR\(' "${RR_DIR}/include/update.sh" || fail "update.sh missing updateRR"
grep -qF 'unzip -tq' "${RR_DIR}/include/update.sh" || fail "update.sh missing unzip -tq archive check"

# 6. CI offline catalog bundling and shellcheck gate
grep -qF 'cp -f docs/models.json docs/pats.json work/initrd_overlay/opt/rr/data/' "${ROOT_DIR}/.github/workflows/build.yml" \
  || fail "build.yml must bundle docs/models.json and docs/pats.json into overlay"
grep -qF 'shellcheck -S error' "${ROOT_DIR}/.github/workflows/build.yml" || fail "build.yml missing shellcheck gate"
grep -qF 'shellcheck -S error' "${ROOT_DIR}/.github/workflows/config-plan.yml" || fail "config-plan.yml missing shellcheck gate"
grep -qF 'tests/test_p2_features.sh' "${ROOT_DIR}/.github/workflows/build.yml" || fail "build.yml missing test_p2_features.sh"
grep -qF 'tests/test_p2_features.sh' "${ROOT_DIR}/.github/workflows/config-plan.yml" || fail "config-plan.yml missing test_p2_features.sh"

echo "P2 feature checks passed"
