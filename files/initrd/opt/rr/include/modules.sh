#!/usr/bin/env bash
#
# Copyright (C) 2022 Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

###############################################################################
# Unpack modules from a tgz file
# 1 - Platform
# 2 - Kernel Version
# 3 - dummy path
function unpackModules() {
  local PLATFORM=${1}
  local PKVER=${2}
  local UNPATH=${3:-"${TMP_PATH}/modules"}
  local KERNEL
  KERNEL="$(readConfigKey "kernel" "${USER_CONFIG_FILE}")"

  rm -rf "${UNPATH}"
  mkdir -p "${UNPATH}"
  if [ "${KERNEL}" = "custom" ]; then
    tar -zxf "${CKS_PATH}/modules-${PLATFORM}-${PKVER}.tgz" -C "${UNPATH}"
  else
    tar -zxf "${MODULES_PATH}/${PLATFORM}-${PKVER}.tgz" -C "${UNPATH}"
  fi
}

###############################################################################
# Packag modules to a tgz file
# 1 - Platform
# 2 - Kernel Version
# 3 - dummy path
function packagModules() {
  local PLATFORM=${1}
  local PKVER=${2}
  local UNPATH=${3:-"${TMP_PATH}/modules"}
  local KERNEL
  KERNEL="$(readConfigKey "kernel" "${USER_CONFIG_FILE}")"

  if [ "${KERNEL}" = "custom" ]; then
    tar -zcf "${CKS_PATH}/modules-${PLATFORM}-${PKVER}.tgz" -C "${UNPATH}" .
  else
    tar -zcf "${MODULES_PATH}/${PLATFORM}-${PKVER}.tgz" -C "${UNPATH}" .
  fi
}

###############################################################################
# Return list of all modules available
# 1 - Platform
# 2 - Kernel Version
function getAllModules() {
  local PLATFORM=${1}
  local PKVER=${2}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ]; then
    return 1
  fi

  UNPATH="${TMP_PATH}/modules"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"

  for D in "" "update"; do
    for F in $(LC_ALL=C printf '%s\n' ${UNPATH}/${D:+${D}/}*.ko | sort -V); do
      [ ! -e "${F}" ] && continue
      local N DESC
      N="$(basename "${F}" .ko)"
      DESC="$(modinfo -F description "${F}" 2>/dev/null)"
      DESC="$(echo "${DESC}" | tr -d '\n\r\t\\' | sed "s/\"/'/g")"
      echo "${D:+${D}/}${N} \"${DESC:-${D:+${D}/}${N}}\""
    done
  done
  rm -rf "${UNPATH}"
}

function getLoadedModules() {
  local PLATFORM=${1}
  local PKVER=${2}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ]; then
    return 1
  fi

  UNPATH="${TMP_PATH}/lib/modules/$(uname -r)"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"
  depmod -a -b "${TMP_PATH}" >/dev/null 2>&1

  ALL_KO=$(
    find /sys/devices -name modalias -exec cat {} \; | while read -r modalias; do
      modprobe -d "${TMP_PATH}" --resolve-alias "${modalias}" 2>/dev/null
    done | sort -u
  )
  rm -rf "${UNPATH}"

  ALL_DEPS=""
  for M in ${ALL_KO}; do
    ALL_DEPS="${ALL_DEPS} $(getdepends "${PLATFORM}" "${PKVER}" "${M}")"
  done

  echo "${ALL_DEPS}" | tr ' ' '\n' | grep -v '^$' | sort -u
  return 0
}

###############################################################################
# Return list of all modules available
# 1 - Platform
# 2 - Kernel Version
# 3 - Module list
function installModules() {
  local PLATFORM=${1}
  local PKVER=${2}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ]; then
    echo "ERROR: installModules: Platform or Kernel Version not defined" >"${LOG_FILE}"
    return 1
  fi
  local MLIST ODP KERNEL
  shift 2
  MLIST="${*}"

  UNPATH="${TMP_PATH}/modules"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"

  ODP="$(readConfigKey "odp" "${USER_CONFIG_FILE}")"
  for D in "" "update"; do
    for F in $(LC_ALL=C printf '%s\n' ${UNPATH}/${D:+${D}/}*.ko | sort -V); do
      [ ! -e "${F}" ] && continue
      M=$(basename "${F}")
      [ "${ODP}" = "true" ] && [ -f "${RAMDISK_PATH}/usr/lib/modules/${D:+${D}/}${M}" ] && continue # TODO: check if module is already loaded
      if echo "${MLIST}" | grep -wq "${D:+${D}/}$(basename "${M}" .ko)"; then
        mkdir -p "${RAMDISK_PATH}/usr/lib/modules/${D:+${D}/}"
        cp -f "${F}" "${RAMDISK_PATH}/usr/lib/modules/${D:+${D}/}${M}" 2>"${LOG_FILE}"
      else
        rm -f "${RAMDISK_PATH}/usr/lib/modules/${D:+${D}/}${M}" 2>"${LOG_FILE}"
      fi
    done
  done
  rm -rf "${UNPATH}"

  mkdir -p "${RAMDISK_PATH}/usr/lib/firmware"
  KERNEL=$(readConfigKey "kernel" "${USER_CONFIG_FILE}")
  if [ "${KERNEL}" = "custom" ]; then
    tar -zxf "${CKS_PATH}/firmware.tgz" -C "${RAMDISK_PATH}/usr/lib/firmware" 2>"${LOG_FILE}"
  else
    tar -zxf "${MODULES_PATH}/firmware.tgz" -C "${RAMDISK_PATH}/usr/lib/firmware" 2>"${LOG_FILE}"
  fi
  if [ $? -ne 0 ]; then
    return 1
  fi
  return 0
}

