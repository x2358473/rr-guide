#!/usr/bin/env bash
#
# Copyright (C) 2022 Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

###############################################################################
# Resolve latest release tag from GitHub (REST API primary, redirect/HTML fallback).
# 1 - repo url (e.g. https://github.com/owner/repo)
# 2 - prerelease flag (true|false)
# 3 - optional github proxy prefix
function resolveLatestGithubTag() {
  local REPO_URL="${1:-}"
  local PRERELEASE_FLAG="${2:-false}"
  local PROXY="${3:-}"
  local CLEAN_REPO OWNER_REPO TAG=""

  CLEAN_REPO="${REPO_URL%/}"
  [ -n "${PROXY}" ] && [ "${PROXY: -1}" != "/" ] && PROXY="${PROXY}/"

  OWNER_REPO="$(printf '%s\n' "${CLEAN_REPO}" | sed -nE 's|^https?://github\.com/([^/]+/[^/]+)$|\1|p')"

  # Direct access: prefer GitHub REST API over HTML scraping
  if [ -z "${PROXY}" ] && [ -n "${OWNER_REPO}" ] && command -v jq >/dev/null 2>&1; then
    if [ "${PRERELEASE_FLAG}" = "true" ]; then
      TAG="$(curl -skL --connect-timeout 10 -H "Accept: application/vnd.github+json" "https://api.github.com/repos/${OWNER_REPO}/releases?per_page=10" 2>/dev/null | jq -r 'if type=="array" then .[].tag_name else empty end' 2>/dev/null | sort -rV | head -1 | sed 's/^[vV]//')"
    else
      TAG="$(curl -skL --connect-timeout 10 -H "Accept: application/vnd.github+json" "https://api.github.com/repos/${OWNER_REPO}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^[vV]//')"
    fi
    case "${TAG}" in
      "" | null | latest) TAG="" ;;
    esac
  fi

  # Fallback for proxy usage or GitHub API rate limiting
  if [ -z "${TAG}" ]; then
    if [ "${PRERELEASE_FLAG}" = "true" ]; then
      TAG="$(curl -skL --connect-timeout 10 "${PROXY}${CLEAN_REPO}/tags" 2>/dev/null | grep "/refs/tags/.*\.zip" | sed -E 's/.*\/refs\/tags\/(.*)\.zip.*$/\1/' | sort -rV | head -1 | sed 's/^[vV]//')"
    else
      TAG="$(curl -skL --connect-timeout 10 -w "%{url_effective}" -o /dev/null "${PROXY}${CLEAN_REPO}/releases/latest" 2>/dev/null | awk -F'/' '{print $NF}' | sed 's/^[vV]//')"
    fi
    case "${TAG}" in
      "" | null | latest) TAG="" ;;
    esac
  fi

  printf '%s\n' "${TAG}"
}

