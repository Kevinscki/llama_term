#!/usr/bin/env bash
#
# kernel-fix.sh - Debian / Parrot kernel inventory and GRUB recovery helper
# No third-party dependencies. Run as root: sudo bash kernel-fix.sh
#
# Safety policy:
#   - Never removes or purges kernels.
#   - Never reboots automatically.
#   - Makes backups before changing GRUB configuration.
#   - One-time switching uses grub-reboot.
#   - Persistent anchoring uses GRUB's saved_entry mechanism.
#
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

VERSION="0.1.0"
STATE_DIR="/var/lib/kernel-fix"
BACKUP_DIR="${STATE_DIR}/backups"
ANCHOR_STATE="${STATE_DIR}/anchor-state"
GRUB_DEFAULT_FILE="/etc/default/grub"
GRUB_CFG="/boot/grub/grub.cfg"
GRUB_ENV="/boot/grub/grubenv"
LOG_FILE="/var/log/kernel-fix.log"

RED=$'\033[31m'; YELLOW=$'\033[33m'; GREEN=$'\033[32m'
BLUE=$'\033[34m'; RESET=$'\033[0m'; BOLD=$'\033[1m'

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }
info() { printf '%s\n' "$*"; }
ok() { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*"; }
bad() { printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$*"; }
die() { bad "$*"; exit 1; }

need_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run with sudo: sudo bash $0"
}
confirm() {
    local answer
    read -r -p "$1 [y/N] " answer
    [[ "$answer" =~ ^([yY]|[yY][eE][sS])$ ]]
}
have() { command -v "$1" >/dev/null 2>&1; }

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot identify operating system."
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|parrot) ;;
        *) die "Unsupported distribution: ${ID:-unknown}. This build supports Debian and Parrot only." ;;
    esac
    ok "Supported OS: ${PRETTY_NAME:-$ID}"
}

init_dirs() {
    install -d -m 700 "$STATE_DIR" "$BACKUP_DIR"
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
}

version_sort() {
    # Input: newline-separated kernel release strings; output ascending Debian version order.
    sort -Vu
}

kernel_releases() {
    local f
    for f in /boot/vmlinuz-*; do
        [[ -e "$f" ]] || continue
        basename "$f" | sed 's/^vmlinuz-//'
    done | version_sort
}

kernel_package_for() {
    local rel="$1" pkg
    pkg=$(dpkg-query -S "/boot/vmlinuz-${rel}" 2>/dev/null | head -n1 | cut -d: -f1 || true)
    if [[ -z "$pkg" ]]; then
        pkg=$(dpkg-query -W -f='${binary:Package}\n' "linux-image-${rel}" 2>/dev/null | head -n1 || true)
    fi
    printf '%s' "$pkg"
}

package_status() {
    local pkg="$1"
    [[ -n "$pkg" ]] || { printf 'unknown'; return; }
    dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || printf 'not-installed'
}

package_install_date() {
    local pkg="$1" date_line
    [[ -n "$pkg" && -r /var/log/dpkg.log ]] || { printf 'unknown'; return; }
    date_line=$(zgrep -hE " (install|upgrade) ${pkg//./\\.}(:[^ ]+)? " /var/log/dpkg.log* 2>/dev/null \
        | tail -n1 | awk '{print $1}')
    [[ -n "$date_line" ]] && printf '%s' "$date_line" || printf 'unknown'
}

