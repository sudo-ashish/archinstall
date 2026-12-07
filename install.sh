#!/usr/bin/env bash
set -euo pipefail

# --- Helpers ---
die() {
    printf '\n[ERROR] %s\n' "$*" >&2
    exit 1
}

info() {
    printf '\n==> %s\n' "$*"
}

cleanup() {
    rm -f /mnt/root/chroot-setup.sh 2>/dev/null || true
}
trap cleanup EXIT

check_host_deps() {
    local -A deps=(
        [lsblk]="util-linux"
        [blkid]="util-linux"
        [blockdev]="util-linux"
        [wipefs]="util-linux"
        [mount]="util-linux"
        [umount]="util-linux"
        [findmnt]="util-linux"
        [sgdisk]="gptfdisk"
        [mkfs.fat]="dosfstools"
        [mkfs.ext4]="e2fsprogs"
        [pacstrap]="arch-install-scripts"
        [genfstab]="arch-install-scripts"
        [arch-chroot]="arch-install-scripts"
        [pacman]="pacman"
        [udevadm]="systemd"
        [timedatectl]="systemd"
        [awk]="gawk"
        [grep]="grep"
        [curl]="curl"
    )

    local missing=()
    local cmd
    for cmd in "${!deps[@]}"; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd (package: ${deps[$cmd]})")
        fi
    done

    if ! command -v partprobe &>/dev/null && ! command -v partx &>/dev/null; then
        missing+=("partprobe or partx (package: parted or util-linux)")
    fi

    if (( ${#missing[@]} > 0 )); then
        printf '\n[ERROR] Missing required live-environment dependencies:\n' >&2
        printf '  - %s\n' "${missing[@]}" >&2
        exit 1
    fi
}

wait_for_iso_service() {
    local svc="$1"
    local waited=0
    while [[ "$(systemctl is-active "$svc" 2>/dev/null || true)" == "activating" ]]; do
        (( waited == 0 )) && info "Waiting for $svc to finish..."
        sleep 1
        (( ++waited ))
        if (( waited >= 60 )); then
            echo "Warning: $svc is still activating after 60s; continuing anyway."
            break
        fi
    done
}

reload_part_table() {
    local disk="$1"
    if command -v partprobe &>/dev/null; then
        partprobe "$disk"
    else
        partx -u "$disk"
    fi
    udevadm settle
}

get_part_prefix() {
    local disk="$1"
    if [[ "$disk" =~ (nvme|mmcblk|loop) ]]; then
        printf '%sp' "$disk"
    else
        printf '%s' "$disk"
    fi
}

get_next_partnum() {
    local disk="$1"
    sgdisk -p "$disk" | awk '/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+/ { if ($1 > max) max = $1 } END { print max + 1 }'
}

# --- Preflight Checks ---
(( EUID == 0 )) || die "Run this script as root from the Arch live ISO."
[[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode. Fix your BIOS settings before running this."
check_host_deps

if ! ping -c 1 -W 3 archlinux.org &>/dev/null && ! curl -fsI --connect-timeout 5 https://archlinux.org &>/dev/null; then
    die "No internet connection. Connect with iwctl/nmcli first."
fi

info "Syncing system clock via NTP..."
timedatectl set-ntp true
for _ in {1..15}; do
    [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)" == "yes" ]] && break
    sleep 1
done

wait_for_iso_service "pacman-init.service"
wait_for_iso_service "reflector.service"

# --- User Prompts ---
echo "=== Arch Linux Installer ==="
echo "1) Single Boot (WIPES the entire target disk)"
echo "2) Dual Boot with Windows (uses existing unallocated free space)"
read -rp "Choose install mode [1/2]: " MODE_CHOICE

case "$MODE_CHOICE" in
    1) MODE="single" ;;
    2) MODE="dual" ;;
    *) die "Invalid choice. Pick 1 or 2." ;;
esac

info "Available disks and partitions:"
lsblk -o NAME,SIZE,TYPE,FSTYPE,PARTTYPENAME,MOUNTPOINTS

echo ""
read -rp "Target disk (e.g., /dev/nvme0n1): " DISK
[[ -b "$DISK" ]] || die "Disk '$DISK' does not exist."

WIN_EFI=""
PRIORITIZE_ARCH="yes"
if [[ "$MODE" == "dual" ]]; then
    PTTYPE=$(blkid -o value -s PTTYPE "$DISK" 2>/dev/null || true)
    [[ "$PTTYPE" == "gpt" ]] || die "Dual boot auto-partitioning requires a GPT disk (found: '${PTTYPE:-none}')."

    read -rp "Windows EFI partition (e.g., /dev/nvme0n1p1): " WIN_EFI
    [[ -b "$WIN_EFI" ]] || die "Partition '$WIN_EFI' does not exist."

    START_SEC=$(sgdisk -F "$DISK" 2>/dev/null || echo 0)
    END_SEC=$(sgdisk -E "$DISK" 2>/dev/null || echo 0)
    SEC_SIZE=$(blockdev --getss "$DISK")
    if [[ ! "$START_SEC" =~ ^[0-9]+$ || ! "$END_SEC" =~ ^[0-9]+$ ]] || (( END_SEC <= START_SEC )); then
        die "No usable unallocated free space found on $DISK. Shrink Windows first."
    fi
    FREE_MIB=$(( (END_SEC - START_SEC + 1) * SEC_SIZE / 1024 / 1024 ))
    (( FREE_MIB >= 5120 )) || die "Only ${FREE_MIB} MiB of contiguous free space found. Free up more space in Windows first."
    info "Detected ~${FREE_MIB} MiB of unallocated space on $DISK."

    read -rp "Prioritize Arch Linux (GRUB) ahead of Windows in UEFI BootOrder? [Y/n]: " PRIO_CHOICE
    case "${PRIO_CHOICE:-Y}" in
        [Yy]|[Yy][Ee][Ss]) PRIORITIZE_ARCH="yes" ;;
        [Nn]|[Nn][Oo])     PRIORITIZE_ARCH="no" ;;
        *) die "Invalid choice. Answer y or n." ;;
    esac