###############################################################################
# add a ko of modules.tgz
# 1 - Platform
# 2 - Kernel Version
# 3 - ko file
function addToModules() {
  local PLATFORM=${1}
  local PKVER=${2}
  local KOFILE=${3}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ] || [ -z "${KOFILE}" ]; then
    echo ""
    return 1
  fi

  UNPATH="${TMP_PATH}/modules"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"

  cp -f "${KOFILE}" "${UNPATH}"

  packagModules "${PLATFORM}" "${PKVER}" "${UNPATH}"
}

###############################################################################
# del a ko of modules.tgz
# 1 - Platform
# 2 - Kernel Version
# 3 - ko name
function delToModules() {
  local PLATFORM=${1}
  local PKVER=${2}
  local KONAME=${3}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ] || [ -z "${KONAME}" ]; then
    echo ""
    return 1
  fi

  UNPATH="${TMP_PATH}/modules"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"

  rm -f "${UNPATH}/${KONAME}"

  packagModules "${PLATFORM}" "${PKVER}" "${UNPATH}"
}

###############################################################################
# get depends of ko
# 1 - Platform
# 2 - Kernel Version
# 3 - ko name
function getdepends() {
  function _getdepends() {
    if [ -f "${UNPATH}/${1}.ko" ]; then
      local depends
      depends="$(modinfo -F depends "${UNPATH}/${1}.ko" 2>/dev/null | sed 's/,/\n/g')"
      if [ "$(echo "${depends}" | wc -w)" -gt 0 ]; then
        for k in ${depends}; do
          echo "${k}"
          _getdepends "${k}"
        done
      fi
    fi
  }

  local PLATFORM=${1}
  local PKVER=${2}
  local KONAME=${3}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ] || [ -z "${KONAME}" ]; then
    echo ""
    return 1
  fi

  UNPATH="${TMP_PATH}/modules"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"

  _getdepends "${KONAME}" | sort -u
  echo "${KONAME}"
  rm -rf "${UNPATH}"
}

###############################################################################
# Merge one or more comma-separated modprobe.blacklist lists, preserving order
# and deduplicating exact module names.
function mergeModBlacklist() {
  local RAW=""
  local ARG TOKEN PART RESULT=""
  local IFS_OLD="${IFS}"
  for ARG in "$@"; do
    [ -z "${ARG}" ] && continue
    IFS=','
    for PART in ${ARG}; do
      IFS="${IFS_OLD}"
      TOKEN="$(printf '%s' "${PART}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
      [ -z "${TOKEN}" ] && continue
      case ",${RESULT}," in
        *",${TOKEN},"*) ;;
        *)
          [ -n "${RESULT}" ] && RESULT+=","
          RESULT+="${TOKEN}"
          ;;
      esac
    done
    IFS="${IFS_OLD}"
  done
  printf '%s\n' "${RESULT}"
}

###############################################################################
# Append r8169_lk to modprobe.blacklist when r8168 is selected and the host has
# a Realtek NIC claimed by both r8168 and r8169_lk, without any r8169_lk-only NIC.
# 1 - current comma-separated blacklist
# 2 - selected module names (newline or space separated)
# 3 - host PCI network vendor:device IDs (newline or space separated)
function resolveRealtekModBlacklist() {
  local CURRENT="${1:-}"
  local SELECTED="${2:-}"
  local PCI_IDS="${3:-}"
  local HAS_R8168_MOD=0
  local HAS_R8168_NIC=0
  local HAS_R8169_LK_ONLY=0
  local ITEM

  for ITEM in ${SELECTED}; do
    if [ "${ITEM}" = "r8168" ]; then
      HAS_R8168_MOD=1
      break
    fi
  done

  if [ "${HAS_R8168_MOD}" -eq 1 ]; then
    PCI_IDS="$(printf '%s' "${PCI_IDS}" | tr '[:upper:]' '[:lower:]')"
    for ITEM in ${PCI_IDS}; do
      case "${ITEM}" in
        10ec:8168|10ec:8161|10ec:2600|10ec:2502)
          HAS_R8168_NIC=1
          ;;
        10ec:8136|16ec:0116|1259:c107|0001:8168|10ff:8168)
          HAS_R8169_LK_ONLY=1
          ;;
      esac
    done
  fi

  if [ "${HAS_R8168_MOD}" -eq 1 ] && [ "${HAS_R8168_NIC}" -eq 1 ] && [ "${HAS_R8169_LK_ONLY}" -eq 0 ]; then
    CURRENT="$(mergeModBlacklist "${CURRENT}" "r8169_lk")"
  fi

  printf '%s\n' "${CURRENT}"
}