grub_entries() {
    [[ -r "$GRUB_CFG" ]] || return 0
    # Print menu title and entry ID from generated grub.cfg. IDs are the reliable selector.
    awk '
      /^[[:space:]]*menuentry[[:space:]]/ {
        line=$0
        title=line
        sub(/^[[:space:]]*menuentry[[:space:]]+/, "", title)
        sub(/[[:space:]]+\$menuentry_id_option.*/, "", title)
        gsub(/^'\''|'\''$/, "", title)
        id=""
        if (match(line, /--id[= ]+('\''[^'\'']+'\''|"[^"]+"|[^ ]+)/)) {
          id=substr(line, RSTART, RLENGTH)
          sub(/^.*--id[= ]+/, "", id)
          gsub(/^'\''|'\''|"$/, "", id)
        } else if (match(line, /\$menuentry_id_option[[:space:]]+('\''[^'\'']+'\''|"[^"]+")/)) {
          id=substr(line, RSTART, RLENGTH)
          sub(/^.*\$menuentry_id_option[[:space:]]+/, "", id)
          gsub(/^'\''|'\''|"$/, "", id)
        }
        if (id != "") print id "\t" title
      }' "$GRUB_CFG"
}

find_grub_id_for_kernel() {
    local rel="$1" line id title
    while IFS=$'\t' read -r id title; do
        [[ -n "$id" ]] || continue
        if [[ "$id" == *"$rel"* || "$title" == *"$rel"* ]]; then
            printf '%s\n' "$id"
            return 0
        fi
    done < <(grub_entries)
    return 1
}

show_kernels() {
    local running latest nminus rel pkg status date initrd modules grubid marker
    running=$(uname -r)
    mapfile -t releases < <(kernel_releases)
    ((${#releases[@]})) || { warn "No /boot/vmlinuz-* kernel images found."; return; }
    latest="${releases[-1]}"
    nminus=""
    ((${#releases[@]} >= 2)) && nminus="${releases[-2]}"

    printf '\n%sInstalled kernel images%s\n' "$BOLD" "$RESET"
    printf '%-3s %-24s %-13s %-13s %-10s %-10s %s\n' "#" "VERSION" "INSTALLED" "PACKAGE" "INITRAMFS" "MODULES" "GRUB"
    printf '%s\n' "------------------------------------------------------------------------------------------------"
    local i=0
    for rel in "${releases[@]}"; do
        ((i+=1))
        pkg=$(kernel_package_for "$rel")
        status=$(package_status "$pkg")
        date=$(package_install_date "$pkg")
        [[ -e "/boot/initrd.img-${rel}" ]] && initrd="present" || initrd="MISSING"
        [[ -d "/lib/modules/${rel}" ]] && modules="present" || modules="MISSING"
        grubid=$(find_grub_id_for_kernel "$rel" 2>/dev/null || true)
        [[ -n "$grubid" ]] && grub="found" || grub="not found"
        marker=""
        [[ "$rel" == "$running" ]] && marker="CURRENT"
        [[ -n "$nminus" && "$rel" == "$nminus" ]] && marker="${marker:+$marker,}N-1"
        [[ "$rel" == "$latest" ]] && marker="${marker:+$marker,}LATEST"
        printf '%-3s %-24s %-13s %-13s %-10s %-10s %s %s\n' \
            "$i" "$rel" "$date" "${status:0:13}" "$initrd" "$modules" "$grub" "$marker"
    done
    printf '\nRunning kernel: %s\nLatest image:   %s\nN-1 image:      %s\n' \
        "$running" "$latest" "${nminus:-not available}"
    if [[ -r "$GRUB_ENV" ]] && have grub-editenv; then
        printf 'GRUB environment: '
        grub-editenv "$GRUB_ENV" list 2>/dev/null | grep '^saved_entry=' || printf 'no saved_entry\n'
    fi
}

health_check() {
    local running rel pkg status
    running=$(uname -r)
    printf '\n%sSystem health checks%s\n' "$BOLD" "$RESET"
    [[ -s "$GRUB_CFG" ]] && ok "GRUB configuration exists" || bad "GRUB configuration missing/empty"
    [[ -d "/lib/modules/${running}" ]] && ok "Running kernel modules directory exists" || bad "Running kernel modules directory missing"
    [[ -e "/boot/vmlinuz-${running}" ]] && ok "Running kernel image exists in /boot" || warn "Running kernel image not found in /boot"
    [[ -e "/boot/initrd.img-${running}" ]] && ok "Running kernel initramfs exists" || warn "Running kernel initramfs missing"
    if have dpkg; then
        if [[ -z "$(dpkg --audit 2>/dev/null)" ]]; then ok "dpkg reports no partially configured packages"; else warn "dpkg reports package configuration problems (see dpkg --audit)"; fi
    fi
    if have dkms; then
        printf '\nDKMS status:\n'
        dkms status 2>&1 | sed 's/^/  /' || true
    else
        info "DKMS is not installed; skipping DKMS check."
    fi
    printf '\nRecent kernel errors from this boot:\n'
    if have journalctl; then
        journalctl -b -k -p err..alert --no-pager -n 35 2>/dev/null || true
    else
        info "journalctl unavailable."
    fi
    printf '\nPrevious boot kernel errors (if persistent journal exists):\n'
    if have journalctl; then
        journalctl -b -1 -k -p err..alert --no-pager -n 35 2>/dev/null || true
    fi
}

system_snapshot() {
    local stamp out
    stamp=$(date '+%Y%m%d-%H%M%S')
    out="${BACKUP_DIR}/diagnostics-${stamp}.txt"
    {
        echo "kernel-fix $VERSION diagnostic snapshot"
        date -Is
        echo; echo "=== OS ==="; cat /etc/os-release
        echo; echo "=== RUNNING KERNEL ==="; uname -a
        echo; echo "=== CPU ==="; lscpu
        echo; echo "=== KERNEL IMAGES ==="; ls -lh /boot/vmlinuz-* /boot/initrd.img-* 2>&1
        echo; echo "=== MODULE DIRECTORIES ==="; ls -ld /lib/modules/* 2>&1
        echo; echo "=== DKMS ==="; dkms status 2>&1 || true
        echo; echo "=== DPKG AUDIT ==="; dpkg --audit 2>&1 || true
        echo; echo "=== MOUNTS ==="; findmnt
        echo; echo "=== DISK SPACE ==="; df -hT
        echo; echo "=== CURRENT BOOT KERNEL ERRORS ==="; journalctl -b -k -p err..alert --no-pager 2>&1 || true
        echo; echo "=== PREVIOUS BOOT KERNEL ERRORS ==="; journalctl -b -1 -k -p err..alert --no-pager 2>&1 || true
        echo; echo "=== APT HISTORY ==="; tail -n 150 /var/log/apt/history.log 2>&1 || true
        echo; echo "=== DPKG LOG ==="; tail -n 200 /var/log/dpkg.log 2>&1 || true
    } > "$out"
    chmod 600 "$out"
    ok "Diagnostic report saved: $out"
}

backup_grub_state() {
    local stamp dest
    stamp=$(date '+%Y%m%d-%H%M%S')
    dest="${BACKUP_DIR}/grub-before-${stamp}"
    install -d -m 700 "$dest"
    [[ -f "$GRUB_DEFAULT_FILE" ]] && cp -a "$GRUB_DEFAULT_FILE" "$dest/grub.default"
    [[ -f "$GRUB_ENV" ]] && cp -a "$GRUB_ENV" "$dest/grubenv"
    printf '%s\n' "$dest"
}

grub_update() {
    have update-grub || die "update-grub not found."
    update-grub
    [[ -s "$GRUB_CFG" ]] || die "GRUB configuration was not generated."
}

select_kernel() {
    local rel id
    mapfile -t releases < <(kernel_releases)
    ((${#releases[@]})) || die "No installed kernel images found."
    show_kernels
    read -r -p "Enter exact kernel release to select: " rel
    [[ " ${releases[*]} " == *" ${rel} "* ]] || die "That release is not in the installed kernel image list."
    [[ -e "/boot/initrd.img-${rel}" ]] || die "Refusing: initramfs for ${rel} is missing."
    [[ -d "/lib/modules/${rel}" ]] || die "Refusing: modules for ${rel} are missing."
    id=$(find_grub_id_for_kernel "$rel" 2>/dev/null || true)
    [[ -n "$id" ]] || die "Cannot identify an exact GRUB menuentry ID for ${rel}. No changes made."
    printf '%s\n' "$rel" "$id"
}

switch_once() {
    local rel id
    mapfile -t selected < <(select_kernel)
    rel="${selected[0]}"; id="${selected[1]}"
    have grub-reboot || die "grub-reboot not found."
    have grub-editenv || die "grub-editenv not found."
    info "One-time target: $rel"
    info "GRUB entry ID: $id"
    warn "This schedules one boot only. It does not change the persistent default."
    confirm "Schedule this kernel for the next boot?" || return 0
    grub-reboot "$id"
    grub-editenv "$GRUB_ENV" list | grep -F "next_entry=${id}" >/dev/null \
        || die "Could not verify next_entry in GRUB environment. Check firmware/GRUB configuration."
    ok "Next boot scheduled for $rel. Reboot manually when ready."
    log "Scheduled one-time boot: $rel ($id)"
}

read_grub_var() {
    local key="$1"
    awk -v key="$key" '
      $0 ~ "^[[:space:]]*" key "=" {
        sub("^[[:space:]]*" key "=", "")
        gsub(/^'\''|'\''$/, "")
        print
        exit
      }' "$GRUB_DEFAULT_FILE" 2>/dev/null
}

anchor_kernel() {
    local rel id backup original_default original_saved
    [[ ! -e "$ANCHOR_STATE" ]] || die "An anchor is already recorded. Unanchor it before creating another."
    select_kernel
    rel="$SELECTED_RELEASE"; id="$SELECTED_GRUB_ID"
    have grub-set-default || die "grub-set-default not found."
    have grub-editenv || die "grub-editenv not found."
    [[ -w /boot/grub ]] || die "/boot/grub is not writable."
    backup=$(backup_grub_state)
    original_default=$(read_grub_var GRUB_DEFAULT)
    original_saved=$(grub-editenv "$GRUB_ENV" list 2>/dev/null | sed -n 's/^saved_entry=//p' | head -n1)
    {
        printf 'target_release=%s\n' "$rel"
        printf 'target_id=%s\n' "$id"
        printf 'backup_dir=%s\n' "$backup"
        printf 'original_default=%s\n' "$original_default"
        printf 'original_saved=%s\n' "$original_saved"
        printf 'created_at=%s\n' "$(date -Is)"
    } > "${ANCHOR_STATE}.tmp"
    chmod 600 "${ANCHOR_STATE}.tmp"
    mv "${ANCHOR_STATE}.tmp" "$ANCHOR_STATE"

    info "This will make $rel the persistent GRUB default."
    warn "New kernels may still install, but should not replace this saved default."
    warn "This does NOT prevent package tools or autoremove from removing the anchored kernel."
    confirm "Apply persistent kernel anchor?" || { rm -f "$ANCHOR_STATE"; return 0; }

    cp -a "$GRUB_DEFAULT_FILE" "${backup}/grub.default.pre-anchor"
    if grep -q '^[[:space:]]*GRUB_DEFAULT=' "$GRUB_DEFAULT_FILE"; then
        sed -i 's/^[[:space:]]*GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' "$GRUB_DEFAULT_FILE"
    else
        printf '\nGRUB_DEFAULT=saved\n' >> "$GRUB_DEFAULT_FILE"
    fi
    if grep -q '^[[:space:]]*GRUB_SAVEDEFAULT=' "$GRUB_DEFAULT_FILE"; then
        sed -i 's/^[[:space:]]*GRUB_SAVEDEFAULT=.*/GRUB_SAVEDEFAULT=false/' "$GRUB_DEFAULT_FILE"
    else
        printf 'GRUB_SAVEDEFAULT=false\n' >> "$GRUB_DEFAULT_FILE"
    fi

    if ! grub_update; then
        cp -a "${backup}/grub.default.pre-anchor" "$GRUB_DEFAULT_FILE"
        update-grub || true
        rm -f "$ANCHOR_STATE"
        die "GRUB update failed. Original configuration restored where possible."
    fi
    grub-set-default "$id"
    grub-editenv "$GRUB_ENV" list | grep -F "saved_entry=${id}" >/dev/null \
        || die "Anchor verification failed. State and backup retained; inspect GRUB manually."
    ok "Anchored $rel as persistent GRUB default."
    log "Anchored kernel: $rel ($id)"
}

unanchor_kernel() {
    local backup original_saved original_default
    [[ -f "$ANCHOR_STATE" ]] || die "No kernel-fix anchor state found."
    # shellcheck disable=SC1090
    source "$ANCHOR_STATE"
    backup="${backup_dir:-}"
    [[ -n "$backup" && -f "${backup}/grub.default.pre-anchor" ]] \
        || die "Original GRUB configuration backup is missing. Refusing to guess."
    original_saved="${original_saved:-}"
    original_default="${original_default:-}"
    warn "This restores the GRUB configuration captured before kernel-fix anchored the kernel."
    confirm "Restore the original GRUB default and saved entry?" || return 0

    cp -a "${backup}/grub.default.pre-anchor" "$GRUB_DEFAULT_FILE"
    if ! grub_update; then
        bad "Could not regenerate GRUB configuration. Backup retained; anchor state retained."
        return 1
    fi
    if [[ -n "$original_saved" ]]; then
        grub-set-default "$original_saved"
        grub-editenv "$GRUB_ENV" list | grep -F "saved_entry=${original_saved}" >/dev/null \
            || die "Original saved entry could not be verified."
    else
        grub-editenv "$GRUB_ENV" unset saved_entry
    fi
    rm -f "$ANCHOR_STATE"
    ok "Original GRUB configuration/default restored."
    log "Unanchored; restored pre-anchor GRUB default."
}

performance_snapshot() {
    printf '\n%sPerformance / boot snapshot%s\n' "$BOLD" "$RESET"
    printf 'Kernel: '; uname -r
    if have systemd-analyze; then systemd-analyze time 2>&1 || true; fi
    printf '\nCPU frequency scaling:\n'
    for f in /sys/devices/system/cpu/cpu0/cpufreq/scaling_{driver,governor,min_freq,max_freq}; do
        [[ -r "$f" ]] && printf '  %s: %s\n' "$(basename "$f")" "$(cat "$f")"
    done
    printf '\nKernel command line:\n'; cat /proc/cmdline
    printf '\nRecent kernel warnings/errors:\n'
    journalctl -b -k -p warning..alert --no-pager -n 80 2>/dev/null || true
    printf '\nDisk usage:\n'; df -hT / /boot 2>/dev/null || df -hT
}

repair_menu() {
    local choice
    while true; do
        cat <<'MENU'

Repair actions (each requires confirmation)
  1) Rebuild initramfs for a selected installed kernel
  2) Reconfigure pending dpkg packages
  3) Rebuild DKMS modules for a selected installed kernel
  4) Regenerate GRUB configuration
  0) Back
MENU
        read -r -p "Choose: " choice
        case "$choice" in
            1)
                mapfile -t releases < <(kernel_releases)
                show_kernels
                read -r -p "Exact kernel release: " rel
                [[ " ${releases[*]} " == *" ${rel} "* ]] || { warn "Unknown release."; continue; }
                have update-initramfs || { warn "update-initramfs unavailable."; continue; }
                confirm "Run update-initramfs -u -k '$rel'?" && update-initramfs -u -k "$rel"
                ;;
            2)
                have dpkg || { warn "dpkg unavailable."; continue; }
                confirm "Run dpkg --configure -a?" && dpkg --configure -a
                ;;
            3)
                have dkms || { warn "DKMS is not installed."; continue; }
                mapfile -t releases < <(kernel_releases)
                show_kernels
                read -r -p "Exact kernel release: " rel
                [[ " ${releases[*]} " == *" ${rel} "* ]] || { warn "Unknown release."; continue; }
                confirm "Run dkms autoinstall -k '$rel'?" && dkms autoinstall -k "$rel"
                ;;
            4)
                confirm "Run update-grub?" && grub_update
                ;;
            0) return ;;
            *) warn "Invalid choice." ;;
        esac
    done
}