fi

read -rp "Hostname: " HOSTNAME
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || die "Invalid hostname: '$HOSTNAME'."

read -rp "Username: " USERNAME
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid username: '$USERNAME'."

# --- Final Confirmation ---
echo ""
echo "================= SUMMARY ================="
echo "Mode:          $MODE"
echo "Target Disk:   $DISK"
[[ "$MODE" == "dual" ]] && echo "Windows EFI:   $WIN_EFI -> /mnt/winboot"
echo "Default Boot:  $( [[ "$PRIORITIZE_ARCH" == "yes" ]] && echo "Arch Linux (GRUB) first" || echo "Preserve existing order (append Arch)" )"
echo "Root FS:       ext4"
echo "Hostname:      $HOSTNAME"
echo "Username:      $USERNAME"
echo "Timezone:      Asia/Kolkata"
echo "==========================================="
if [[ "$MODE" == "single" ]]; then
    echo "WARNING: ALL DATA ON $DISK WILL BE DESTROYED."
else
    echo "WARNING: New 1G EFI + ext4 root partitions will be created in unallocated space on $DISK."
fi
read -rp "Type YES to proceed: " CONFIRM
[[ "$CONFIRM" == "YES" ]] || die "Aborted. Nothing was touched."

umount -R /mnt 2>/dev/null || true

# --- Partitioning ---
PART_PREFIX=$(get_part_prefix "$DISK")

if [[ "$MODE" == "single" ]]; then
    info "Wiping $DISK and creating 1G /boot + remaining /..."
    wipefs -af "$DISK"
    sgdisk --zap-all "$DISK"
    sgdisk -n 1:0:+1G -t 1:ef00 -c 1:"ARCH_EFI" "$DISK"
    sgdisk -n 2:0:0   -t 2:8300 -c 2:"ARCH_ROOT" "$DISK"
    BOOT_PART="${PART_PREFIX}1"
    ROOT_PART="${PART_PREFIX}2"
else
    info "Creating 1G /boot + remaining / in unallocated space on $DISK..."
    BOOT_NUM=$(get_next_partnum "$DISK")
    ROOT_NUM=$(( BOOT_NUM + 1 ))
    sgdisk -n "${BOOT_NUM}:0:+1G" -t "${BOOT_NUM}:ef00" -c "${BOOT_NUM}:ARCH_EFI" "$DISK"
    sgdisk -n "${ROOT_NUM}:0:0"   -t "${ROOT_NUM}:8300" -c "${ROOT_NUM}:ARCH_ROOT" "$DISK"
    BOOT_PART="${PART_PREFIX}${BOOT_NUM}"
    ROOT_PART="${PART_PREFIX}${ROOT_NUM}"
fi

reload_part_table "$DISK"