###############################################################################
# 1 - ext name
# 2 - current version
# 3 - repo url
# 4 - attachment name
function downloadExts() {
  PROXY="$(readConfigKey "github_proxy" "${USER_CONFIG_FILE}")"
  [ -n "${PROXY}" ] && [ ! "${PROXY: -1}" = "/" ] && PROXY="${PROXY}/"
  T="$(printf "$(TEXT "Update %s")" "${1}")"
  MSG="$(TEXT "Checking last version ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0
  for I in "api.github.com" "github.com" "release-assets.githubusercontent.com"; do _resolve_and_set_hosts "${I}" >/dev/null 2>&1; done
  TAG="$(resolveLatestGithubTag "${3}" "${PRERELEASE}" "${PROXY}")"
  if [ "${TAG:-latest}" = "latest" ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error checking new version.")" "$(TEXT "Error")" "Tag is ${TAG}")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  if [ "${2}" = "${TAG}" ]; then
    MSG="$(TEXT "No new version.\n")"
    MSG+="$(printf "$(TEXT "Actual version is %s.\nForce update?")" "${2}")"
    DIALOG --ret 0 --title "${T}" \
      --yesno "${MSG}" 0 0
    [ $? -ne 0 ] && return 1
  else
    MSG=""
    MSG+="$(printf "$(TEXT "Latest: %s\n")" "${TAG}")"
    MSG+="\n"
    MSG+="$(curl -skL --connect-timeout 10 "${PROXY}${3}/releases/tag/${TAG}" 2>/dev/null | pup 'div[data-test-selector="body-content"]' 2>/dev/null | html2text --ignore-links --ignore-images 2>/dev/null || true)"
    MSG+="\n"
    MSG+="$(TEXT "Do you want to update?")"
    DIALOG --ret 0 --title "${T}" \
      --yesno "$(echo -e "${MSG}")" 0 0
    [ $? -ne 0 ] && return 1
  fi
  function __download() {
    rm -f ${TMP_PATH}/${4}*.zip
    touch "${TMP_PATH}/${4}-${TAG}.zip.downloading"
    STATUS=$(curl -kL --connect-timeout 10 -w "%{http_code}" "${PROXY}${3}/releases/download/${TAG}/${4}-${TAG}.zip" -o "${TMP_PATH}/${4}-${TAG}.zip")
    RET=$?
    rm -f "${TMP_PATH}/${4}-${TAG}.zip.downloading"
    if [ ${RET} -ne 0 ] || [ ${STATUS:-0} -ne 200 ]; then
      rm -f "${TMP_PATH}/${4}-${TAG}.zip"
      MSG="$(printf "%s\n%s: %d:%d\n%s\n" "$(TEXT "Error downloading new version.")" "$(TEXT "Error")" "${RET}" "${STATUS}" "$(TEXT "(Please via https://curl.se/libcurl/c/libcurl-errors.html check error description.)")")"
      echo -e "${MSG}" >"${LOG_FILE}"
      return 1
    fi
    if command -v unzip >/dev/null 2>&1 && ! unzip -tq "${TMP_PATH}/${4}-${TAG}.zip" >/dev/null 2>&1; then
      rm -f "${TMP_PATH}/${4}-${TAG}.zip"
      echo -e "$(TEXT "Downloaded archive is corrupted or invalid (possible proxy/HTML error).")" >"${LOG_FILE}"
      return 1
    fi
    return 0
  }
  rm -f "${LOG_FILE}"

  __download "$@" 2>&1 | DIALOG --title "${T}" \
    --progressbox "$(TEXT "Downloading ...")" 20 100

  if [ -f "${LOG_FILE}" ]; then
    DIALOG --title "${T}" \
      --msgbox "$(cat "${LOG_FILE}")" 0 0
    return 1
  fi
  return 0
}