main_menu() {
    local choice
    while true; do
        printf '\n%s%s kernel-fix.sh v%s %s\n' "$BOLD" "$BLUE" "$VERSION" "$RESET"
        printf 'Running kernel: %s\n' "$(uname -r)"
        if [[ -f "$ANCHOR_STATE" ]]; then
            # shellcheck disable=SC1090
            source "$ANCHOR_STATE"
            printf '%sAnchored: %s%s\n' "$GREEN" "${target_release:-unknown}" "$RESET"
        fi
        cat <<'MENU'
  1) List all installed kernels (latest / N-1 / current)
  2) Kernel health checks
  3) Performance and boot snapshot
  4) Export full diagnostic report
  5) Switch kernel for next boot (one-time)
  6) Anchor selected kernel (persistent GRUB default)
  7) Unanchor (restore original pre-anchor GRUB default)
  8) Interactive repair actions
  0) Exit
MENU
        read -r -p "Choose: " choice
        case "$choice" in
            1) show_kernels ;;
            2) health_check ;;
            3) performance_snapshot ;;
            4) system_snapshot ;;
            5) switch_once ;;
            6) anchor_kernel ;;
            7) unanchor_kernel ;;
            8) repair_menu ;;
            0) exit 0 ;;
            *) warn "Invalid choice." ;;
        esac
    done
}

need_root
check_os
init_dirs
main_menu
