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

###############################################################################
# Check exact module name membership inside a whitespace-separated list
# 1 - Module name
# 2 - Whitespace-separated list
function moduleInList() {
  local TARGET="${1:-}"
  local LIST="${2:-}"
  local ITEM
  [ -z "${TARGET}" ] && return 1
  for ITEM in ${LIST}; do
    if [ "${ITEM}" = "${TARGET}" ]; then
      return 0
    fi
  done
  return 1
}

###############################################################################
# Resolve transitive dependencies for one or more modules from an unpacked dir
# Handles root + update/ paths, hyphen/underscore aliases, and dependency cycles.
# 1 - Unpacked module directory
# 2.. - Root module names
function resolveModuleDepsFromDir() {
  local UNPACKED="${1:-}"
  shift || true
  [ -z "${UNPACKED}" ] || [ ! -d "${UNPACKED}" ] && return 1

  local QUEUE=""
  local VISITED=" "
  local OUTPUT=""
  local CUR NORM KO_PATH CAND ALT_US ALT_HY DEPS DEP

  for CUR in "$@"; do
    [ -z "${CUR}" ] && continue
    QUEUE="${QUEUE} ${CUR}"
  done

  while [ -n "${QUEUE}" ]; do
    QUEUE="${QUEUE# }"
    case "${QUEUE}" in
      *" "*)
        CUR="${QUEUE%% *}"
        QUEUE="${QUEUE#* }"
        ;;
      *)
        CUR="${QUEUE}"
        QUEUE=""
        ;;
    esac
    [ -z "${CUR}" ] && continue

    NORM="$(printf '%s' "${CUR}" | tr '-' '_')"
    case "${VISITED}" in
      *" ${NORM} "*) continue ;;
    esac
    VISITED="${VISITED}${NORM} "
    OUTPUT="${OUTPUT}${CUR}"$'\n'

    KO_PATH=""
    ALT_US="$(printf '%s' "${CUR}" | tr '-' '_')"
    ALT_HY="$(printf '%s' "${CUR}" | tr '_' '-')"
    for CAND in \
      "${UNPACKED}/${CUR}.ko" \
      "${UNPACKED}/update/${CUR}.ko" \
      "${UNPACKED}/${ALT_US}.ko" \
      "${UNPACKED}/update/${ALT_US}.ko" \
      "${UNPACKED}/${ALT_HY}.ko" \
      "${UNPACKED}/update/${ALT_HY}.ko"; do
      if [ -f "${CAND}" ]; then
        KO_PATH="${CAND}"
        break
      fi
    done

    if [ -n "${KO_PATH}" ]; then
      DEPS="$(modinfo -F depends "${KO_PATH}" 2>/dev/null | tr ',' ' ')"
      for DEP in ${DEPS}; do
        [ -z "${DEP}" ] && continue
        QUEUE="${QUEUE} ${DEP}"
      done
    fi
  done

  printf '%s' "${OUTPUT}" | awk 'NF' | sort -u
}

