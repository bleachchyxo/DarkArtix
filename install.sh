#!/bin/bash
set -euo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
MOUNT_ROOT=/mnt

die()            { printf '\033[31m[ERROR]\033[0m %b\n' "$*" >&2; exit 1; }
step()           { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn()           { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
prompt_default() { local ans; read -rp "$1 [$2]: " ans; printf '%s\n' "${ans:-$2}"; }
confirm_wipe()   { local ans; read -rp "$1 [y/N]: " ans; [[ ${ans,,} == y* ]] || die "Aborted."; }
require_match()  { [[ $2 =~ $1 ]] || die "Invalid $3: $2"; }

# True if the given devices (or any device, if none given) hold RAID or ZFS members.
has_raid() {
  local types
  types=$(lsblk -nro FSTYPE "$@") || die "Cannot inspect storage. Refusing to continue."
  [[ $types =~ (_raid_member|zfs_member) ]]
}

# True if the disk holds a filesystem listed by UUID in Files/fstab.extra.
holds_listed_data() {
  local extra=$REPO_ROOT/Files/fstab.extra uuids uuid
  [[ -f $extra ]] || return 1
  uuids=$(lsblk -nro UUID "$1") || die "Cannot inspect $1. Refusing to continue."
  while read -r uuid; do
    if [[ -n $uuid ]] && grep -qi "^[[:space:]]*UUID=$uuid[[:space:]]" "$extra"; then return 0; fi
  done <<< "$uuids"
  return 1
}

# Validates Files/fstab.extra before anything is erased. A mistyped UUID would
# leave its disk unprotected, so every listed one must exist.
check_extra_uuids() {
  local extra=$REPO_ROOT/Files/fstab.extra source target rest seen=" "
  local fields='^[a-z0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+[0-9][[:space:]]+[0-9]$'
  [[ -f $extra ]] || return 0
  while read -r source target rest || [[ -n $source ]]; do
    [[ -z $source || $source == \#* ]] && continue
    [[ $source =~ ^UUID=[A-Fa-f0-9-]+$ && $target =~ ^/mnt/[A-Za-z0-9_-]+$ && $rest =~ $fields ]] ||
      die "Bad line in $extra: $source $target $rest"
    [[ $seen != *" $source "* && $seen != *" $target "* ]] || die "Duplicate entry in $extra: $source $target"
    seen+="$source $target "
    blkid -U "${source#UUID=}" >/dev/null ||
      die "UUID not found: $source\nIf it is on the RAID, check /proc/mdstat, run 'mdadm --assemble --scan', then retry."
  done < "$extra"
}

select_disk() {
  local live_src live_disks rows safe=() row names choice
  live_src=$(findmnt -rno SOURCE /run/artix/bootmnt 2>/dev/null || true)
  [[ -n $live_src ]] || die "Cannot identify installation media. Refusing to continue."
  live_disks=" $(lsblk -nsro NAME,TYPE "$live_src" 2>/dev/null | awk '$2=="disk" {printf "%s ", $1}' || true)"

  mapfile -t rows < <(lsblk -dno NAME,SIZE,PTTYPE,MODEL,TYPE |
    awk -v live="$live_disks" '$NF=="disk" && $1!~/^(loop|ram|zram)/ && !index(live, " " $1 " ") {$NF=""; print}')

  for row in "${rows[@]}"; do
    if has_raid "/dev/${row%% *}"; then
      warn "Protected (RAID member): /dev/${row%% *}"
    elif holds_listed_data "/dev/${row%% *}"; then
      warn "Protected (listed in fstab.extra): /dev/${row%% *}"
    else
      safe+=("$row")
    fi
  done
  ((${#safe[@]})) || die "No installable disks detected."
  printf 'Available disks:\n'; printf '  %s\n' "${safe[@]}"

  names=("${safe[@]%% *}")
  grep -qs "^[[:space:]]*UUID=" "$REPO_ROOT/Files/fstab.extra" || warn "No UUID= entries in Files/fstab.extra: non-RAID data disks are NOT protected."
  read -rp "Disk to erase (type its name): " choice
  [[ " ${names[*]} " == *" $choice "* ]] || die "Invalid disk: $choice"
  DISK=/dev/$choice
}

check_disk_unused() {
  local mounted swaps
  mounted=$(lsblk -nrpo NAME,MOUNTPOINTS "$DISK" | awk 'NF > 1 && $2 != "" {print}')
  [[ -z $mounted ]] || die "Selected disk has mounted filesystems:\n$mounted"

  swaps=$(swapon --noheadings --raw --show=NAME | while read -r swap; do
    if lsblk -nrpo NAME "$DISK" | grep -Fxq "$swap"; then printf '%s\n' "$swap"; fi
  done)
  [[ -z $swaps ]] || die "Selected disk contains active swap:\n$swaps"

  if has_raid "$DISK"; then die "$DISK contains RAID metadata. Refusing to erase it."; fi
  if holds_listed_data "$DISK"; then die "$DISK holds data listed in fstab.extra. Refusing to erase it."; fi
}

match_entry() {
  local dir=$1 label=$2 default=$3 typed
  typed=$(prompt_default "$label" "$default")
  find "$dir" -mindepth 1 -maxdepth 1 -iname "$typed" -printf '%f\n' -quit | grep . || die "Invalid $label: $typed"
}

select_timezone() {
  local zone_root=/usr/share/zoneinfo regions=() region current entry default_entry
  for region in Africa America Antarctica Arctic Asia Atlantic Australia Europe Indian Pacific; do
    [[ -d $zone_root/$region ]] && regions+=("$region")
  done
  printf 'Available regions:\n'; printf '%s\n' "${regions[@]}" | column

  region=$(match_entry "$zone_root" Region America)
  [[ " ${regions[*]} " == *" $region "* ]] || die "Invalid region: $region"
  current=$zone_root/$region
  while true; do
    ls "$current" | column
    default_entry=""
    [[ $region == Asia && -e $current/Jerusalem ]] && default_entry=Jerusalem
    if [[ -z $default_entry ]]; then
      default_entry=$(find "$current" -mindepth 1 -maxdepth 1 ! -type d -printf '%f\n' | sort | head -n1)
    fi
    entry=$(match_entry "$current" City "$default_entry")
    current+=/$entry
    [[ -d $current ]] || break
  done
  [[ -f $current && $(head -c4 "$current") == TZif ]] || die "Invalid timezone: ${current#"$zone_root"/}"
  TIMEZONE=${current#"$zone_root"/}
}

select_installation_type() {
  local choice
  printf 'Installation type:\n  1) Base system\n  2) Base system + Graphical Environment\n'
  choice=$(prompt_default "Choice" "1")
  case $choice in
    1) INSTALL_GRAPHICAL=false ;;
    2) INSTALL_GRAPHICAL=true ;;
    *) die "Invalid selection: $choice" ;;
  esac
}

read_password() {
  local -n target=$1
  local label=$2 confirm
  while true; do
    read -rsp "$label: " target; echo
    read -rsp "Confirm $label: " confirm; echo
    [[ -n $target && $target == "$confirm" ]] || { echo "Empty or mismatched, retry."; continue; }
    [[ $target != *:* ]] || { echo "Passwords cannot contain colons."; continue; }
    return
  done
}

compute_layout_sizes() {
  local disk_gb=$(( $(blockdev --getsize64 "$DISK") >> 30 ))
  ((disk_gb >= 8)) || die "Disk too small (${disk_gb}G); need at least 8G."
  BOOT_SIZE=1G
  ROOT_GB=30
  ((disk_gb < 100)) && ROOT_GB=20
  ((disk_gb < 40))  && ROOT_GB=8
  ((disk_gb < 20))  && { BOOT_SIZE=512M; ROOT_GB=4; }
  if [[ $INSTALL_GRAPHICAL == true ]] && ((ROOT_GB < 20)); then
    warn "Graphical Environment on a ${disk_gb}G disk (${ROOT_GB}G root) may run low on space."
  fi
}

partition_and_mount() {
  local table_type boot_type boot_flag="" prefix=""
  if [[ $FIRMWARE == UEFI ]]; then table_type=gpt boot_type=U; else table_type=dos boot_type=L boot_flag=",*"; fi

  umount -R "$MOUNT_ROOT" 2>/dev/null || true
  check_disk_unused
  wipefs -af "$DISK" >/dev/null
  sfdisk --quiet --wipe always --wipe-partitions always "$DISK" <<EOF
label: $table_type
,$BOOT_SIZE,$boot_type$boot_flag
,${ROOT_GB}G,L
,,L
EOF
  udevadm settle

  [[ $DISK =~ ^/dev/(nvme[0-9]+n|mmcblk|loop|nbd)[0-9]+ ]] && prefix=p
  BOOT_PART=${DISK}${prefix}1 ROOT_PART=${DISK}${prefix}2 HOME_PART=${DISK}${prefix}3
  for part in "$BOOT_PART" "$ROOT_PART" "$HOME_PART"; do
    for _ in {1..30}; do [[ -b $part ]] && break; sleep 0.5; done
    [[ -b $part ]] || die "Partition $part missing."
  done

  if [[ $FIRMWARE == UEFI ]]; then
    mkfs.fat -F32 "$BOOT_PART" >/dev/null
  else
    mkfs.ext4 -qF "$BOOT_PART"
  fi
  mkfs.ext4 -qF "$ROOT_PART"
  mkfs.ext4 -qF "$HOME_PART"

  mount "$ROOT_PART" "$MOUNT_ROOT"
  mkdir -p "$MOUNT_ROOT/boot" "$MOUNT_ROOT/home"
  mount "$BOOT_PART" "$MOUNT_ROOT/boot"
  mount "$HOME_PART" "$MOUNT_ROOT/home"
}

install_base_system() {
  local pkgs=(base runit elogind-runit dbus-runit linux linux-firmware sudo
              networkmanager networkmanager-runit openntpd openntpd-runit grub)
  [[ $INSTALL_GRAPHICAL == false ]] && pkgs+=(neovim git)
  [[ $FIRMWARE == UEFI ]] && pkgs+=(efibootmgr)
  if has_raid; then pkgs+=(mdadm); fi
  case $(grep -m1 vendor_id /proc/cpuinfo) in
    *Intel*) pkgs+=(intel-ucode) ;;
    *AMD*)   pkgs+=(amd-ucode) ;;
  esac
  basestrap "$MOUNT_ROOT" "${pkgs[@]}"
  fstabgen -U "$MOUNT_ROOT" > "$MOUNT_ROOT/etc/fstab"
}

# Appends your own mounts (e.g. the RAID) from Files/fstab.extra, if present.
add_extra_mounts() {
  local extra=$REPO_ROOT/Files/fstab.extra source target rest
  [[ -f $extra ]] || return 0
  while read -r source target rest || [[ -n $source ]]; do
    [[ -z $source || $source == \#* ]] && continue
    [[ $source == UUID=* && $target == /* && -n $rest ]] || die "Bad line in $extra: $source $target $rest"
    mkdir -p "$MOUNT_ROOT$target"
    printf '%s %s %s\n' "$source" "$target" "$rest" >> "$MOUNT_ROOT/etc/fstab"
  done < "$extra"
}

configure_base_system() {
  artix-chroot "$MOUNT_ROOT" /bin/bash -s -- \
    "$FIRMWARE" "$TIMEZONE" "$NEW_HOSTNAME" "$NEW_USERNAME" "$DISK" <<'EOF'
set -euo pipefail
firmware=$1 timezone=$2 hostname=$3 username=$4 disk=$5

[[ -f "/usr/share/zoneinfo/$timezone" ]] || { echo "Invalid timezone: $timezone" >&2; exit 1; }
ln -sf "/usr/share/zoneinfo/$timezone" /etc/localtime
hwclock --systohc || echo "Warning: hwclock --systohc failed." >&2
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
printf 'LANG=en_US.UTF-8\n' > /etc/locale.conf

printf '%s\n' "$hostname" > /etc/hostname
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' "$hostname" "$hostname" > /etc/hosts

useradd -m -G wheel "$username"
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers.d/10-wheel

for svc in dbus elogind NetworkManager openntpd; do
  [[ -d /etc/runit/sv/$svc ]] || { printf 'Missing service: %s\n' "$svc" >&2; exit 1; }
  ln -sfn "/etc/runit/sv/$svc" "/etc/runit/runsvdir/default/$svc"
done

if [[ $firmware == UEFI ]]; then
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable
  if ! grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB; then
    printf 'Warning: Could not create normal UEFI boot entry.\n' >&2
  fi
else
  grub-install --target=i386-pc "$disk"
fi
grub-mkconfig -o /boot/grub/grub.cfg
EOF
  printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$NEW_USERNAME" "$USER_PASS" | artix-chroot "$MOUNT_ROOT" chpasswd
  unset ROOT_PASS USER_PASS
}

install_graphical_environment() {
  local script=$REPO_ROOT/graphical.sh
  [[ -f $script ]] || die "Missing $script"
  step "Installing Graphical Environment"
  bash "$script" "$MOUNT_ROOT" "$NEW_USERNAME"
}

verify_bootable() {
  [[ -s "$MOUNT_ROOT/boot/vmlinuz-linux" && -s "$MOUNT_ROOT/boot/initramfs-linux.img" ]] || die "Missing kernel/initramfs."
  grep -q menuentry "$MOUNT_ROOT/boot/grub/grub.cfg" || die "Empty grub.cfg."
  if [[ $FIRMWARE == UEFI ]]; then
    [[ -f "$MOUNT_ROOT/boot/EFI/BOOT/BOOTX64.EFI" ]] || die "Missing UEFI fallback loader."
  else
    [[ $(od -An -tx1 -j510 -N2 "$DISK" | tr -d ' \n') == 55aa ]] || die "Missing MBR boot signature."
  fi
  if [[ $INSTALL_GRAPHICAL == true ]]; then
    [[ -s "$MOUNT_ROOT/home/$NEW_USERNAME/.xinitrc" ]] || die "Target user's .xinitrc missing after graphical install."
  fi
}

main() {
  [[ $EUID -eq 0 ]] || die "Run as root."
  step "Detecting firmware"
  [[ -d /sys/firmware/efi ]] && FIRMWARE=UEFI || FIRMWARE=BIOS

  step "Selecting installation disk"
  check_extra_uuids
  select_disk
  confirm_wipe "Erase all data on $DISK?"
  select_installation_type

  step "Selecting timezone"
  select_timezone

  step "Configuring hostname and user"
  NEW_HOSTNAME=$(prompt_default "Hostname" "artix")
  NEW_USERNAME=$(prompt_default "Username" "user")
  require_match '^[A-Za-z0-9][A-Za-z0-9-]{0,62}$' "$NEW_HOSTNAME" hostname
  require_match '^[a-z_][a-z0-9_-]{0,31}$'        "$NEW_USERNAME" username
  read_password ROOT_PASS "Root password"
  read_password USER_PASS "Password for $NEW_USERNAME"

  compute_layout_sizes
  step "Partitioning disk"
  partition_and_mount
  step "Installing base system"
  install_base_system
  add_extra_mounts
  step "Configuring base system"
  configure_base_system
  if [[ $INSTALL_GRAPHICAL == true ]]; then
    install_graphical_environment
  fi
  step "Verifying boot setup"
  verify_bootable
  umount -R "$MOUNT_ROOT" || warn "Could not unmount $MOUNT_ROOT cleanly."
  step "Installation complete. Reboot and remove install media."
}

main "$@"