[[ -b "$BOOT_PART" && -b "$ROOT_PART" ]] || die "Created partitions ($BOOT_PART, $ROOT_PART) not found."
if [[ "$MODE" == "dual" ]] && [[ "$BOOT_PART" == "$WIN_EFI" || "$ROOT_PART" == "$WIN_EFI" ]]; then
    die "Safety trip: new partition path collides with Windows EFI ($WIN_EFI). Aborting before formatting."
fi

# --- Format & Mount ---
info "Formatting $BOOT_PART (FAT32) and $ROOT_PART (ext4)..."
mkfs.fat -F 32 "$BOOT_PART"
mkfs.ext4 -F "$ROOT_PART"

info "Mounting partitions..."
mount "$ROOT_PART" /mnt
mkdir -p /mnt/boot
mount "$BOOT_PART" /mnt/boot

if [[ "$MODE" == "dual" ]]; then
    mkdir -p /mnt/winboot
    mount "$WIN_EFI" /mnt/winboot
fi

# --- Refresh Keyring & Pacstrap ---
info "Refreshing archlinux-keyring on live ISO..."
pacman -Sy --noconfirm --needed archlinux-keyring

PKGS=(
    base base-devel linux linux-firmware
    e2fsprogs dosfstools
    git grub efibootmgr neovim networkmanager
    pipewire pipewire-alsa pipewire-pulse pipewire-jack wireplumber
    sudo sof-firmware
)

if grep -qi "AuthenticAMD" /proc/cpuinfo; then
    PKGS+=(amd-ucode)
elif grep -qi "GenuineIntel" /proc/cpuinfo; then
    PKGS+=(intel-ucode)
fi

if [[ "$MODE" == "dual" ]]; then
    PKGS+=(os-prober fuse3)
fi

info "Running pacstrap (${PKGS[*]})..."
pacstrap -K /mnt "${PKGS[@]}"

# --- fstab ---
info "Generating /mnt/etc/fstab..."
genfstab -U /mnt >> /mnt/etc/fstab
cat /mnt/etc/fstab

# --- Chroot Setup ---
cat <<'CHROOT_EOF' > /mnt/root/chroot-setup.sh
#!/usr/bin/env bash
set -euo pipefail

HOSTNAME="$1"
USERNAME="$2"
MODE="$3"
EXPECTED_DISK="$4"
EXPECTED_BOOT_PART="$5"
WIN_EFI="$6"
PRIORITIZE_ARCH="$7"

readonly GPT_ESP_TYPE_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
readonly BOOTLOADER_ID="GRUB"
readonly BOOT_LABEL="Arch Linux"
readonly EFI_LOADER_FS="/boot/EFI/${BOOTLOADER_ID}/grubx64.efi"
readonly EFI_LOADER_UEFI="\\EFI\\${BOOTLOADER_ID}\\grubx64.efi"
readonly EFI_LOADER_NORM="/efi/${BOOTLOADER_ID,,}/grubx64.efi"
readonly EFI_FALLBACK_FS="/boot/EFI/BOOT/BOOTX64.EFI"

ESP_DEV=""
ESP_DISK=""
ESP_PARTNUM=""
ESP_PARTUUID=""
WIN_EFI_PARTUUID=""
DELETED_BOOT_IDS=()

log() {
    printf '\n==> %s\n' "$*"
}

fail() {
    printf '\n[ERROR] %s\n' "$*" >&2
    exit 1
}

get_boot_order() {
    awk '/^BootOrder:[[:space:]]*/ { sub(/^BootOrder:[[:space:]]*/, ""); gsub(/[[:space:]]/, ""); print toupper($0); exit }'
}

list_boot_ids() {
    awk '/^Boot[0-9A-Fa-f]{4}[* ]/ { print toupper(substr($1, 5, 4)) }'
}

get_boot_entry_line() {
    local target_id="${1^^}"
    awk -v id="$target_id" 'toupper(substr($0, 1, 8)) == ("BOOT" id) && substr($0, 9, 1) ~ /[* ]/ { print; exit }'
}

extract_entry_label() {
    local line="$1"
    awk -v line="$line" 'BEGIN {
        rest = substr(line, 11)
        t = index(rest, "\t")
        if (t > 0) print substr(rest, 1, t - 1)
        else print rest
    }'
}

extract_entry_devpath_norm() {
    local line="$1"
    local raw
    raw=$(awk -v line="$line" 'BEGIN {
        t = index(line, "\t")
        if (t > 0) print substr(line, t + 1)
    }')
    printf '%s' "$raw" | tr '\\' '/' | tr '[:upper:]' '[:lower:]'
}