###############################################################################
# Preserve previously selected modules that still exist in a new module catalog.
# Falls back to the full catalog when there was no prior selection or zero overlap.
# 1 - Previous selected module names (space or newline separated)
# 2 - New available module names (space or newline separated)
function filterPreservedModules() {
  local OLD_LIST="${1:-}"
  local NEW_LIST="${2:-}"
  local HAS_OLD=0
  local HAS_KEPT=0
  local ITEM KEPT=""

  for ITEM in ${OLD_LIST}; do
    if [ -n "${ITEM}" ]; then
      HAS_OLD=1
      break
    fi
  done

  if [ "${HAS_OLD}" -eq 1 ]; then
    for ITEM in ${NEW_LIST}; do
      [ -z "${ITEM}" ] && continue
      if moduleInList "${ITEM}" "${OLD_LIST}"; then
        KEPT="${KEPT}${ITEM}"$'\n'
        HAS_KEPT=1
      fi
    done
  fi

  if [ "${HAS_KEPT}" -eq 1 ]; then
    printf '%s' "${KEPT}" | awk 'NF' | sort -u
  else
    printf '%s\n' ${NEW_LIST} | awk 'NF' | sort -u
  fi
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

  if [ -n "${ALL_KO}" ]; then
    resolveModuleDepsFromDir "${UNPATH}" ${ALL_KO}
  fi
  rm -rf "${UNPATH}"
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
      if moduleInList "${D:+${D}/}$(basename "${M}" .ko)" "${MLIST}"; then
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
  local PLATFORM=${1}
  local PKVER=${2}
  local KONAME=${3}

  if [ -z "${PLATFORM}" ] || [ -z "${PKVER}" ] || [ -z "${KONAME}" ]; then
    echo ""
    return 1
  fi

  UNPATH="${TMP_PATH}/modules"
  unpackModules "${PLATFORM}" "${PKVER}" "${UNPATH}"
  resolveModuleDepsFromDir "${UNPATH}" "${KONAME}"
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
# Resolve Realtek NIC driver conflicts by appending conflicting in-tree/alt
# drivers to modprobe.blacklist when the dedicated driver is selected:
# - r8168 vs r8169_lk (10ec:8168/8161/2600/2502)
# - r8169 vs r8169_lk (10ec:8169/8167, 1186:4302)
# - r8125/r8126/r8127 vs r8169 (preventing 5.10 in-tree r8169 hijack)
# 1 - current comma-separated blacklist
# 2 - selected module names (newline or space separated)
# 3 - host PCI network vendor:device IDs (newline or space separated)
function resolveRealtekModBlacklist() {
  local CURRENT="${1:-}"
  local SELECTED="${2:-}"
  local PCI_IDS="${3:-}"
  local HAS_R8168_MOD=0
  local HAS_R8169_MOD=0
  local HAS_R8125_MOD=0
  local HAS_R8126_MOD=0
  local HAS_R8127_MOD=0
  local HAS_R8168_NIC=0
  local HAS_R8169_LK_ONLY=0
  local HAS_R8169_ONLY=0
  local HAS_R8125_NIC=0
  local HAS_R8126_NIC=0
  local HAS_R8127_NIC=0
  local ITEM

  for ITEM in ${SELECTED}; do
    case "${ITEM}" in
      r8168) HAS_R8168_MOD=1 ;;
      r8169) HAS_R8169_MOD=1 ;;
      r8125) HAS_R8125_MOD=1 ;;
      r8126) HAS_R8126_MOD=1 ;;
      r8127) HAS_R8127_MOD=1 ;;
    esac
  done

  PCI_IDS="$(printf '%s' "${PCI_IDS}" | tr '[:upper:]' '[:lower:]')"
  for ITEM in ${PCI_IDS}; do
    case "${ITEM}" in
      10ec:8168|10ec:8161|10ec:2600|10ec:2502)
        HAS_R8168_NIC=1
        ;;
      10ec:8136|16ec:0116|1259:c107|0001:8168|10ff:8168)
        HAS_R8169_LK_ONLY=1
        ;;
      10ec:8169|10ec:8167|1186:4302)
        HAS_R8169_ONLY=1
        ;;
      10ec:8125|10ec:3000|10ec:8162|10ec:9151)
        HAS_R8125_NIC=1
        ;;
      10ec:8126|10ec:5000)
        HAS_R8126_NIC=1
        ;;
      10ec:8127|10ec:0e10)
        HAS_R8127_NIC=1
        ;;
    esac
  done

  if [ "${HAS_R8168_MOD}" -eq 1 ] && [ "${HAS_R8168_NIC}" -eq 1 ] && [ "${HAS_R8169_LK_ONLY}" -eq 0 ]; then
    CURRENT="$(mergeModBlacklist "${CURRENT}" "r8169_lk")"
  fi

  if [ "${HAS_R8169_MOD}" -eq 1 ] && [ "${HAS_R8169_ONLY}" -eq 1 ] && [ "${HAS_R8169_LK_ONLY}" -eq 0 ]; then
    if [ "${HAS_R8168_NIC}" -eq 0 ] || [ "${HAS_R8168_MOD}" -eq 1 ]; then
      CURRENT="$(mergeModBlacklist "${CURRENT}" "r8169_lk")"
    fi
  fi

  if { [ "${HAS_R8125_MOD}" -eq 1 ] && [ "${HAS_R8125_NIC}" -eq 1 ]; } \
    || { [ "${HAS_R8126_MOD}" -eq 1 ] && [ "${HAS_R8126_NIC}" -eq 1 ]; } \
    || { [ "${HAS_R8127_MOD}" -eq 1 ] && [ "${HAS_R8127_NIC}" -eq 1 ]; }; then
    if [ "${HAS_R8169_ONLY}" -eq 0 ] && [ "${HAS_R8169_LK_ONLY}" -eq 0 ]; then
      if [ "${HAS_R8168_NIC}" -eq 0 ] || [ "${HAS_R8168_MOD}" -eq 1 ]; then
        CURRENT="$(mergeModBlacklist "${CURRENT}" "r8169")"
      fi
    fi
  fi

  printf '%s\n' "${CURRENT}"
}