###############################################################################
# 1 - update file
function updateRR() {
  [ -f "${1}" ] || return 1
  T="$(printf "$(TEXT "Update %s")" "$(TEXT "RR")")"
  MSG="$(TEXT "Extracting update file ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0

  rm -rf "${TMP_PATH}/update"
  mkdir -p "${TMP_PATH}/update"
  unzip -oq "${1}" -d "${TMP_PATH}/update" >"${LOG_FILE}" 2>&1
  if [ $? -ne 0 ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error extracting update file.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}")")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi
  # Check checksums (keep archive until all checks and space checks succeed)
  (cd "${TMP_PATH}/update" && sha256sum --status -c sha256sum)
  if [ $? -ne 0 ]; then
    MSG="$(TEXT "Checksum do not match!")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi
  # Check conditions
  if [ -f "${TMP_PATH}/update/update-check.sh" ]; then
    chmod +x "${TMP_PATH}/update/update-check.sh"
    bash "${TMP_PATH}/update/update-check.sh"
    if [ $? -ne 0 ]; then
      MSG="$(TEXT "The current version does not support upgrading to the latest update.zip. Please remake the bootloader disk!")"
      DIALOG --title "${T}" \
        --msgbox "${MSG}" 0 0
      rm -rf "${TMP_PATH}/update"
      return 1
    fi
  fi

  SIZENEW_P1=0
  SIZEOLD_P1=0
  SIZENEW_P3=0
  SIZEOLD_P3=0
  while IFS=': ' read -r KEY VALUE; do
    VALUE="${VALUE#/}" # Remove leading slash
    VALUE="${VALUE%/}" # Remove trailing slash
    if [ "${KEY: -1}" = "/" ]; then
      rm -rf "${TMP_PATH}/update/${VALUE}"
      mkdir -p "${TMP_PATH}/update/${VALUE}/"
      tar -zxf "${TMP_PATH}/update/$(basename "${KEY}").tgz" -C "${TMP_PATH}/update/${VALUE}" >"${LOG_FILE}" 2>&1
      if [ $? -ne 0 ]; then
        MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error extracting update file.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}")")"
        DIALOG --title "${T}" \
          --msgbox "${MSG}" 0 0
        rm -rf "${TMP_PATH}/update"
        return 1
      fi
      rm -f "${TMP_PATH}/update/$(basename "${KEY}").tgz"
    else
      mkdir -p "${TMP_PATH}/update/$(dirname "/${VALUE}")"
      mv -f "${TMP_PATH}/update/$(basename "${KEY}")" "${TMP_PATH}/update/${VALUE}"
    fi
    FSNEW=$(du -sm "${TMP_PATH}/update/${VALUE}" 2>/dev/null | awk '{print $1}')
    FSOLD=$(du -sm "/${VALUE}" 2>/dev/null | awk '{print $1}')
    case "/${VALUE}" in
      "${PART1_PATH}"/* | /mnt/p1/*)
        SIZENEW_P1=$((SIZENEW_P1 + ${FSNEW:-0}))
        SIZEOLD_P1=$((SIZEOLD_P1 + ${FSOLD:-0}))
        ;;
      *)
        SIZENEW_P3=$((SIZENEW_P3 + ${FSNEW:-0}))
        SIZEOLD_P3=$((SIZEOLD_P3 + ${FSOLD:-0}))
        ;;
    esac
  done <<<"$(readConfigMap "replace" "${TMP_PATH}/update/update-list.yml")"

  SIZESPL_P1=$(df -m "${PART1_PATH}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ ${SIZENEW_P1:-0} -gt $((${SIZEOLD_P1:-0} + ${SIZESPL_P1:-0})) ]; then
    MSG="$(printf "$(TEXT "Failed to install due to insufficient remaining disk space on local hard drive, consider reallocate your disk %s with at least %sM.")" "${PART1_PATH}" "$((${SIZENEW_P1:-0} - ${SIZEOLD_P1:-0} - ${SIZESPL_P1:-0}))")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi
  SIZESPL_P3=$(df -m "${PART3_PATH}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ ${SIZENEW_P3:-0} -ge $((${SIZEOLD_P3:-0} + ${SIZESPL_P3:-0})) ]; then
    MSG="$(printf "$(TEXT "Failed to install due to insufficient remaining disk space on local hard drive, consider reallocate your disk %s with at least %sM.")" "${PART3_PATH}" "$((${SIZENEW_P3:-0} - ${SIZEOLD_P3:-0} - ${SIZESPL_P3:-0}))")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi

  rm -f "${1}"

  MSG="$(TEXT "Installing new files ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0
  # Process update-list.yml
  while read -r F; do
    [ -f "${F}" ] && rm -f "${F}"
    [ -d "${F}" ] && rm -rf "${F}"
  done <<<"$(readConfigArray "remove" "${TMP_PATH}/update/update-list.yml")"
  local COPY_FAILED=0
  while IFS=': ' read -r KEY VALUE; do
    VALUE="${VALUE#/}" # Remove leading slash
    VALUE="${VALUE%/}" # Remove trailing slash
    [ -z "${VALUE}" ] && continue
    if [ "${KEY: -1}" = "/" ]; then
      rm -rf "/${VALUE}/"*
      mkdir -p "/${VALUE}/"
      if ! cp -rf "${TMP_PATH}/update/${VALUE}/". "/${VALUE}/" 2>"${LOG_FILE}"; then
        COPY_FAILED=1
        break
      fi
      if [ "$(realpath "/${VALUE}/")" = "$(realpath "${MODULES_PATH}")" ]; then
        if [ -n "${PLATFORM}" ] && [ -n "${PRODUCTVER}" ] && [ -n "${KVER}" ]; then
          local OLD_MODULES NEW_ALL_MODULES MERGED_MODULES
          OLD_MODULES="$(readConfigMap "modules" "${USER_CONFIG_FILE}" 2>/dev/null | awk -F': ' '{print $1}')"
          NEW_ALL_MODULES="$(getAllModules "${PLATFORM}" "${KPRE:+${KPRE}-}${KVER}" | awk '{print $1}')"
          MERGED_MODULES="$(filterPreservedModules "${OLD_MODULES}" "${NEW_ALL_MODULES}")"
          writeConfigKey "modules" "{}" "${USER_CONFIG_FILE}"
          mergeConfigModules "${MERGED_MODULES}" "${USER_CONFIG_FILE}"
        fi
      fi
    else
      mkdir -p "$(dirname "/${VALUE}")"
      if ! cp -f "${TMP_PATH}/update/${VALUE}" "/${VALUE}" 2>"${LOG_FILE}"; then
        COPY_FAILED=1
        break
      fi
    fi
  done <<<"$(readConfigMap "replace" "${TMP_PATH}/update/update-list.yml")"
  rm -rf "${TMP_PATH}/update"
  if [ ${COPY_FAILED} -ne 0 ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error installing update files.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}" 2>/dev/null)")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  touch "${PART1_PATH}/.upgraded"
  touch "${PART1_PATH}/.build"
  sync
  MSG="$(printf "$(TEXT "%s updated with success!\n")$(TEXT "Reboot?")" "$(TEXT "RR")")"
  DIALOG --title "${T}" \
    --msgbox "${MSG}" 0 0
  DIALOG --title "${T}" \
    --infobox "$(TEXT "Reboot to RR")" 0 0
  rebootTo config
  exit 0
}

###############################################################################
# 1 - update file
function updateAddons() {
  [ -f "${1}" ] || return 1
  T="$(printf "$(TEXT "Update %s")" "$(TEXT "Addons")")"
  MSG="$(TEXT "Extracting update file ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0

  rm -rf "${TMP_PATH}/update"
  mkdir -p "${TMP_PATH}/update"
  unzip -oq "${1}" -d "${TMP_PATH}/update" >"${LOG_FILE}" 2>&1
  if [ $? -ne 0 ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error extracting update file.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}")")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  for F in $(LC_ALL=C printf '%s\n' ${TMP_PATH}/update/*.addon | sort -V); do
    [ ! -e "${F}" ] && continue
    ADDON=$(basename "${F}" .addon)
    rm -rf "${TMP_PATH}/update/${ADDON}"
    mkdir -p "${TMP_PATH}/update/${ADDON}"
    tar -xaf "${F}" -C "${TMP_PATH}/update/${ADDON}" >/dev/null 2>&1
    rm -f "${F}"
  done

  SIZENEW="$(du -sm "${TMP_PATH}/update" 2>/dev/null | awk '{print $1}')"
  SIZEOLD="$(du -sm "${ADDONS_PATH}" 2>/dev/null | awk '{print $1}')"
  SIZESPL=$(df -m "${ADDONS_PATH}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ ${SIZENEW:-0} -ge $((${SIZEOLD:-0} + ${SIZESPL:-0})) ]; then
    MSG="$(printf "$(TEXT "Failed to install due to insufficient remaining disk space on local hard drive, consider reallocate your disk %s with at least %sM.")" "$(dirname "${ADDONS_PATH}")" "$((${SIZENEW:-0} - ${SIZEOLD:-0} - ${SIZESPL:-0}))")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi

  rm -f "${1}"
  rm -rf "${ADDONS_PATH}/"*
  if ! cp -rf "${TMP_PATH}/update/"* "${ADDONS_PATH}/" 2>"${LOG_FILE}"; then
    rm -rf "${TMP_PATH}/update"
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error installing update files.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}" 2>/dev/null)")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  rm -rf "${TMP_PATH}/update"
  touch "${PART1_PATH}/.build"
  sync
  MSG="$(printf "$(TEXT "%s updated with success!\n")" "$(TEXT "Addons")")"
  DIALOG --title "${T}" \
    --msgbox "${MSG}" 0 0
  return 0
}

###############################################################################
# 1 - update file
function updateModules() {
  [ -f "${1}" ] || return 1
  T="$(printf "$(TEXT "Update %s")" "$(TEXT "Modules")")"
  MSG="$(TEXT "Extracting update file ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0

  rm -rf "${TMP_PATH}/update"
  mkdir -p "${TMP_PATH}/update"
  unzip -oq "${1}" -d "${TMP_PATH}/update" >"${LOG_FILE}" 2>&1
  if [ $? -ne 0 ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error extracting update file.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}")")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  SIZENEW="$(du -sm "${TMP_PATH}/update" 2>/dev/null | awk '{print $1}')"
  SIZEOLD="$(du -sm "${MODULES_PATH}" 2>/dev/null | awk '{print $1}')"
  SIZESPL=$(df -m "${MODULES_PATH}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ ${SIZENEW:-0} -ge $((${SIZEOLD:-0} + ${SIZESPL:-0})) ]; then
    MSG="$(printf "$(TEXT "Failed to install due to insufficient remaining disk space on local hard drive, consider reallocate your disk %s with at least %sM.")" "$(dirname "${MODULES_PATH}")" "$((${SIZENEW:-0} - ${SIZEOLD:-0} - ${SIZESPL:-0}))")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi

  rm -f "${1}"
  rm -rf "${MODULES_PATH}/"*
  if ! cp -rf "${TMP_PATH}/update/"* "${MODULES_PATH}/" 2>"${LOG_FILE}"; then
    rm -rf "${TMP_PATH}/update"
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error installing update files.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}" 2>/dev/null)")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  if [ -n "${PLATFORM}" ] && [ -n "${PRODUCTVER}" ] && [ -n "${KVER}" ]; then
    local OLD_MODULES NEW_ALL_MODULES MERGED_MODULES
    OLD_MODULES="$(readConfigMap "modules" "${USER_CONFIG_FILE}" 2>/dev/null | awk -F': ' '{print $1}')"
    NEW_ALL_MODULES="$(getAllModules "${PLATFORM}" "${KPRE:+${KPRE}-}${KVER}" | awk '{print $1}')"
    MERGED_MODULES="$(filterPreservedModules "${OLD_MODULES}" "${NEW_ALL_MODULES}")"
    writeConfigKey "modules" "{}" "${USER_CONFIG_FILE}"
    mergeConfigModules "${MERGED_MODULES}" "${USER_CONFIG_FILE}"
  fi
  rm -rf "${TMP_PATH}/update"
  touch "${PART1_PATH}/.build"
  sync
  MSG="$(printf "$(TEXT "%s updated with success!\n")" "$(TEXT "Modules")")"
  DIALOG --title "${T}" \
    --msgbox "${MSG}" 0 0
  return 0
}

###############################################################################
# 1 - update file
function updateLKMs() {
  [ -f "${1}" ] || return 1
  T="$(printf "$(TEXT "Update %s")" "$(TEXT "LKMs")")"
  MSG="$(TEXT "Extracting update file ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0

  rm -rf "${TMP_PATH}/update"
  mkdir -p "${TMP_PATH}/update"
  unzip -oq "${1}" -d "${TMP_PATH}/update" >"${LOG_FILE}" 2>&1
  if [ $? -ne 0 ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error extracting update file.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}")")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  SIZENEW="$(du -sm "${TMP_PATH}/update" 2>/dev/null | awk '{print $1}')"
  SIZEOLD="$(du -sm "${LKMS_PATH}" 2>/dev/null | awk '{print $1}')"
  SIZESPL=$(df -m "${LKMS_PATH}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ ${SIZENEW:-0} -ge $((${SIZEOLD:-0} + ${SIZESPL:-0})) ]; then
    MSG="$(printf "$(TEXT "Failed to install due to insufficient remaining disk space on local hard drive, consider reallocate your disk %s with at least %sM.")" "$(dirname "${LKMS_PATH}")" "$((${SIZENEW:-0} - ${SIZEOLD:-0} - ${SIZESPL:-0}))")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi

  rm -f "${1}"
  rm -rf "${LKMS_PATH}/"*
  if ! cp -rf "${TMP_PATH}/update/"* "${LKMS_PATH}/" 2>"${LOG_FILE}"; then
    rm -rf "${TMP_PATH}/update"
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error installing update files.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}" 2>/dev/null)")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  rm -rf "${TMP_PATH}/update"
  touch "${PART1_PATH}/.build"
  sync
  MSG="$(printf "$(TEXT "%s updated with success!\n")" "$(TEXT "LKMs")")"
  DIALOG --title "${T}" \
    --msgbox "${MSG}" 0 0
  return 0
}

###############################################################################
# 1 - update file
function updateCKs() {
  [ -f "${1}" ] || return 1
  T="$(printf "$(TEXT "Update %s")" "$(TEXT "CKs")")"
  MSG="$(TEXT "Extracting update file ...")"
  DIALOG --title "${T}" \
    --infobox "${MSG}" 0 0

  rm -rf "${TMP_PATH}/update"
  mkdir -p "${TMP_PATH}/update"
  unzip -oq "${1}" -d "${TMP_PATH}/update" >"${LOG_FILE}" 2>&1
  if [ $? -ne 0 ]; then
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error extracting update file.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}")")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  SIZENEW="$(du -sm "${TMP_PATH}/update" 2>/dev/null | awk '{print $1}')"
  SIZEOLD="$(du -sm "${CKS_PATH}" 2>/dev/null | awk '{print $1}')"
  SIZESPL=$(df -m "${CKS_PATH}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ ${SIZENEW:-0} -ge $((${SIZEOLD:-0} + ${SIZESPL:-0})) ]; then
    MSG="$(printf "$(TEXT "Failed to install due to insufficient remaining disk space on local hard drive, consider reallocate your disk %s with at least %sM.")" "$(dirname "${CKS_PATH}")" "$((${SIZENEW:-0} - ${SIZEOLD:-0} - ${SIZESPL:-0}))")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    rm -rf "${TMP_PATH}/update"
    return 1
  fi

  rm -f "${1}"
  rm -rf "${CKS_PATH}/"*
  if ! cp -rf "${TMP_PATH}/update/"* "${CKS_PATH}/" 2>"${LOG_FILE}"; then
    rm -rf "${TMP_PATH}/update"
    MSG="$(printf "%s\n%s:\n%s\n" "$(TEXT "Error installing update files.")" "$(TEXT "Error")" "$(cat "${LOG_FILE}" 2>/dev/null)")"
    DIALOG --title "${T}" \
      --msgbox "${MSG}" 0 0
    return 1
  fi
  if [ "${KERNEL}" = "custom" ] && [ -n "${PLATFORM}" ] && [ -n "${PRODUCTVER}" ] && [ -n "${KVER}" ]; then
    local OLD_MODULES NEW_ALL_MODULES MERGED_MODULES
    OLD_MODULES="$(readConfigMap "modules" "${USER_CONFIG_FILE}" 2>/dev/null | awk -F': ' '{print $1}')"
    NEW_ALL_MODULES="$(getAllModules "${PLATFORM}" "${KPRE:+${KPRE}-}${KVER}" | awk '{print $1}')"
    MERGED_MODULES="$(filterPreservedModules "${OLD_MODULES}" "${NEW_ALL_MODULES}")"
    writeConfigKey "modules" "{}" "${USER_CONFIG_FILE}"
    mergeConfigModules "${MERGED_MODULES}" "${USER_CONFIG_FILE}"
  fi

  rm -rf "${TMP_PATH}/update"
  touch "${PART1_PATH}/.build"
  sync
  MSG="$(printf "$(TEXT "%s updated with success!\n")" "$(TEXT "CKs")")"
  DIALOG --title "${T}" \
    --msgbox "${MSG}" 0 0
  return 0
}

###############################################################################
# 1 - update file
function checkUpdateFile() {
  # Downloads are named "<name>-<tag>.zip", so a bare "${1}*" glob makes the "update"
  # entry pick up "updateall-*.zip" as well. Anchor the name so each menu entry only
  # ever sees its own archive.
  F="$(ls ${PART3_PATH}/${1}*.zip ${TMP_PATH}/${1}*.zip 2>/dev/null | grep -E "/${1}(-[^/]*)?\.zip$" | sort -V | tail -n 1)"
  [ -n "${F}" ] && [ -f "${F}.downloading" ] && {
    rm -f "${F}" "${F}.downloading" >/dev/null 2>&1
    F=""
  }
  echo "${F}"
}

###############################################################################
function updateMenu() {
  while true; do
    CUR_RR_VER="${RR_VERSION:-0}"
    CUR_ADDONS_VER="$(cat "${ADDONS_PATH}/VERSION" 2>/dev/null)"
    CUR_MODULES_VER="$(cat "${MODULES_PATH}/VERSION" 2>/dev/null)"
    CUR_LKMS_VER="$(cat "${LKMS_PATH}/VERSION" 2>/dev/null)"
    CUR_CKS_VER="$(cat "${CKS_PATH}/VERSION" 2>/dev/null)"
    rm -f "${TMP_PATH}/menu"
    {
      echo "a \"$(TEXT "Update") $(TEXT "All")\""
      echo "r \"$(TEXT "Update") $(TEXT "RR") (${CUR_RR_VER:-None})\""
      echo "d \"$(TEXT "Update") $(TEXT "Addons") (${CUR_ADDONS_VER:-None})\""
      echo "m \"$(TEXT "Update") $(TEXT "Modules") (${CUR_MODULES_VER:-None})\""
      echo "l \"$(TEXT "Update") $(TEXT "LKMs") (${CUR_LKMS_VER:-None})\""
      echo "c \"$(TEXT "Update") $(TEXT "CKs") (${CUR_CKS_VER:-None})\""
      echo "u \"$(TEXT "Local upload")\""
      echo "b \"$(TEXT "Pre Release:") \Z4${PRERELEASE}\Zn\""
      echo "e \"$(TEXT "Exit")\""
    } >"${TMP_PATH}/menu"
    MSG="$(TEXT "Manually uploading update*.zip,addons*.zip,modules*.zip,rp-lkms*.zip,rr-cks*.zip to /tmp/ will skip the download.\n")"
    DIALOG --err "${1}" --title "$(TEXT "Update")" \
      --menu "${MSG}" 0 0 0 --file "${TMP_PATH}/menu" \
      2>"${TMP_PATH}/resp"
    [ $? -ne 0 ] && return 1

    case "$(cat "${TMP_PATH}/resp" 2>/dev/null)" in
      a)
        RR_UPDATE_REPO="$(readConfigKey "rr_repo" "${USER_CONFIG_FILE}")"
        RR_UPDATE_REPO="${RR_UPDATE_REPO:-${RR_REPO:-https://github.com/x2358473/rr-guide}}"
        F="$(checkUpdateFile "updateall")"
        [ -z "${F}" ] && downloadExts "$(TEXT "All")" "${CUR_RR_VER:-None}" "${RR_UPDATE_REPO}" "updateall"
        F="$(checkUpdateFile "updateall")"
        [ -n "${F}" ] && updateRR "${F}" && rm -f ${PART3_PATH}/updateall*.zip ${TMP_PATH}/updateall*.zip
        ;;
      r)
        RR_UPDATE_REPO="$(readConfigKey "rr_repo" "${USER_CONFIG_FILE}")"
        RR_UPDATE_REPO="${RR_UPDATE_REPO:-${RR_REPO:-https://github.com/x2358473/rr-guide}}"
        F="$(checkUpdateFile "update")"
        [ -z "${F}" ] && downloadExts "$(TEXT "RR")" "${CUR_RR_VER:-None}" "${RR_UPDATE_REPO}" "update"
        F="$(checkUpdateFile "update")"
        [ -n "${F}" ] && updateRR "${F}" && rm -f ${PART3_PATH}/update*.zip ${TMP_PATH}/update*.zip
        ;;
      d)
        if [ -z "${DEBUG}" ]; then
          DIALOG --title "$(TEXT "Update")" \
            --msgbox "$(printf "$(TEXT "No longer supports update %s separately. Please choose to update All/RR")" "$(TEXT "Addons")")" 0 0
          continue
        fi
        F="$(checkUpdateFile "addons")"
        [ -z "${F}" ] && downloadExts "$(TEXT "Addons")" "${CUR_ADDONS_VER:-None}" "https://github.com/RROrg/rr-addons" "addons"
        F="$(checkUpdateFile "addons")"
        [ -n "${F}" ] && updateAddons "${F}" && rm -f ${PART3_PATH}/addons*.zip ${TMP_PATH}/addons*.zip
        ;;
      m)
        if [ -z "${DEBUG}" ]; then
          DIALOG --title "$(TEXT "Update")" \
            --msgbox "$(printf "$(TEXT "No longer supports update %s separately. Please choose to update All/RR")" "$(TEXT "Modules")")" 0 0
          continue
        fi
        F="$(checkUpdateFile "modules")"
        [ -z "${F}" ] && downloadExts "$(TEXT "Modules")" "${CUR_MODULES_VER:-None}" "https://github.com/RROrg/rr-modules" "modules"
        F="$(checkUpdateFile "modules")"
        [ -n "${F}" ] && updateModules "${F}" && rm -f ${PART3_PATH}/modules*.zip ${TMP_PATH}/modules*.zip
        ;;
      l)
        if [ -z "${DEBUG}" ]; then
          DIALOG --title "$(TEXT "Update")" \
            --msgbox "$(printf "$(TEXT "No longer supports update %s separately. Please choose to update All/RR")" "$(TEXT "LKMs")")" 0 0
          continue
        fi
        F="$(checkUpdateFile "rp-lkms")"
        [ -z "${F}" ] && downloadExts "$(TEXT "LKMs")" "${CUR_LKMS_VER:-None}" "https://github.com/RROrg/rr-lkms" "rp-lkms"
        F="$(checkUpdateFile "rp-lkms")"
        [ -n "${F}" ] && updateLKMs "${F}" && rm -f ${PART3_PATH}/rp-lkms*.zip ${TMP_PATH}/rp-lkms*.zip
        ;;
      c)
        if [ -z "${DEBUG}" ]; then
          DIALOG --title "$(TEXT "Update")" \
            --msgbox "$(printf "$(TEXT "No longer supports update %s separately. Please choose to update All/RR")" "$(TEXT "CKs")")" 0 0
          continue
        fi
        F="$(checkUpdateFile "rr-cks")"
        [ -z "${F}" ] && downloadExts "$(TEXT "CKs")" "${CUR_CKS_VER:-None}" "https://github.com/RROrg/rr-cks" "rr-cks"
        F="$(checkUpdateFile "rr-cks")"
        [ -n "${F}" ] && updateCKs "${F}" && rm -f ${PART3_PATH}/rr-cks*.zip ${TMP_PATH}/rr-cks*.zip
        ;;
      u)
        if ! tty 2>/dev/null | grep -q "/dev/pts" || [ -z "${SSH_TTY}" ]; then
          MSG=""
          MSG+="$(TEXT "This feature is only available when accessed via ssh (Requires a terminal that supports ZModem protocol).\n")"
          MSG+="$(TEXT "Manually uploading update*.zip,addons*.zip,modules*.zip,rp-lkms*.zip,rr-cks*.zip to /tmp/ will skip the download.\n")"
          DIALOG --title "$(TEXT "Update")" \
            --msgbox "${MSG}" 0 0
          return 1
        fi
        MSG=""
        MSG+="$(TEXT "Please keep the attachment name consistent with the attachment name on Github.\n")"
        MSG+="$(TEXT "Upload update*.zip will update RR.\n")"
        MSG+="$(TEXT "Upload addons*.zip will update Addons.\n")"
        MSG+="$(TEXT "Upload modules*.zip will update Modules.\n")"
        MSG+="$(TEXT "Upload rp-lkms*.zip will update LKMs.\n")"
        MSG+="$(TEXT "Upload rr-cks*.zip will update CKs.\n")"
        DIALOG --title "$(TEXT "Update")" \
          --msgbox "${MSG}" 0 0
        TMP_UP_PATH="${TMP_PATH}/users"
        rm -rf "${TMP_UP_PATH}"
        mkdir -p "${TMP_UP_PATH}"
        (cd "${TMP_UP_PATH}" && rz -be) || true
        USER_FILE="$(find "${TMP_UP_PATH}" -type f | head -1)"
        if [ -z "${USER_FILE}" ]; then
          DIALOG --title "$(TEXT "Update")" \
            --msgbox "$(TEXT "Not a valid file, please try again!")" 0 0
        else
          case "${USER_FILE}" in
            *update*.zip)
              rm -f ${PART3_PATH}/update*.zip ${TMP_PATH}/update*.zip
              updateRR "${USER_FILE}"
              ;;
            *addons*.zip)
              rm -f ${PART3_PATH}/addons*.zip ${TMP_PATH}/addons*.zip
              updateAddons "${USER_FILE}"
              ;;
            *modules*.zip)
              rm -f ${PART3_PATH}/modules*.zip ${TMP_PATH}/modules*.zip
              updateModules "${USER_FILE}"
              ;;
            *rp-lkms*.zip)
              rm -f ${PART3_PATH}/rp-lkms*.zip ${TMP_PATH}/rp-lkms*.zip
              updateLKMs "${USER_FILE}"
              ;;
            *rr-cks*.zip)
              rm -f ${PART3_PATH}/rr-cks*.zip ${TMP_PATH}/rr-cks*.zip
              updateCKs "${USER_FILE}"
              ;;
            *)
              DIALOG --title "$(TEXT "Update")" \
                --msgbox "$(TEXT "Not a valid file, please try again!")" 0 0
              ;;
          esac
          rm -rf "${TMP_UP_PATH}"
        fi
        ;;
      b)
        [ "${PRERELEASE}" = "false" ] && PRERELEASE='true' || PRERELEASE='false'
        writeConfigKey "prerelease" "${PRERELEASE}" "${USER_CONFIG_FILE}"
        NEXT="e"
        ;;
      e)
        return 0
        ;;
    esac
    [ -z "${1}" ] || return 0
  done
}
