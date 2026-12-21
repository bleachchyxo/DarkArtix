#!/bin/bash
set -euo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
TARGET_ROOT=${1:-/}
TARGET_USER=${2:-${SUDO_USER:-}}

die()  { printf '\033[31m[ERROR]\033[0m %b\n' "$*" >&2; exit 1; }
step() { printf '\033[32m[+]\033[0m %s\n' "$*"; }

[[ $EUID -eq 0 ]] || die "Run as root or via sudo."
[[ -n $TARGET_USER ]] || die "Target user required (arg 2 or SUDO_USER)."

run_in_target() {
  if [[ $TARGET_ROOT == / ]]; then
    "$@"
  else
    artix-chroot "$TARGET_ROOT" "$@"
  fi
}

write_managed_block() {
  local target_file=$1 marker=$2 content=$3
  local tmp_file
  mkdir -p "$(dirname "$target_file")"
  touch "$target_file"
  if grep -Fxq "# BEGIN $marker" "$target_file" && ! grep -Fxq "# END $marker" "$target_file"; then
    die "Unterminated $marker block in $target_file"
  fi
  tmp_file=$(mktemp)
  awk -v m="$marker" '
    $0 == "# BEGIN " m { skip=1; next }
    $0 == "# END " m   { skip=0; next }
    !skip { print }
  ' "$target_file" > "$tmp_file"
  {
    cat "$tmp_file"
    printf '# BEGIN %s\n' "$marker"
    printf '%s\n' "$content"
    printf '# END %s\n' "$marker"
  } > "$target_file"
  rm -f "$tmp_file"
}

install_graphical_packages() {
  local pkgs=(base-devel git neovim curl libx11 libxinerama libxft
              xorg xorg-xinit ttf-dejavu ttf-font-awesome
              alsa-utils-runit xcompmgr dunst libnotify)
  run_in_target /bin/bash -c 'pacman -Sy --noconfirm artix-keyring || true; pacman -Syu --noconfirm && pacman -S --needed --noconfirm "$@"' _ "${pkgs[@]}"
  [[ -d "${TARGET_ROOT%/}/etc/runit/sv/alsa" ]] || die "Missing runit service: alsa"
  run_in_target ln -sfn /etc/runit/sv/alsa /etc/runit/runsvdir/default/alsa
}

build_suckless_repo() {
  local name=$1 url=$2 user_home=$3 uid=$4 gid=$5
  local src_dir=$user_home/.config/$name
  local host_dir=${TARGET_ROOT%/}$src_dir

  if [[ ! -d "$host_dir/.git" ]]; then
    install -d -o "$uid" -g "$gid" "$(dirname "$host_dir")"
    run_in_target su -s /bin/bash "$TARGET_USER" -c "git clone --depth 1 --quiet '$url' '$src_dir'"
  fi
  [[ -d $host_dir ]] || die "Resolved host dir does not exist: $host_dir"
  if [[ $name == dmenu ]]; then
    for cfg in "$host_dir/config.def.h" "$host_dir/config.h"; do
      [[ -f $cfg ]] && sed -i 's/static int topbar = 1;/static int topbar = 0;/' "$cfg"
    done
  fi
  run_in_target su -s /bin/bash "$TARGET_USER" -c "make -C '$src_dir'"
  run_in_target make -C "$src_dir" install
}

install_dotfiles() {
  local user_home=$1 uid=$2 gid=$3
  local host_home=${TARGET_ROOT%/}$user_home
  local xinitrc=$REPO_ROOT/Files/xinitrc

  [[ -d $host_home ]] || die "Resolved host home does not exist: $host_home"
  [[ -f $xinitrc ]]   || die "Missing $xinitrc"
  install -d -o "$uid" -g "$gid" "$host_home/.config"
  install -m 644 -o "$uid" -g "$gid" "$xinitrc" "$host_home/.xinitrc"

  write_managed_block "$host_home/.bash_profile" "artix-graphical" \
'if [[ -z $DISPLAY && $(tty) == /dev/tty1 ]]; then
  startx
fi'
  chown "$uid:$gid" "$host_home/.bash_profile"

  touch "$host_home/.bashrc"
  sed -i -e '/^[[:space:]]*#[[:space:]]*PS1=/d' -e '/^PS1=/d' "$host_home/.bashrc"
  write_managed_block "$host_home/.bashrc" "artix-prompt" \
"PS1='\\[\\e[1;32m\\]\\u@\\h\\[\\e[0m\\]:\\[\\e[1;34m\\]\\w \\[\\e[1;34m\\]\\$\\[\\e[0m\\] '"
  chown "$uid:$gid" "$host_home/.bashrc"
}

main() {
  local user_home target_uid target_gid
  user_home=$(run_in_target getent passwd "$TARGET_USER" | cut -d: -f6)
  [[ -n $user_home ]] || die "No home directory for $TARGET_USER."
  target_uid=$(run_in_target id -u "$TARGET_USER")
  target_gid=$(run_in_target id -g "$TARGET_USER")

  step "Installing graphical packages"
  install_graphical_packages

  step "Building suckless tools"
  build_suckless_repo dmenu "https://github.com/bleachchyxo/dmenu" "$user_home" "$target_uid" "$target_gid"
  build_suckless_repo dwm   "https://github.com/bleachchyxo/dwm"   "$user_home" "$target_uid" "$target_gid"
  build_suckless_repo st    "https://github.com/bleachchyxo/st"    "$user_home" "$target_uid" "$target_gid"

  step "Installing dotfiles"
  install_dotfiles "$user_home" "$target_uid" "$target_gid"
  step "Graphical Environment complete."
}

main "$@"