extract_entry_partuuid() {
    local devpath_norm="$1"
    awk -v dp="$devpath_norm" 'BEGIN {
        if (match(dp, /hd\([0-9]+,gpt,[0-9a-f-]+,/)) {
            seg = substr(dp, RSTART, RLENGTH)
            sub(/^hd\([0-9]+,gpt,/, "", seg)
            sub(/,$/, "", seg)
            print seg
        }
    }'
}

entry_matches_loader() {
    local devpath_norm="$1"
    local loader_norm="$2"
    local escaped="${loader_norm//./\\.}"
    local re="(file\(${escaped}\)|/${escaped})($|[[:space:]])"
    [[ "$devpath_norm" =~ $re ]]
}

is_windows_entry() {
    local label_lc="${1,,}"
    local devpath_norm="$2"
    [[ "$label_lc" == *windows* || "$devpath_norm" == *"/efi/microsoft/"* || "$devpath_norm" == *"bootmgfw.efi"* ]]
}

array_contains() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

detect_and_validate_esp() {
    log "Detecting and validating Arch EFI System Partition..."

    local raw_src expected_boot_canon expected_disk_canon esp_base esp_pkname esp_fstype esp_parttype
    raw_src=$(findmnt -no SOURCE /boot 2>/dev/null || true)
    [[ -n "$raw_src" ]] || fail "Nothing is mounted at /boot inside chroot."

    ESP_DEV=$(readlink -f "$raw_src")
    [[ -b "$ESP_DEV" ]] || fail "Resolved /boot device '$ESP_DEV' is not a block device."

    expected_boot_canon=$(readlink -f "$EXPECTED_BOOT_PART")
    [[ "$ESP_DEV" == "$expected_boot_canon" ]] || fail "/boot is mounted from '$ESP_DEV', expected '$expected_boot_canon'."

    esp_fstype=$(findmnt -no FSTYPE /boot 2>/dev/null || true)
    [[ "$esp_fstype" == "vfat" ]] || fail "/boot filesystem is '${esp_fstype:-unknown}', expected vfat (FAT32)."

    esp_pkname=$(lsblk -dn -o PKNAME "$ESP_DEV" 2>/dev/null | head -n1 | tr -d '[:space:]')
    [[ -n "$esp_pkname" ]] || fail "Unable to determine parent physical disk for '$ESP_DEV'."
    ESP_DISK=$(readlink -f "/dev/${esp_pkname}")
    [[ -b "$ESP_DISK" ]] || fail "Resolved parent disk '$ESP_DISK' is not a block device."

    expected_disk_canon=$(readlink -f "$EXPECTED_DISK")
    [[ "$ESP_DISK" == "$expected_disk_canon" ]] || fail "ESP '$ESP_DEV' belongs to disk '$ESP_DISK', expected '$expected_disk_canon'."

    esp_base=$(basename "$ESP_DEV")
    [[ -r "/sys/class/block/${esp_base}/partition" ]] || fail "Unable to read partition number from /sys/class/block/${esp_base}/partition."
    ESP_PARTNUM=$(tr -d '[:space:]' < "/sys/class/block/${esp_base}/partition")
    [[ "$ESP_PARTNUM" =~ ^[0-9]+$ ]] || fail "Invalid partition number '${ESP_PARTNUM}' for '$ESP_DEV'."

    ESP_PARTUUID=$(blkid -p -s PART_ENTRY_UUID -o value "$ESP_DEV" 2>/dev/null || lsblk -dn -o PARTUUID "$ESP_DEV" 2>/dev/null || true)
    ESP_PARTUUID="${ESP_PARTUUID,,}"
    [[ -n "$ESP_PARTUUID" ]] || fail "Unable to read GPT PARTUUID for '$ESP_DEV'."

    esp_parttype=$(blkid -p -s PART_ENTRY_TYPE -o value "$ESP_DEV" 2>/dev/null || lsblk -dn -o PARTTYPE "$ESP_DEV" 2>/dev/null || true)
    esp_parttype="${esp_parttype,,}"
    [[ "$esp_parttype" == "$GPT_ESP_TYPE_GUID" ]] || fail "'$ESP_DEV' is not a GPT EFI System Partition (PARTTYPE='${esp_parttype:-unknown}', expected '$GPT_ESP_TYPE_GUID')."

    if [[ "$MODE" == "dual" ]]; then
        local win_efi_canon
        win_efi_canon=$(readlink -f "$WIN_EFI")
        [[ "$ESP_DEV" != "$win_efi_canon" ]] || fail "Safety trip: Arch /boot ('$ESP_DEV') matches Windows EFI ('$win_efi_canon')."

        WIN_EFI_PARTUUID=$(blkid -p -s PART_ENTRY_UUID -o value "$win_efi_canon" 2>/dev/null || lsblk -dn -o PARTUUID "$win_efi_canon" 2>/dev/null || true)
        WIN_EFI_PARTUUID="${WIN_EFI_PARTUUID,,}"
        [[ -n "$WIN_EFI_PARTUUID" ]] || fail "Unable to read PARTUUID for Windows EFI '$win_efi_canon'."
        [[ "$ESP_PARTUUID" != "$WIN_EFI_PARTUUID" ]] || fail "Safety trip: Arch ESP PARTUUID matches Windows EFI PARTUUID ('$WIN_EFI_PARTUUID')."

        [[ ! -d /boot/EFI/Microsoft ]] || fail "Safety trip: /boot/EFI/Microsoft exists on Arch ESP '$ESP_DEV'. Refusing to overwrite Windows boot files."
    fi

    echo "  ESP Device:      $ESP_DEV"
    echo "  Physical Disk:   $ESP_DISK"
    echo "  Partition Num:   $ESP_PARTNUM"
    echo "  ESP PARTUUID:    $ESP_PARTUUID"
    echo "  ESP PARTTYPE:    $esp_parttype (EFI System Partition)"
    [[ "$MODE" == "dual" ]] && echo "  Windows ESP UUID: $WIN_EFI_PARTUUID (protected)"
}

install_grub_binaries() {
    log "Installing primary GRUB EFI binary (without mutating NVRAM)..."
    grub-install \
        --target=x86_64-efi \
        --efi-directory=/boot \
        --bootloader-id="$BOOTLOADER_ID" \
        --no-nvram

    [[ -s "$EFI_LOADER_FS" ]] || fail "Expected GRUB EFI executable missing or empty at '$EFI_LOADER_FS'."
    echo "  Primary EFI binary installed: $EFI_LOADER_FS"

    log "Installing fallback GRUB EFI binary (--removable) on Arch ESP..."
    [[ ! -d /boot/EFI/Microsoft ]] || fail "Safety trip: /boot/EFI/Microsoft detected before fallback install."
    grub-install \
        --target=x86_64-efi \
        --efi-directory=/boot \
        --removable \
        --no-nvram

    [[ -s "$EFI_FALLBACK_FS" ]] || fail "Fallback EFI executable missing or empty at '$EFI_FALLBACK_FS'."
    echo "  Fallback EFI binary installed: $EFI_FALLBACK_FS (Arch ESP only)"
}

cleanup_stale_and_duplicate_entries() {
    local efi_verbose="$1"
    log "Checking existing UEFI NVRAM entries for stale or duplicate Arch/GRUB records..."

    local all_partuuids=()
    local disk_partuuids=()
    local uuid
    while IFS= read -r uuid; do
        [[ -n "$uuid" ]] && all_partuuids+=("${uuid,,}")
    done < <(lsblk -rno PARTUUID 2>/dev/null || true)

    while IFS= read -r uuid; do
        [[ -n "$uuid" ]] && disk_partuuids+=("${uuid,,}")
    done < <(lsblk -rno PARTUUID "$ESP_DISK" 2>/dev/null || true)

    local id line label label_lc dp_norm entry_uuid reason
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        line=$(printf '%s\n' "$efi_verbose" | get_boot_entry_line "$id")
        [[ -n "$line" ]] || continue

        label=$(extract_entry_label "$line")
        label_lc="${label,,}"
        dp_norm=$(extract_entry_devpath_norm "$line")
        entry_uuid=$(extract_entry_partuuid "$dp_norm")

        # Never touch Windows Boot Manager entries
        if is_windows_entry "$label_lc" "$dp_norm"; then
            echo "  Preserving Windows entry: Boot${id} (${label})"
            continue
        fi

        # Only inspect entries belonging to Arch/GRUB
        if [[ "$label_lc" != "${BOOT_LABEL,,}" && "$label_lc" != "${BOOTLOADER_ID,,}" ]] && ! entry_matches_loader "$dp_norm" "$EFI_LOADER_NORM"; then
            continue
        fi

        reason=""
        if [[ -n "$entry_uuid" && "$entry_uuid" == "$ESP_PARTUUID" ]]; then
            reason="duplicate entry for current Arch ESP ($entry_uuid)"
        elif [[ -z "$entry_uuid" ]] || ! array_contains "$entry_uuid" "${all_partuuids[@]}"; then
            reason="stale entry referencing nonexistent PARTUUID (${entry_uuid:-none})"
        elif array_contains "$entry_uuid" "${disk_partuuids[@]}"; then
            if [[ "$MODE" == "dual" && "$entry_uuid" == "$WIN_EFI_PARTUUID" ]] && ! entry_matches_loader "$dp_norm" "$EFI_LOADER_NORM"; then
                echo "  Warning: Boot${id} (${label}) references Windows ESP without GRUB loader; leaving untouched."
                continue
            fi
            reason="stale entry pointing to wrong partition on ${ESP_DISK} (${entry_uuid})"
        else
            echo "  Warning: Boot${id} (${label}) points to a valid partition (${entry_uuid}) on another disk; leaving untouched."
            continue
        fi

        echo "  Removing Boot${id} (${label}): ${reason}"
        efibootmgr --bootnum "$id" --delete-bootnum >/dev/null || fail "Failed to remove stale/duplicate NVRAM entry Boot${id}."
        DELETED_BOOT_IDS+=("$id")
    done < <(printf '%s\n' "$efi_verbose" | list_boot_ids)

    if (( ${#DELETED_BOOT_IDS[@]} == 0 )); then
        echo "  No stale or duplicate Arch/GRUB entries found."
    fi
}

register_and_verify_uefi_entry() {
    log "Inspecting UEFI NVRAM state..."
    [[ -d /sys/firmware/efi/efivars ]] || fail "/sys/firmware/efi/efivars is unavailable inside chroot."

    local pre_verbose pre_boot_order_csv pre_boot_order=() pre_win_ids=() pre_win_in_order=()
    pre_verbose=$(efibootmgr -v) || fail "efibootmgr -v failed. Verify UEFI NVRAM access."
    pre_boot_order_csv=$(printf '%s\n' "$pre_verbose" | get_boot_order)

    if [[ -n "$pre_boot_order_csv" ]]; then
        IFS=',' read -r -a pre_boot_order <<< "$pre_boot_order_csv"
    fi

    # Snapshot existing Windows Boot Manager entries so we can verify they survive intact
    local id line label dp_norm
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        line=$(printf '%s\n' "$pre_verbose" | get_boot_entry_line "$id")
        label=$(extract_entry_label "$line")
        dp_norm=$(extract_entry_devpath_norm "$line")
        if is_windows_entry "${label,,}" "$dp_norm"; then
            pre_win_ids+=("$id")
            if (( ${#pre_boot_order[@]} > 0 )) && array_contains "$id" "${pre_boot_order[@]}"; then
                pre_win_in_order+=("$id")
            fi
        fi
    done < <(printf '%s\n' "$pre_verbose" | list_boot_ids)

    cleanup_stale_and_duplicate_entries "$pre_verbose"

    # Snapshot remaining IDs before creation so we can pinpoint the exact newly created BootXXXX slot
    local before_verbose before_ids=()
    before_verbose=$(efibootmgr -v) || fail "efibootmgr -v failed after cleanup."
    while IFS= read -r id; do
        [[ -n "$id" ]] && before_ids+=("$id")
    done < <(printf '%s\n' "$before_verbose" | list_boot_ids)

    log "Creating UEFI NVRAM entry '${BOOT_LABEL}' -> ${ESP_DISK} part ${ESP_PARTNUM} (${EFI_LOADER_UEFI})..."
    efibootmgr \
        --create-only \
        --disk "$ESP_DISK" \
        --part "$ESP_PARTNUM" \
        --label "$BOOT_LABEL" \
        --loader "$EFI_LOADER_UEFI" >/dev/null || fail "efibootmgr --create-only failed."

    local after_verbose after_ids=() new_ids=() arch_bootnum=""
    after_verbose=$(efibootmgr -v) || fail "efibootmgr -v failed after entry creation."
    while IFS= read -r id; do
        [[ -n "$id" ]] && after_ids+=("$id")
    done < <(printf '%s\n' "$after_verbose" | list_boot_ids)

    for id in "${after_ids[@]}"; do
        if (( ${#before_ids[@]} == 0 )) || ! array_contains "$id" "${before_ids[@]}"; then
            new_ids+=("$id")
        fi
    done

    if (( ${#new_ids[@]} != 1 )); then
        printf '%s\n' "$after_verbose" >&2
        fail "Expected exactly 1 newly created UEFI boot entry, found ${#new_ids[@]} (${new_ids[*]:-none})."
    fi
    arch_bootnum="${new_ids[0]}"
    echo "  Registered new entry: Boot${arch_bootnum}"

    # Build new BootOrder safely without dropping valid existing entries
    local filtered_order=() new_order=() new_order_csv=""
    if (( ${#pre_boot_order[@]} > 0 )); then
        for id in "${pre_boot_order[@]}"; do
            [[ -n "$id" ]] || continue
            # Skip deleted stale/duplicate slots and avoid duplicating arch_bootnum (handles slot reuse)
            if (( ${#DELETED_BOOT_IDS[@]} > 0 )) && array_contains "$id" "${DELETED_BOOT_IDS[@]}"; then
                continue
            fi
            [[ "$id" == "$arch_bootnum" ]] && continue
            # Only preserve entries that still exist in NVRAM
            if array_contains "$id" "${after_ids[@]}"; then
                if (( ${#filtered_order[@]} == 0 )) || ! array_contains "$id" "${filtered_order[@]}"; then
                    filtered_order+=("$id")
                fi
            fi
        done
    fi

    if [[ "$PRIORITIZE_ARCH" == "yes" ]]; then
        new_order=("$arch_bootnum")
        if (( ${#filtered_order[@]} > 0 )); then
            new_order+=("${filtered_order[@]}")
        fi
    else
        if (( ${#filtered_order[@]} > 0 )); then
            new_order=("${filtered_order[@]}")
        fi
        new_order+=("$arch_bootnum")
    fi

    new_order_csv=$(IFS=','; printf '%s' "${new_order[*]}")
    log "Updating UEFI BootOrder to: ${new_order_csv}..."
    efibootmgr --bootorder "$new_order_csv" >/dev/null || fail "Failed to update UEFI BootOrder to '${new_order_csv}'."

    # --- Strict Verification ---
    log "Verifying registered UEFI entry and BootOrder via efibootmgr -v..."
    local final_verbose arch_line arch_label arch_dp_norm arch_guid final_order_csv final_order=()
    final_verbose=$(efibootmgr -v) || fail "efibootmgr -v failed during verification."

    arch_line=$(printf '%s\n' "$final_verbose" | get_boot_entry_line "$arch_bootnum")
    [[ -n "$arch_line" ]] || fail "Verification failed: Boot${arch_bootnum} not found in efibootmgr -v."
    [[ "${arch_line:8:1}" == "*" ]] || fail "Verification failed: Boot${arch_bootnum} is inactive (${arch_line})."

    arch_label=$(extract_entry_label "$arch_line")
    [[ "$arch_label" == "$BOOT_LABEL" ]] || fail "Verification failed: Boot${arch_bootnum} label is '${arch_label}', expected '${BOOT_LABEL}'."

    arch_dp_norm=$(extract_entry_devpath_norm "$arch_line")
    arch_guid=$(extract_entry_partuuid "$arch_dp_norm")
    [[ -n "$arch_guid" ]] || fail "Verification failed: Could not parse GPT PARTUUID from Boot${arch_bootnum} (${arch_line})."
    [[ "$arch_guid" == "$ESP_PARTUUID" ]] || fail "Verification failed: Boot${arch_bootnum} PARTUUID '${arch_guid}' does not match Arch ESP PARTUUID '${ESP_PARTUUID}'."

    if [[ "$MODE" == "dual" && "$arch_guid" == "$WIN_EFI_PARTUUID" ]]; then
        fail "Verification failed: Boot${arch_bootnum} accidentally points to Windows EFI PARTUUID '${WIN_EFI_PARTUUID}'."
    fi

    entry_matches_loader "$arch_dp_norm" "$EFI_LOADER_NORM" || fail "Verification failed: Boot${arch_bootnum} loader path does not match '${EFI_LOADER_UEFI}' (${arch_line})."

    final_order_csv=$(printf '%s\n' "$final_verbose" | get_boot_order)
    [[ -n "$final_order_csv" ]] || fail "Verification failed: BootOrder is empty after update."
    IFS=',' read -r -a final_order <<< "$final_order_csv"

    array_contains "$arch_bootnum" "${final_order[@]}" || fail "Verification failed: Boot${arch_bootnum} is missing from final BootOrder (${final_order_csv})."
    if [[ "$PRIORITIZE_ARCH" == "yes" && "${final_order[0]}" != "$arch_bootnum" ]]; then
        fail "Verification failed: Boot${arch_bootnum} is not first in BootOrder (${final_order_csv})."
    fi

    if [[ "$MODE" == "dual" && ${#pre_win_ids[@]} -gt 0 ]]; then
        local win_id win_check
        for win_id in "${pre_win_ids[@]}"; do
            win_check=$(printf '%s\n' "$final_verbose" | get_boot_entry_line "$win_id")
            [[ -n "$win_check" ]] || fail "Verification failed: Pre-existing Windows Boot Manager entry Boot${win_id} disappeared!"
        done
        if (( ${#pre_win_in_order[@]} > 0 )); then
            for win_id in "${pre_win_in_order[@]}"; do
                array_contains "$win_id" "${final_order[@]}" || fail "Verification failed: Windows entry Boot${win_id} was dropped from BootOrder (${final_order_csv})."
            done
        fi
    fi

    echo "  [OK] Entry verified:  ${arch_line}"
    echo "  [OK] PARTUUID match:  ${arch_guid}"
    echo "  [OK] Loader verified: ${EFI_LOADER_UEFI} -> ${EFI_LOADER_FS}"
    echo "  [OK] Fallback binary: ${EFI_FALLBACK_FS}"
    echo "  [OK] Final BootOrder: ${final_order_csv}"
    if [[ "$MODE" == "dual" && ${#pre_win_ids[@]} -gt 0 ]]; then
        echo "  [OK] Windows entries: preserved (${pre_win_ids[*]})"
    fi
}

log "Configuring timezone and clock..."
ln -sf /usr/share/zoneinfo/Asia/Kolkata /etc/localtime
hwclock --systohc

log "Configuring locale..."
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

log "Configuring hostname and appending to /etc/hosts..."
echo "$HOSTNAME" > /etc/hostname
printf '127.0.1.1\t%s.localdomain\t%s\n' "$HOSTNAME" "$HOSTNAME" >> /etc/hosts

log "Configuring vconsole and rebuilding initramfs..."
echo "KEYMAP=us" > /etc/vconsole.conf
mkinitcpio -P
[[ -s /boot/initramfs-linux.img ]] || fail "initramfs-linux.img missing or empty after mkinitcpio -P."

log "Set root password:"
until passwd; do
    echo "Passwords did not match. Try again."
done

log "Creating user '$USERNAME'..."
useradd -m -G wheel "$USERNAME"
log "Set password for '$USERNAME':"
until passwd "$USERNAME"; do
    echo "Passwords did not match. Try again."
done

log "Granting wheel sudo access (with password)..."
echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers.d/10-wheel

# --- UEFI Bootloader Installation, Registration & Verification ---
detect_and_validate_esp
install_grub_binaries

log "Configuring GRUB defaults and generating /boot/grub/grub.cfg..."
if [[ "$MODE" == "dual" ]]; then
    if grep -qE '^#?GRUB_DISABLE_OS_PROBER=' /etc/default/grub; then
        sed -i 's/^#\?GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub
    else
        echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
    fi
fi

if grep -qE '^#?GRUB_DISABLE_BOOTNEXT=' /etc/default/grub; then
    sed -i 's/^#\?GRUB_DISABLE_BOOTNEXT=.*/GRUB_DISABLE_BOOTNEXT=true/' /etc/default/grub
else
    echo 'GRUB_DISABLE_BOOTNEXT=true' >> /etc/default/grub
fi

grub-mkconfig -o /boot/grub/grub.cfg
[[ -s /boot/grub/grub.cfg ]] || fail "/boot/grub/grub.cfg missing or empty."
grep -q "initramfs-linux.img" /boot/grub/grub.cfg || fail "/boot/grub/grub.cfg does not reference initramfs-linux.img."

register_and_verify_uefi_entry

log "Enabling NetworkManager..."
systemctl enable NetworkManager
CHROOT_EOF

chmod +x /mnt/root/chroot-setup.sh

info "Entering chroot..."
arch-chroot /mnt /root/chroot-setup.sh \
    "$HOSTNAME" "$USERNAME" "$MODE" "$DISK" "$BOOT_PART" "$WIN_EFI" "$PRIORITIZE_ARCH"

info "Done! All UEFI bootloader checks passed. Unmount and reboot when ready:"
echo "  umount -R /mnt && reboot"
