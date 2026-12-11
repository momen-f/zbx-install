# shellcheck shell=bash
# detect.sh — environment scan → DETECT_* variables + a report table.
#
# Contract:
#   inputs  : ${OS_RELEASE_FILE:-/etc/os-release} (override exists so bats can
#             inject fixtures), plus the live host (uname, /proc, df, systemctl,
#             ss, getenforce, systemd-detect-virt). DETECT_SKIP_NET=1 skips the
#             repo.zabbix.com probe (used by container smoke tests).
#   outputs : sets the DETECT_* globals (made readonly by detect_run) and, via
#             detect_report, prints the --detect-only table. Pure OS functions
#             (detect_os/family/supported) touch nothing but OS_RELEASE_FILE, so
#             they are unit-testable with fixtures.

# Offered Zabbix versions (§4) and their support tiers — every version choice
# keys off these two arrays plus the default below, kept in one block.
#
# Only GA releases are offered. 8.0 LTS was added once CI confirmed GA from a
# runner that can reach zabbix.com (the dev sandbox cannot): the lifecycle page
# https://www.zabbix.com/life_cycle_and_release_policy dates it 2026-11-05,
# /rn/rn8.0.0 is a FINAL release-notes page (no alpha/beta/rc in its title),
# and the download page says "8.0 LTS is out". Packages under
# repo.zabbix.com/zabbix/8.0/ are NOT the signal — they were staged there a
# year before GA, which is the trap this comment has always warned about.
#
# To add the next major: confirm it the same way, append it to both arrays,
# and only move ZBX_DEFAULT_VERSION once the real-install CI matrix has a
# green row for it. repo.sh probes both repo layouts, so no repo change is
# needed (8.0 is served from the "/release/" layout, like 7.4; 7.0 is flat).
readonly SUPPORTED_ZBX_VERSIONS=("7.0" "7.4" "8.0")
# The subset of the above that are Long Term Support releases (7.4 is a
# standard release). Drives the "LTS" vs "current stable" label (§9 rule 1),
# and is a set because more than one offered version can be LTS at once.
readonly ZBX_LTS_VERSIONS=("7.0" "8.0")
# The version the recommendation engine defaults to. Deliberately NOT the
# newest LTS: 8.0 installs end to end in CI (ubuntu 24.04 and rocky 9, both
# green 2026-11-08), but its frontend needs PHP >= 8.2, which Ubuntu 22.04
# (php8.1) and RHEL 8 (php 7.4) cannot provide from their own repos — there
# it would install cleanly and then refuse every request. 7.0 LTS runs on
# every supported distro and is supported to 2027-06-30; 8.0 stays opt-in via
# --zabbix-version 8.0, and the plan warns when the PHP floor cannot be met
# (plan_report_warnings). Revisit when the supported list drops those distros.
readonly ZBX_DEFAULT_VERSION="7.0"

# --- PHP: the frontend's floor vs what the distro can provide ------------------
# A Zabbix frontend enforces a PHP minimum at RUN time that its packages do not
# declare (see pkg_php_module_enable in pkg.sh for how that surfaced). These
# helpers let the plan warn BEFORE installing, and let pkg.sh pick a stream.
#
# _zbx_php_min_version MAJOR — the floor, by Zabbix major. Verified from the
# frontend's own refusal message; keep it in step when a major is added.
_zbx_php_min_version() {
  case "$1" in
    8.0) printf '8.2' ;;
    *) printf '8.0' ;;
  esac
}

# _ver_ge A B — true when version A >= B, compared as major.minor numbers.
_ver_ge() {
  local a_maj="${1%%.*}" b_maj="${2%%.*}" a_min b_min
  a_min="${1#*.}"
  a_min="${a_min%%.*}"
  b_min="${2#*.}"
  b_min="${b_min%%.*}"
  ((a_maj > b_maj)) && return 0
  ((a_maj < b_maj)) && return 1
  ((a_min >= b_min))
}

