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
        (( waited++ ))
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
fi

read -rp "Hostname: " HOSTNAME
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || die "Invalid hostname: '$HOSTNAME'."

read -rp "Username: " USERNAME
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid username: '$USERNAME'."

# --- Final Confirmation ---
echo ""
echo "================= SUMMARY ================="
echo "Mode:        $MODE"
echo "Target Disk: $DISK"
[[ "$MODE" == "dual" ]] && echo "Windows EFI: $WIN_EFI -> /mnt/winboot"
echo "Root FS:     ext4"
echo "Hostname:    $HOSTNAME"
echo "Username:    $USERNAME"
echo "Timezone:    Asia/Kolkata"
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

echo "==> Configuring timezone and clock..."
ln -sf /usr/share/zoneinfo/Asia/Kolkata /etc/localtime
hwclock --systohc

echo "==> Configuring locale..."
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

echo "==> Configuring hostname and appending to /etc/hosts..."
echo "$HOSTNAME" > /etc/hostname
printf '127.0.1.1\t%s.localdomain\t%s\n' "$HOSTNAME" "$HOSTNAME" >> /etc/hosts

echo "==> Set root password:"
until passwd; do
    echo "Passwords did not match. Try again."
done

echo "==> Creating user '$USERNAME'..."
useradd -m -G wheel "$USERNAME"
echo "==> Set password for '$USERNAME':"
until passwd "$USERNAME"; do
    echo "Passwords did not match. Try again."
done

echo "==> Granting wheel sudo access (with password)..."
echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers.d/10-wheel

echo "==> Installing and configuring GRUB..."
grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB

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

echo "==> Enabling NetworkManager..."
systemctl enable NetworkManager
CHROOT_EOF

chmod +x /mnt/root/chroot-setup.sh

info "Entering chroot..."
arch-chroot /mnt /root/chroot-setup.sh "$HOSTNAME" "$USERNAME" "$MODE"

info "Done! Unmount and reboot when ready:"
echo "  umount -R /mnt && reboot"
