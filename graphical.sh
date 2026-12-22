#!/bin/bash
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
TARGET=${1:-/}
USER_NAME=${2:-${SUDO_USER:-}}
SUCKLESS=https://github.com/bleachchyxo

die()     { printf '\033[31m[ERROR]\033[0m %b\n' "$*" >&2; exit 1; }
step()    { printf '\033[34m[+]\033[0m %s\n' "$*"; }
success() { printf '\033[32m[+]\033[0m %s\n' "$*"; }

in_target() {
  if [[ $TARGET == / ]]; then
    "$@"
  else
    artix-chroot "$TARGET" "$@"
  fi
}

as_user() {
  in_target su -s /bin/bash "$USER_NAME" -c "$1"
}

load_user() {
  USER_HOME=$(in_target getent passwd "$USER_NAME" | cut -d: -f6)
  [[ -n $USER_HOME ]] || die "No home directory for $USER_NAME."
  USER_ID=$(in_target id -u "$USER_NAME")
  GROUP_ID=$(in_target id -g "$USER_NAME")
  HOST_HOME=${TARGET%/}$USER_HOME
}

install_packages() {
  local packages=(base-devel git neovim curl libx11 libxinerama libxft
                  xorg xorg-xinit ttf-dejavu ttf-font-awesome
                  alsa-utils-runit xcompmgr dunst libnotify)
  in_target /bin/bash -c 'pacman -Sy --noconfirm artix-keyring || true
    pacman -Syu --noconfirm && pacman -S --needed --noconfirm "$@"' _ "${packages[@]}"
  [[ -d ${TARGET%/}/etc/runit/sv/alsa ]] || die "Missing runit service: alsa"
  in_target ln -sfn /etc/runit/sv/alsa /etc/runit/runsvdir/default/alsa
}

move_dmenu_to_bottom() {
  local config
  for config in "$1"/config.def.h "$1"/config.h; do
    [[ ! -f $config ]] || sed -i 's/static int topbar = 1;/static int topbar = 0;/' "$config"
  done
}

build_tool() {
  local name=$1 source=$USER_HOME/.config/$1
  if [[ ! -d ${TARGET%/}$source/.git ]]; then
    install -d -o "$USER_ID" -g "$GROUP_ID" "$HOST_HOME/.config"
    as_user "git clone --depth 1 --quiet '$SUCKLESS/$name' '$source'"
  fi
  [[ $name != dmenu ]] || move_dmenu_to_bottom "${TARGET%/}$source"
  as_user "make -C '$source'"
  in_target make -C "$source" install
}

write_block() {
  local file=$1 marker=$2 content=$3 rest
  touch "$file"
  if grep -Fxq "# BEGIN $marker" "$file"; then
    grep -Fxq "# END $marker" "$file" || die "Unterminated $marker block in $file"
  fi
  rest=$(sed "/^# BEGIN $marker\$/,/^# END $marker\$/d" "$file")
  printf '%s\n# BEGIN %s\n%s\n# END %s\n' "$rest" "$marker" "$content" "$marker" > "$file"
  chown "$USER_ID:$GROUP_ID" "$file"
}

install_dotfiles() {
  local prompt="PS1='\[\e[1;32m\]\u@\h\[\e[0m\]:\[\e[1;34m\]\w \[\e[1;34m\]\$\[\e[0m\] '"
  local autostart='if [[ -z $DISPLAY && $(tty) == /dev/tty1 ]]; then
  startx
fi'
  [[ -f $REPO/Files/xinitrc ]] || die "Missing $REPO/Files/xinitrc"
  install -d -o "$USER_ID" -g "$GROUP_ID" "$HOST_HOME/.config"
  install -m 644 -o "$USER_ID" -g "$GROUP_ID" "$REPO/Files/xinitrc" "$HOST_HOME/.xinitrc"
  write_block "$HOST_HOME/.bash_profile" artix-graphical "$autostart"
  touch "$HOST_HOME/.bashrc"
  sed -i -e '/^[[:space:]]*#[[:space:]]*PS1=/d' -e '/^PS1=/d' "$HOST_HOME/.bashrc"
  write_block "$HOST_HOME/.bashrc" artix-prompt "$prompt"
}

main() {
  local tool
  [[ $EUID -eq 0 ]] || die "Run as root or via sudo."
  [[ -n $USER_NAME ]] || die "Target user required (arg 2 or SUDO_USER)."
  load_user

  step "Installing graphical packages"
  install_packages
  step "Building suckless tools"
  for tool in dmenu dwm st; do build_tool "$tool"; done
  step "Installing dotfiles"
  install_dotfiles
  [[ $TARGET != / ]] || success "Graphical Environment complete."
}

main "$@"
