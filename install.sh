#!/bin/bash
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
TARGET=/mnt
ZONES=/usr/share/zoneinfo
MIN_DISK_GB=8

die()     { printf '\033[31m[ERROR]\033[0m %b\n' "$*" >&2; exit 1; }
step()    { printf '\033[34m[+]\033[0m %s\n' "$*"; }
success() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn()    { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }

ask() {
  local reply
  read -rp "$1${2:+ [$2]}: " reply
  printf '%s\n' "${reply:-${2:-}}"
}

confirm() {
  local reply
  reply=$(ask "$1 [y/N]")
  [[ ${reply,,} == y* ]] || die "Aborted."
}

disk_gb() {
  echo $(( $(blockdev --getsize64 "$1") >> 30 ))
}

has_raid() {
  local types
  types=$(lsblk -nro FSTYPE "$@") || die "Cannot inspect storage."
  [[ $types =~ (_raid_member|zfs_member) ]]
}

is_blank() {
  local signatures
  signatures=$(lsblk -nro FSTYPE,PTTYPE "$1") || die "Cannot inspect $1."
  [[ -z ${signatures//[[:space:]]/} ]]
}

has_boot_partition() {
  lsblk -nro TYPE,FSTYPE,PARTFLAGS "$1" | grep -E '^part (vfat |[^ ]* 0x80)' >/dev/null
}

prepare_raid() {
  if command -v mdadm >/dev/null; then
    mdadm --assemble --scan --readonly >/dev/null 2>&1 || true
    udevadm settle
  elif has_raid; then
    die "RAID found but mdadm is missing. Run: pacman -Sy mdadm"
  fi
  offer_degraded_arrays
}

find_degraded_arrays() {
  [[ ! -r /proc/mdstat ]] || awk '/^md/ {array = $1; if ($3 == "inactive") print array}
    /\[[U_]*_[U_]*\]/ {print array}' /proc/mdstat
}

start_array() {
  grep -q "^$1 : active" /proc/mdstat || mdadm --run "/dev/$1" || return 1
  echo frozen > "/sys/block/$1/md/sync_action" || return 1
  mdadm --readwrite "/dev/$1" 2>/dev/null || true
}

offer_degraded_arrays() {
  local array reply
  for array in $(find_degraded_arrays); do
    warn "The RAID array /dev/$array is degraded."
    printf 'Some disks are missing or unavailable.\n\nStarting it may reduce redundancy.\n\n'
    reply=$(ask "Start the degraded array? [y/N]")
    [[ $reply == [yY] ]] && start_array "$array" && continue
    [[ $reply != [yY] ]] || warn "Could not start /dev/$array."
    mdadm --stop "/dev/$array" || warn "Could not stop /dev/$array."
  done
  udevadm settle
}

find_live_disks() {
  local source
  source=$(findmnt -rno SOURCE /run/artix/bootmnt 2>/dev/null) || die "Cannot identify installation media."
  LIVE_DISKS=$(lsblk -nsro NAME,TYPE "$source" | awk '$2 == "disk" {printf "%s ", $1}')
}

list_disks() {
  lsblk -dno NAME,TYPE | awk -v live=" $LIVE_DISKS " \
    '$2 == "disk" && $1 !~ /^(loop|ram|zram|fd)|boot[0-9]$/ && !index(live, " " $1 " ") {print $1}'
}

show_disk() {
  printf '\n/dev/%s  %s\n' "$1" "$(lsblk -dno SIZE,MODEL "/dev/$1" | xargs)"
  lsblk -no NAME,SIZE,FSTYPE,LABEL "/dev/$1" | sed 's/^/    /'
  ! has_raid "/dev/$1" || warn "/dev/$1 is a RAID member (protected)"
}

suggest_disk() {
  local disk usable=()
  for disk in "$@"; do
    has_raid "/dev/$disk" && continue
    (( $(disk_gb "/dev/$disk") < MIN_DISK_GB )) || usable+=("$disk")
  done
  for disk in "${usable[@]}"; do
    has_boot_partition "/dev/$disk" && echo "$disk" && return
  done
  for disk in "${usable[@]}"; do
    is_blank "/dev/$disk" && echo "$disk" && return
  done
  return 0
}

select_disk() {
  local disks disk choice suggestion
  find_live_disks
  mapfile -t disks < <(list_disks)
  ((${#disks[@]})) || die "No disks detected."

  for disk in "${disks[@]}"; do show_disk "$disk"; done
  echo
  suggestion=$(suggest_disk "${disks[@]}")

  while true; do
    choice=$(ask "Disk to install on" "$suggestion")
    choice=${choice#/dev/}
    [[ -n $choice && $choice != *" "* && " ${disks[*]} " == *" $choice "* ]] && break
    warn "Enter one of: ${disks[*]}"
  done
  DISK=/dev/$choice
}

confirm_erase() {
  local phrase="ERASE ${DISK#/dev/}" reply
  ERASE_RAID=false
  if is_blank "$DISK"; then
    confirm "Erase blank disk $DISK?"
    return
  fi
  if has_raid "$DISK"; then
    ERASE_RAID=true
    phrase="ERASE RAID ${DISK#/dev/}"
    warn "$DISK belongs to a RAID. Erasing it can destroy the array."
  else
    warn "All data on $DISK will be lost, including /home."
  fi
  reply=$(ask "Type '$phrase' to continue")
  [[ ${reply//\/dev\//} == "$phrase" ]] || die "Aborted."
}

select_type() {
  local choice
  printf 'Installation type:\n  1) Base system\n  2) Base system + Graphical Environment\n'
  choice=$(ask "Choice" 1)
  case $choice in
    1) GRAPHICAL=false ;;
    2) GRAPHICAL=true ;;
    *) die "Invalid selection: $choice" ;;
  esac
}

normalize() {
  local text=${1,,}
  printf '%s\n' "${text//[ _-]/}"
}

find_entry() {
  local path wanted
  wanted=$(normalize "$2")
  for path in "$1"/*; do
    [[ $(normalize "${path##*/}") == "$wanted" ]] && echo "${path##*/}" && return
  done
  return 1
}

ask_entry() {
  local dir=$1 label=$2 default=$3 reply
  while true; do
    reply=$(ask "$label" "$default")
    find_entry "$dir" "$reply" && return
    warn "Unknown ${label,,}: $reply"
  done
}

select_timezone() {
  local regions=(Africa America Antarctica Arctic Asia Atlantic Australia Europe Indian Pacific)
  local region path default
  printf '%s\n' "${regions[@]}" | column
  while true; do
    region=$(ask_entry "$ZONES" Region America)
    [[ " ${regions[*]} " == *" $region "* ]] && break
    warn "Choose a region from the list."
  done

  path=$ZONES/$region
  while [[ -d $path ]]; do
    ls "$path" | column
    default=$(find "$path" -mindepth 1 -maxdepth 1 ! -type d -printf '%f\n' | sort | sed -n 1p)
    [[ ! -e $path/Jerusalem ]] || default=Jerusalem
    path+=/$(ask_entry "$path" City "$default")
  done
  TIMEZONE=${path#"$ZONES"/}
}

read_password() {
  local -n password=$1
  local label=$2 repeat
  while true; do
    read -rsp "$label: " password; echo
    read -rsp "Confirm $label: " repeat; echo
    [[ -n $password && $password == "$repeat" && $password != *:* ]] && return
    warn "Passwords must match, not be empty, and contain no colons."
  done
}

select_identity() {
  HOST_NAME=$(ask "Hostname" artix)
  [[ $HOST_NAME =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]] || die "Invalid hostname: $HOST_NAME"
  USER_NAME=$(ask "Username" user)
  [[ $USER_NAME =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid username: $USER_NAME"
  read_password ROOT_PASS "Root password"
  read_password USER_PASS "Password for $USER_NAME"
}

ask_mountpoint() {
  local path
  while true; do
    path=$(ask "Mount at /mnt/<name> ('-' to skip)" -)
    [[ $path == - ]] && break
    [[ $path =~ ^/mnt/[A-Za-z0-9_-]+$ && " ${MOUNT_DIRS[*]} " != *" $path "* ]] && break
    warn "Use an unused path such as /mnt/data."
  done
  echo "$path"
}

raid_mountpoint() {
  local label=$1 uuid=$2 path
  path=/mnt/${label//[^A-Za-z0-9_-]/_}
  [[ $path != /mnt/ ]] || path=/mnt/raid-${uuid:0:8}
  [[ " ${MOUNT_DIRS[*]} " != *" $path "* ]] || path+=-${uuid:0:8}
  echo "$path"
}

add_mount() {
  local uuid=$1 path=$2 type=$3 pass=0
  case $type in
    ext*)  pass=2 ;;
    ntfs)  type=ntfs3 ;;
    xfs)   MOUNT_PKGS+=(xfsprogs) ;;
    btrfs) MOUNT_PKGS+=(btrfs-progs) ;;
  esac
  MOUNT_DIRS+=("$path")
  MOUNT_LINES+=("UUID=$uuid $path $type defaults,nofail 0 $pass")
}

plan_mounts() {
  local devices device type uuid label path disk excluded seen=" "
  MOUNT_LINES=() MOUNT_DIRS=() MOUNT_PKGS=()
  excluded=" "
  for disk in "${DISK#/dev/}" $LIVE_DISKS; do
    excluded+="$(lsblk -nrpo NAME "/dev/$disk" | tr '\n' ' ') "
  done
  mapfile -t devices < <(lsblk -nrpo NAME | sort -u)

  for device in "${devices[@]}"; do
    [[ $excluded != *" $device "* ]] || continue
    type=$(blkid -s TYPE -o value "$device") || continue
    case $type in ext[234]|xfs|btrfs|exfat|ntfs) ;; *) continue ;; esac
    uuid=$(blkid -s UUID -o value "$device") || continue
    [[ $seen != *" $uuid "* ]] || continue
    seen+="$uuid "
    label=$(blkid -s LABEL -o value "$device") || label=""

    printf '\nFound %s: %s %s %s\n' "$device" "$type" "$(lsblk -dno SIZE "$device" | xargs)" "$label"
    if [[ $(lsblk -nsro TYPE "$device") == *raid* ]]; then
      path=$(raid_mountpoint "$label" "$uuid")
      step "RAID filesystem will be mounted at $path"
    else
      path=$(ask_mountpoint)
    fi
    [[ $path == - ]] || add_mount "$uuid" "$path" "$type"
  done
}

plan_layout() {
  local size
  size=$(disk_gb "$DISK")
  ((size >= MIN_DISK_GB)) || die "Disk too small (${size}G); need at least ${MIN_DISK_GB}G."
  BOOT_SIZE=1G ROOT_GB=30
  ((size >= 100)) || ROOT_GB=20
  ((size >= 40))  || ROOT_GB=8
  ((size >= 20))  || { BOOT_SIZE=512M ROOT_GB=4; }
  [[ $GRAPHICAL == false ]] || ((ROOT_GB >= 20)) || warn "A ${ROOT_GB}G root may run low on space."
}

check_disk_unused() {
  local mounted swap
  mounted=$(lsblk -nro MOUNTPOINTS "$DISK")
  [[ -z ${mounted//[[:space:]]/} ]] || die "$DISK has mounted filesystems."
  for swap in $(swapon --noheadings --raw --show=NAME); do
    ! lsblk -nrpo NAME "$DISK" | grep -Fx "$swap" >/dev/null || die "$DISK has active swap."
  done
  [[ $ERASE_RAID == true ]] || ! has_raid "$DISK" || die "$DISK contains RAID metadata."
}

release_raid() {
  local device
  for device in $(lsblk -nrpo NAME "$DISK" | awk '/^\/dev\/md[0-9]+$/' | sort -u); do
    mdadm --stop "$device" || die "Could not stop $device. Nothing was erased."
  done
  for device in $(lsblk -nrpo NAME,TYPE "$DISK" | awk '$2 == "part" {print $1}'); do
    wipefs -af "$device" >/dev/null
  done
}

partition_disk() {
  local label=dos boot_type=L flag=",*"
  [[ $FIRMWARE == BIOS ]] || label=gpt boot_type=U flag=""

  umount -R "$TARGET" 2>/dev/null || true
  check_disk_unused
  [[ $ERASE_RAID == false ]] || release_raid
  wipefs -af "$DISK" >/dev/null
  sfdisk --quiet --wipe always --wipe-partitions always "$DISK" <<EOF
label: $label
,$BOOT_SIZE,$boot_type$flag
,${ROOT_GB}G,L
,,L
EOF
  udevadm settle
}

wait_for_partition() {
  local attempt
  for attempt in {1..30}; do
    [[ -b $1 ]] && return
    sleep 0.5
  done
  die "Partition $1 missing."
}

format_and_mount() {
  local prefix="" boot root home
  [[ ! $DISK =~ [0-9]$ ]] || prefix=p
  boot=${DISK}${prefix}1 root=${DISK}${prefix}2 home=${DISK}${prefix}3
  wait_for_partition "$boot"
  wait_for_partition "$root"
  wait_for_partition "$home"

  if [[ $FIRMWARE == UEFI ]]; then
    mkfs.fat -F32 "$boot" >/dev/null
  else
    mkfs.ext4 -qF "$boot"
  fi
  mkfs.ext4 -qF "$root"
  mkfs.ext4 -qF "$home"

  mount "$root" "$TARGET"
  mkdir -p "$TARGET/boot" "$TARGET/home"
  mount "$boot" "$TARGET/boot"
  mount "$home" "$TARGET/home"
}

install_packages() {
  local packages=(base runit elogind-runit dbus-runit linux linux-firmware sudo
                  networkmanager networkmanager-runit openntpd openntpd-runit grub)
  [[ $GRAPHICAL == true ]] || packages+=(neovim git)
  [[ $FIRMWARE == BIOS ]] || packages+=(efibootmgr)
  ! has_raid || packages+=(mdadm)
  case $(grep -m1 vendor_id /proc/cpuinfo) in
    *Intel*) packages+=(intel-ucode) ;;
    *AMD*)   packages+=(amd-ucode) ;;
  esac
  basestrap "$TARGET" "${packages[@]}" "${MOUNT_PKGS[@]}"
}

write_storage_config() {
  local path
  fstabgen -U "$TARGET" > "$TARGET/etc/fstab"
  for path in "${MOUNT_DIRS[@]}"; do mkdir -p "$TARGET$path"; done
  ((${#MOUNT_LINES[@]} == 0)) || printf '%s\n' "${MOUNT_LINES[@]}" >> "$TARGET/etc/fstab"
  ! has_raid || mdadm --examine --scan >> "$TARGET/etc/mdadm.conf" || warn "Could not record RAID arrays."
}

configure_system() {
  artix-chroot "$TARGET" /bin/bash -s -- "$FIRMWARE" "$TIMEZONE" "$HOST_NAME" "$USER_NAME" "$DISK" <<'EOF'
set -euo pipefail
firmware=$1 timezone=$2 hostname=$3 username=$4 disk=$5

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

for service in dbus elogind NetworkManager openntpd; do
  [[ -d /etc/runit/sv/$service ]] || { echo "Missing service: $service" >&2; exit 1; }
  ln -sfn "/etc/runit/sv/$service" "/etc/runit/runsvdir/default/$service"
done

if [[ $firmware == UEFI ]]; then
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB ||
    echo "Warning: Could not create a UEFI boot entry." >&2
else
  grub-install --target=i386-pc "$disk"
fi
grub-mkconfig -o /boot/grub/grub.cfg
EOF
  printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$USER_NAME" "$USER_PASS" | artix-chroot "$TARGET" chpasswd
  unset ROOT_PASS USER_PASS
}

install_graphical() {
  [[ -f $REPO/graphical.sh ]] || die "Missing $REPO/graphical.sh"
  bash "$REPO/graphical.sh" "$TARGET" "$USER_NAME"
}

verify_boot() {
  [[ -s $TARGET/boot/vmlinuz-linux && -s $TARGET/boot/initramfs-linux.img ]] || die "Missing kernel or initramfs."
  grep -q menuentry "$TARGET/boot/grub/grub.cfg" || die "Empty grub.cfg."
  if [[ $FIRMWARE == UEFI ]]; then
    [[ -f $TARGET/boot/EFI/BOOT/BOOTX64.EFI ]] || die "Missing UEFI fallback loader."
  else
    [[ $(od -An -tx1 -j510 -N2 "$DISK" | tr -d ' \n') == 55aa ]] || die "Missing MBR boot signature."
  fi
  [[ $GRAPHICAL == false || -s $TARGET/home/$USER_NAME/.xinitrc ]] || die "Missing .xinitrc."
}

main() {
  [[ $EUID -eq 0 ]] || die "Run as root."
  FIRMWARE=BIOS
  [[ ! -d /sys/firmware/efi ]] || FIRMWARE=UEFI
  step "Firmware: $FIRMWARE"

  step "Selecting disk"
  prepare_raid
  select_disk
  confirm_erase

  step "Configuring installation"
  select_type
  select_timezone
  select_identity
  plan_mounts
  plan_layout

  step "Partitioning disk"
  partition_disk
  format_and_mount

  step "Installing base system"
  install_packages
  write_storage_config

  step "Configuring base system"
  configure_system
  [[ $GRAPHICAL == false ]] || install_graphical

  step "Verifying boot setup"
  verify_boot
  umount -R "$TARGET" || warn "Could not unmount $TARGET cleanly."
  success "Installation complete. Reboot and remove the install media."
}

main "$@"