# _distro_php_ceiling — the newest PHP (major.minor) this OS can install from
# its OWN repositories, as plain packages or native module streams; empty when
# unknown. Third-party sources (Remi, the ondrej PPA) deliberately do not
# count: the installer never adds them, so it cannot assume them. Unknown stays
# empty rather than guessed, which suppresses the warning instead of crying
# wolf — SUSE is left out for exactly that reason.
_distro_php_ceiling() {
  case "$DETECT_FAMILY/$DETECT_OS_ID/$DETECT_OS_MAJOR" in
    debian/ubuntu/22) printf '8.1' ;; # jammy ships php8.1 only
    debian/ubuntu/24) printf '8.3' ;; # noble (CI real-install: php 8.3)
    debian/ubuntu/26) printf '8.5' ;; # resolute
    debian/debian/12) printf '8.2' ;; # bookworm
    debian/debian/13) printf '8.4' ;; # trixie
    rhel/amzn/*) printf '8.2' ;;      # AL2023 ships php8.2 packages (at least)
    rhel/*/8) printf '7.4' ;;         # AppStream tops out at php:7.4 (verified 2026-07-05)
    rhel/*/9) printf '8.3' ;;         # php:8.1/8.2/8.3 streams (CI, rocky 9, 2026-11-08)
    *) return 0 ;;
  esac
}

# --- DETECT_* defaults (keep set -u happy before/if a probe is skipped) ------
DETECT_OS_ID="" DETECT_OS_LIKE="" DETECT_OS_VERSION="" DETECT_OS_MAJOR=""
DETECT_OS_NAME="" DETECT_FAMILY="unknown" DETECT_SUPPORTED="no"
DETECT_PKGMGR="" DETECT_PKGMGR_OK="no" DETECT_ARCH="" DETECT_ARCH_OK="no"
DETECT_RAM_MB=0 DETECT_CPU=0 DETECT_DISK_VAR_GB=0 DETECT_DISK_ROOT_GB=0
DETECT_DISK_WARN="no" DETECT_DISK_OK="yes" DETECT_NET_OK="unknown" DETECT_ZBX_PRESENT="no"
DETECT_DB_PRESENT="none" DETECT_WEB_PRESENT="none" DETECT_SELINUX="absent"
DETECT_FIREWALL="none" DETECT_PORT_CONFLICTS="none" DETECT_VIRT="none"
DETECT_IS_CONTAINER="no" DETECT_FW_NOTE=""

# --- OS release parsing (pure) ----------------------------------------------
# _osr_get KEY FILE — echo the value of KEY, stripping surrounding quotes.
# Uses sed (not sourcing) so an untrusted os-release cannot execute anything.
_osr_get() {
  local key="$1" file="$2" val
  val="$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -n1)"
  val="${val%\"}"
  val="${val#\"}"
  printf '%s' "$val"
}

detect_os() {
  # macOS has no /etc/os-release; identify it by uname. ZBX_UNAME_S is an
  # override so the Linux fixture tests stay deterministic when the suite runs
  # on a Mac (matching the OS_RELEASE_FILE/MEMINFO_FILE test-seam pattern).
  local sys="${ZBX_UNAME_S:-$(uname -s 2>/dev/null || true)}"
  if [[ "$sys" == "Darwin" ]]; then
    DETECT_OS_ID="macos"
    DETECT_OS_LIKE="darwin"
    DETECT_OS_VERSION="$(sw_vers -productVersion 2>/dev/null || true)"
    DETECT_OS_MAJOR="${DETECT_OS_VERSION%%.*}"
    [[ -n "$DETECT_OS_MAJOR" ]] || DETECT_OS_MAJOR="0"
    DETECT_OS_NAME="macOS ${DETECT_OS_VERSION}"
    return 0
  fi
  local f="${OS_RELEASE_FILE:-/etc/os-release}"
  if [[ ! -r "$f" ]]; then
    DETECT_OS_ID="unknown"
    return 1
  fi
  DETECT_OS_ID="$(_osr_get ID "$f")"
  DETECT_OS_LIKE="$(_osr_get ID_LIKE "$f")"
  DETECT_OS_VERSION="$(_osr_get VERSION_ID "$f")"
  DETECT_OS_MAJOR="${DETECT_OS_VERSION%%.*}"
  DETECT_OS_NAME="$(_osr_get PRETTY_NAME "$f")"
  [[ -n "$DETECT_OS_ID" ]] || DETECT_OS_ID="unknown"
}

# _family_from_like — best-effort family from ID_LIKE tokens (§4 fallback).
_family_from_like() {
  case " $DETECT_OS_LIKE " in
    *debian*) echo debian ;;
    *rhel* | *fedora*) echo rhel ;;
    *suse*) echo suse ;;
    *) echo unknown ;;
  esac
}

detect_family() {
  case "$DETECT_OS_ID" in
    debian | ubuntu | raspbian) DETECT_FAMILY="debian" ;;
    rhel | centos | rocky | almalinux | ol | amzn | fedora) DETECT_FAMILY="rhel" ;;
    sles | opensuse-leap | opensuse | sled) DETECT_FAMILY="suse" ;;
    macos) DETECT_FAMILY="macos" ;;
    *) DETECT_FAMILY="$(_family_from_like)" ;;
  esac
}

# detect_supported — is this exact ID/version in the v1 support matrix (§4)?
detect_supported() {
  local v="$DETECT_OS_VERSION" m="$DETECT_OS_MAJOR" minor
  minor="${v#*.}"
  [[ "$minor" =~ ^[0-9]+$ ]] || minor=0
  DETECT_SUPPORTED="no"
  case "$DETECT_OS_ID" in
    debian) [[ "$m" == 12 || "$m" == 13 ]] && DETECT_SUPPORTED="yes" ;;
    ubuntu) [[ "$v" == 22.04 || "$v" == 24.04 || "$v" == 26.04 ]] && DETECT_SUPPORTED="yes" ;;
    rhel | centos | rocky | almalinux | ol) [[ "$m" == 8 || "$m" == 9 ]] && DETECT_SUPPORTED="yes" ;;
    amzn) [[ "$m" == 2023 ]] && DETECT_SUPPORTED="yes" ;;
    sles) [[ "$m" == 15 && "$minor" -ge 5 ]] && DETECT_SUPPORTED="yes" ;;
    opensuse-leap) [[ "$v" == 15.6 ]] && DETECT_SUPPORTED="yes" ;;
    macos) DETECT_SUPPORTED="yes" ;; # agent-only; any recent macOS (arch gate handles Intel, §4)
  esac
  return 0
}

# --- package manager (host) --------------------------------------------------
_pkgmgr_for_family() {
  case "$1" in
    debian) echo apt ;;
    rhel) echo dnf ;;
    suse) echo zypper ;;
    *) echo "" ;;
  esac
}

detect_pkgmgr() {
  if command -v apt-get >/dev/null 2>&1; then
    DETECT_PKGMGR="apt"
  elif command -v dnf >/dev/null 2>&1; then
    DETECT_PKGMGR="dnf"
  elif command -v zypper >/dev/null 2>&1; then
    DETECT_PKGMGR="zypper"
  fi
  [[ "$DETECT_PKGMGR" == "$(_pkgmgr_for_family "$DETECT_FAMILY")" && -n "$DETECT_PKGMGR" ]] &&
    DETECT_PKGMGR_OK="yes"
  return 0
}

# --- architecture (host, class is pure) -------------------------------------
# _arch_class ARCH — yes (supported), maybe (repo-dependent, §15.10), or no.
# aarch64/arm64 is repo-dependent: Zabbix publishes arm packages only for some
# OS/version combos — detect_arch promotes the verified ones (Amazon Linux 2023)
# to "yes".
_arch_class() {
  case "$1" in
    x86_64 | amd64) echo yes ;;
    aarch64 | arm64) echo maybe ;;
    *) echo no ;;
  esac
}

# _arch_confirmed_for_os — true on OS/version combos where Zabbix is confirmed
# to publish arm packages, so a repo-dependent "maybe" arch can be promoted to
# a firm "yes" (§15.10; verified against repo.zabbix.com 2026-07). Reads the
# already-detected DETECT_OS_ID/DETECT_OS_MAJOR.
_arch_confirmed_for_os() {
  case "$DETECT_OS_ID" in
    amzn) [[ "$DETECT_OS_MAJOR" == 2023 ]] ;;
    *) return 1 ;;
  esac
}

detect_arch() {
  DETECT_ARCH="${ZBX_UNAME_M:-$(uname -m)}"
  # macOS: Zabbix ships 7.x agent binaries for arm64 only — the CDN's latest
  # listing (verified live via CI, 2026-07) has NO macos-amd64 artifacts in
  # any form, so Intel Macs cannot be supported (§4).
  if [[ "$DETECT_OS_ID" == "macos" ]]; then
    case "$DETECT_ARCH" in
      arm64) DETECT_ARCH_OK="yes" ;;
      *) DETECT_ARCH_OK="no" ;;
    esac
    return 0
  fi
  DETECT_ARCH_OK="$(_arch_class "$DETECT_ARCH")"
  # §15.10: on the verified combos, aarch64/arm64 is first-class rather than
  # a repo-probe gamble.
  if [[ "$DETECT_ARCH_OK" == "maybe" ]] && _arch_confirmed_for_os; then
    DETECT_ARCH_OK="yes"
  fi
  return 0
}

# --- hardware / disk (host) --------------------------------------------------
detect_hw() {
  if [[ "$DETECT_OS_ID" == "macos" ]]; then
    # Darwin has no /proc and no nproc; sysctl carries the same two facts.
    local bytes ncpu
    bytes="$(sysctl -n hw.memsize 2>/dev/null || true)"
    [[ "$bytes" =~ ^[0-9]+$ ]] && DETECT_RAM_MB=$((bytes / 1024 / 1024))
    ncpu="$(sysctl -n hw.logicalcpu 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || true)"
    [[ "$ncpu" =~ ^[0-9]+$ ]] && DETECT_CPU="$ncpu"
    : "${DETECT_RAM_MB:=0}" "${DETECT_CPU:=0}"
    return 0
  fi
  # MEMINFO_FILE override exists for bats fixtures, same spirit as
  # OS_RELEASE_FILE (§8).
  local mi="${MEMINFO_FILE:-/proc/meminfo}"
  if [[ -r "$mi" ]]; then
    DETECT_RAM_MB="$(awk '/^MemTotal:/ {print int($2/1024); exit}' "$mi")"
  fi
  if command -v nproc >/dev/null 2>&1; then
    DETECT_CPU="$(nproc)"
  elif [[ -r /proc/cpuinfo ]]; then
    DETECT_CPU="$(grep -c '^processor' /proc/cpuinfo)"
  fi
  : "${DETECT_RAM_MB:=0}" "${DETECT_CPU:=0}"
}

# _disk_avail_gb PATH — GiB available, or "" when df cannot answer. Keyed off
# the "Available" column by position from the END of the row ($(NF-2)), not
# $4: BSD df wraps a long device name onto its own line, which shifts the
# fields on GNU df and makes a fixed $4 read the wrong column.
_disk_avail_gb() {
  # `|| true`: df can fail outright (a restricted container, an unreadable
  # mount table). A nice-to-have probe must never abort the install through
  # the ERR trap — the caller reads empty output as "could not measure".
  df -Pk "$1" 2>/dev/null |
    awk 'NR>1 && NF>=4 {print int($(NF-2)/1024/1024); exit}' || true
}

detect_disk() {
  DETECT_DISK_VAR_GB="$(_disk_avail_gb /var)"
  DETECT_DISK_ROOT_GB="$(_disk_avail_gb /)"
  # Empty means df could not answer. Report that rather than printing 0 as
  # though it had been measured, and never raise a low-disk warning against a
  # number that was never read.
  if [[ -z "$DETECT_DISK_VAR_GB" && -z "$DETECT_DISK_ROOT_GB" ]]; then
    DETECT_DISK_OK="no"
  fi
  : "${DETECT_DISK_VAR_GB:=0}" "${DETECT_DISK_ROOT_GB:=0}"
  if [[ "$DETECT_DISK_OK" == "yes" ]] && ((DETECT_DISK_VAR_GB < 10)); then
    DETECT_DISK_WARN="yes"
  fi
  return 0
}

# --- network (host) — probe repo.zabbix.com reachability (§8) ----------------
detect_network() {
  local url="https://repo.zabbix.com/"
  if [[ "${DETECT_SKIP_NET:-0}" == "1" ]]; then
    DETECT_NET_OK="skipped"
    return 0
  fi
  if command -v curl >/dev/null 2>&1; then
    if curl -sI --max-time 8 "$url" >/dev/null 2>&1; then
      DETECT_NET_OK="yes"
    else
      DETECT_NET_OK="no"
    fi
  elif command -v wget >/dev/null 2>&1; then
    if wget -q --spider --timeout=8 "$url"; then
      DETECT_NET_OK="yes"
    else
      DETECT_NET_OK="no"
    fi
  else
    DETECT_NET_OK="no"
  fi
}

# --- existing Zabbix / DB / web (host) --------------------------------------
detect_existing() {
  if systemctl list-unit-files 'zabbix*' 2>/dev/null | grep -q '^zabbix' ||
    command -v zabbix_server >/dev/null 2>&1 ||
    command -v zabbix_agent2 >/dev/null 2>&1; then
    DETECT_ZBX_PRESENT="yes"
  fi

  local dbs=()
  command -v mariadb >/dev/null 2>&1 && dbs+=("mariadb")
  command -v mysql >/dev/null 2>&1 && dbs+=("mysql")
  command -v psql >/dev/null 2>&1 && dbs+=("pgsql")
  if ((${#dbs[@]})); then
    local IFS=,
    DETECT_DB_PRESENT="${dbs[*]}"
  fi

  local webs=()
  if command -v httpd >/dev/null 2>&1 || command -v apache2 >/dev/null 2>&1; then
    webs+=("apache")
  fi
  command -v nginx >/dev/null 2>&1 && webs+=("nginx")
  if ((${#webs[@]})); then
    local IFS=,
    DETECT_WEB_PRESENT="${webs[*]}"
  fi
  return 0
}

# --- SELinux / firewall / ports / virt (host) --------------------------------
detect_selinux() {
  if command -v getenforce >/dev/null 2>&1; then
    DETECT_SELINUX="$(getenforce 2>/dev/null | tr '[:upper:]' '[:lower:]')"
    : "${DETECT_SELINUX:=absent}"
  fi
}

detect_firewall() {
  if systemctl is-active --quiet firewalld 2>/dev/null; then
    DETECT_FIREWALL="firewalld"
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi 'status: active'; then
    DETECT_FIREWALL="ufw"
  else
    DETECT_FIREWALL="none"
    # Ubuntu ships ufw installed but inactive — treat as none, mention it in
    # the plan (§15.6).
    if command -v ufw >/dev/null 2>&1; then
      DETECT_FW_NOTE="ufw installed but inactive"
    fi
  fi
}

# _port_listening PORT — true when something is listening on it. ss on Linux;
# lsof on macOS, which has no ss (os_macos.sh's health check uses lsof too).
_port_listening() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltnH "sport = :$1" 2>/dev/null | grep -q .
  else
    lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
  fi
}

detect_ports() {
  if ! command -v ss >/dev/null 2>&1 && ! command -v lsof >/dev/null 2>&1; then
    DETECT_PORT_CONFLICTS="unknown"
    return 0
  fi
  local conflicts=() p
  # 3306/5432 are always scanned (cheap); §8 only wants a warning surfaced
  # when that DB engine is actually being newly installed, which is decided
  # later (recommend.sh) — plan_port_warnings does that filtering.
  for p in 80 443 10050 10051 3306 5432; do
    if _port_listening "$p"; then
      conflicts+=("$p")
    fi
  done
  if ((${#conflicts[@]})); then
    local IFS=,
    DETECT_PORT_CONFLICTS="${conflicts[*]}"
  else
    DETECT_PORT_CONFLICTS="none"
  fi
}

detect_virt() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    DETECT_VIRT="$(systemd-detect-virt 2>/dev/null || echo none)"
    : "${DETECT_VIRT:=none}"
    if systemd-detect-virt --container >/dev/null 2>&1; then
      DETECT_IS_CONTAINER="yes"
    fi
  fi
}

# --- orchestration -----------------------------------------------------------
detect_run() {
  detect_os || true
  detect_family
  detect_supported
  detect_arch
  if [[ "$DETECT_OS_ID" == "macos" ]]; then
    # macOS is agent-only: the classic zabbix_agentd from a signed .pkg, no
    # apt/dnf/systemd/SELinux/firewalld and no ss. Those Linux-only probes stay
    # skipped — but RAM, CPU, disk, listening ports and an existing agent are
    # real, measurable facts here. Leaving them at their initialized defaults
    # printed "0 MB / 0 vCPU", "0 GiB free" and "Existing Zabbix: no" as if
    # they had been measured; the report has no way to render "not measured"
    # differently from "measured as zero", so it stated falsehoods.
    DETECT_PKGMGR="pkg"
    DETECT_PKGMGR_OK="yes"
    detect_hw
    detect_disk
    # The .pkg leaves a receipt and /usr/local/sbin/zabbix_agentd; neither
    # `command -v` nor systemctl can see it (sudo's secure_path excludes
    # /usr/local/sbin), so test the receipt and the path directly. The rest of
    # detect_existing probes mysql/httpd/nginx, which are meaningless here —
    # and /usr/sbin/httpd ships with macOS, so it would report a web server on
    # a Mac that has never run one.
    if pkgutil --pkgs 2>/dev/null | grep -qi zabbix ||
      [[ -x /usr/local/sbin/zabbix_agentd ]]; then
      DETECT_ZBX_PRESENT="yes"
    fi
    detect_ports
    # socketfilterfw/pf are not probed; "none" would claim a fact we never
    # checked. Nothing on the macOS path consumes this (firewall.sh and the
    # recommend rows are behind the Linux flow).
    DETECT_FIREWALL="unknown"
  else
    detect_pkgmgr
    detect_hw
    detect_disk
    detect_network
    detect_existing
    detect_selinux
    detect_firewall
    detect_ports
    detect_virt
  fi
  # DETECT_NET_OK stays writable: the network error menu offers "retry", which
  # re-runs detect_network (§8, §14).
  readonly DETECT_OS_ID DETECT_OS_LIKE DETECT_OS_VERSION DETECT_OS_MAJOR \
    DETECT_OS_NAME DETECT_FAMILY DETECT_SUPPORTED DETECT_PKGMGR DETECT_PKGMGR_OK \
    DETECT_ARCH DETECT_ARCH_OK DETECT_RAM_MB DETECT_CPU DETECT_DISK_VAR_GB \
    DETECT_DISK_ROOT_GB DETECT_DISK_WARN DETECT_DISK_OK DETECT_ZBX_PRESENT \
    DETECT_DB_PRESENT DETECT_WEB_PRESENT DETECT_SELINUX DETECT_FIREWALL \
    DETECT_PORT_CONFLICTS DETECT_VIRT DETECT_IS_CONTAINER DETECT_FW_NOTE
  log INFO "detected: ${DETECT_OS_ID} ${DETECT_OS_VERSION} (${DETECT_FAMILY}), pkgmgr=${DETECT_PKGMGR}, arch=${DETECT_ARCH}, supported=${DETECT_SUPPORTED}"
}

detect_report() {
  # Global IFS is $'\n\t' (core.sh); use a space so array [*] joins render inline.
  local IFS=' '
  local sup_color="" arch_color="" disk_color="" net_color=""
  [[ "$DETECT_SUPPORTED" == "no" ]] && sup_color="$C_RED"
  [[ "$DETECT_ARCH_OK" == "no" ]] && arch_color="$C_RED"
  [[ "$DETECT_ARCH_OK" == "maybe" ]] && arch_color="$C_YELLOW"
  [[ "$DETECT_DISK_WARN" == "yes" ]] && disk_color="$C_YELLOW"
  [[ "$DETECT_NET_OK" == "no" ]] && net_color="$C_RED"

  printf '%sEnvironment report%s\n' "$C_BOLD" "$C_RESET"
  ui_row "OS:" "$DETECT_OS_NAME"
  ui_row "ID / version:" "${DETECT_OS_ID} / ${DETECT_OS_VERSION}"
  ui_row "Family:" "$DETECT_FAMILY"
  ui_row "Supported:" "$DETECT_SUPPORTED" "$sup_color"
  ui_row "Pkg manager:" "${DETECT_PKGMGR:-none} (ok=${DETECT_PKGMGR_OK})"
  ui_row "Arch:" "${DETECT_ARCH} (ok=${DETECT_ARCH_OK})" "$arch_color"
  ui_row "RAM / CPU:" "${DETECT_RAM_MB} MB / ${DETECT_CPU} vCPU"
  if [[ "$DETECT_DISK_OK" == "yes" ]]; then
    ui_row "Disk /var,/:" "${DETECT_DISK_VAR_GB},${DETECT_DISK_ROOT_GB} GiB free" "$disk_color"
  else
    ui_row "Disk /var,/:" "unknown (df gave no answer)"
  fi
  ui_row "Repo reachable:" "$DETECT_NET_OK" "$net_color"
  ui_row "Existing Zabbix:" "$DETECT_ZBX_PRESENT"
  ui_row "Existing DB:" "$DETECT_DB_PRESENT"
  ui_row "Existing web:" "$DETECT_WEB_PRESENT"
  ui_row "SELinux:" "$DETECT_SELINUX"
  ui_row "Firewall:" "${DETECT_FIREWALL}${DETECT_FW_NOTE:+ — $DETECT_FW_NOTE}"
  ui_row "Port conflicts:" "$DETECT_PORT_CONFLICTS"
  ui_row "Virtualization:" "${DETECT_VIRT} (container=${DETECT_IS_CONTAINER})"
  printf '  %-16s %s\n' "Zabbix offered:" "${SUPPORTED_ZBX_VERSIONS[*]}"

  [[ "$DETECT_IS_CONTAINER" == "yes" ]] &&
    printf '%s  note: container detected — systemd services may not work (§8, §15.12)%s\n' \
      "$C_YELLOW" "$C_RESET"
  return 0
}
