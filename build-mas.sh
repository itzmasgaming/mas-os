#!/usr/bin/env bash
# build-mas.sh - builds the MAS OS ISO (Arch Linux base, XFCE desktop, Wine).
# Boot the ISO: the first-time setup starts by itself and installs MAS. There is no installer to open.
# Run it on Arch Linux (or inside an Arch Linux container) as root:
#     sudo bash build-mas.sh
# The finished ISO is written to ./out/
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-/var/tmp/mas-build}"
OUT="${OUT:-$HERE/out}"
PROFILE="$WORK/profile"

if [[ $EUID -ne 0 ]]; then
  echo "Run this as root:  sudo bash build-mas.sh" >&2
  exit 1
fi
if ! command -v pacman >/dev/null 2>&1; then
  echo "This script must run on Arch Linux (or in an Arch Linux container)." >&2
  exit 1
fi
if [[ -z "$WORK" || "$WORK" == "/" ]]; then
  echo "WORK must not be empty or /" >&2
  exit 1
fi

echo "==> Installing build tools (archiso, python for the script checks below)"
# "python" is needed here on the BUILD machine/container itself, for the bug-105 syntax check
# further down (py_compile) - archlinux:latest does not ship python3 by default, and archiso does
# not pull it in either, so that check would otherwise fail on every .py script with
# "python3: command not found" before a single real ISO package gets installed.
pacman -Syu --noconfirm --needed archiso python

echo "==> Preparing a clean build folder: $WORK"
rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"
cp -r /usr/share/archiso/configs/releng "$PROFILE"

echo "==> Branding the ISO"
# bug 103: the ISO's file name only ever had the build date in it (iso_version), never the actual
# MAS version, so there was no way to tell which MAS version an ISO contains just by its name.
MAS_VERSION="$(sed -n 's/^VERSION=//p' "$HERE/overlay/etc/mas-release" | head -1)"
MAS_VERSION="${MAS_VERSION:-0.0.0}"
sed -i 's/^iso_name=.*/iso_name="mas"/' "$PROFILE/profiledef.sh"
sed -i "s/^iso_version=.*/iso_version=\"${MAS_VERSION}-\$(date +%Y%m%d)\"/" "$PROFILE/profiledef.sh"
sed -i "s/^iso_label=.*/iso_label=\"MAS_${MAS_VERSION//./}_\$(date +%Y%m)\"/" "$PROFILE/profiledef.sh"
sed -i 's/^iso_publisher=.*/iso_publisher="MAS OS"/' "$PROFILE/profiledef.sh"
sed -i 's/^iso_application=.*/iso_application="MAS OS live and installer"/' "$PROFILE/profiledef.sh"
for d in syslinux grub efiboot; do
  if [[ -d "$PROFILE/$d" ]]; then
    grep -rl "Arch Linux" "$PROFILE/$d" 2>/dev/null | xargs -r sed -i 's/Arch Linux/MAS OS/g' || true
  fi
done
if [[ -f "$HERE/assets/splash.png" && -f "$PROFILE/syslinux/splash.png" ]]; then
  cp "$HERE/assets/splash.png" "$PROFILE/syslinux/splash.png"
fi

echo "==> Enabling the 32-bit (multilib) repository for Wine and games"
sed -i '/^#\[multilib\]/{s/^#//;n;s/^#//}' "$PROFILE/pacman.conf"
if ! grep -q '^\[multilib\]' "$PROFILE/pacman.conf"; then
  printf '\n[multilib]\nInclude = /etc/pacman.d/mirrorlist\n' >> "$PROFILE/pacman.conf"
fi

echo "==> Choosing packages"
# Check names against the ISO's own repositories (with multilib), not the build machine's.
# bug 104: "--config" alone still reads and writes the build machine's OWN pacman database
# (/var/lib/pacman) unless "--dbpath" is also set - so this "-Sy" was quietly syncing the host's
# real package database against the ISO's repo list. Give it its own throwaway database instead,
# so this can never leave the host (or a long-lived container) in a partial-upgrade state.
PACDB="$WORK/pacman-db"; mkdir -p "$PACDB"
pacman --config "$PROFILE/pacman.conf" --dbpath "$PACDB" -Sy >/dev/null 2>&1 || pacman --config "$PROFILE/pacman.conf" --dbpath "$PACDB" -Sy
have_pkg() { pacman --config "$PROFILE/pacman.conf" --dbpath "$PACDB" -Si "$1" >/dev/null 2>&1; }
missing=()
while read -r pkg; do have_pkg "$pkg" || missing+=("$pkg"); done < <(grep -vE '^\s*(#|$)' "$HERE/packages.txt")
if [[ ${#missing[@]} -gt 0 ]]; then
  echo "These packages from packages.txt do not exist in the Arch repositories: ${missing[*]}" >&2
  echo "Move them to optional.txt or fix the names." >&2
  exit 1
fi
PKGFILE="$PROFILE/packages.x86_64"
if [[ -n "$(tail -c1 "$PKGFILE")" ]]; then echo >> "$PKGFILE"; fi
{
  echo "# --- MAS OS packages ---"
  grep -vE '^\s*(#|$)' "$HERE/packages.txt"
} >> "$PKGFILE"
# VirtualBox: the full guest tools (clipboard, window resizing) replace the "-nox" ones from the base ISO
if have_pkg virtualbox-guest-utils; then
  sed -i '/^virtualbox-guest-utils-nox$/d' "$PKGFILE"
  echo "virtualbox-guest-utils" >> "$PKGFILE"
fi
HAVE_PLYMOUTH=0
while read -r pkg; do
  if have_pkg "$pkg"; then
    echo "$pkg" >> "$PKGFILE"
    if [[ "$pkg" == "plymouth" ]]; then HAVE_PLYMOUTH=1; fi
  else
    echo "    (optional package not found, skipping: $pkg)"
  fi
done < <(grep -vE '^\s*(#|$)' "$HERE/optional.txt")
sort -u -o "$PKGFILE.sorted" <(grep -vE '^\s*(#|$)' "$PKGFILE") && mv "$PKGFILE.sorted" "$PKGFILE"

# bug 105: nothing ever checked that every script under overlay/usr/local/bin actually parses -
# a typo could ship straight to the ISO and only be found after someone booted it. Catch it here.
echo "==> Checking every script in overlay/usr/local/bin for syntax errors"
bad=()
for f in "$HERE"/overlay/usr/local/bin/*; do
  [[ -f "$f" ]] || continue
  head1="$(head -c 64 "$f")"
  case "$head1" in
    '#!/usr/bin/python3'*|'#!/usr/bin/env python3'*)
      python3 -m py_compile "$f" 2>/tmp/mas-synerr.$$ || { bad+=("$f: $(cat /tmp/mas-synerr.$$)"); }; rm -f /tmp/mas-synerr.$$ ;;
    '#!/usr/bin/env bash'*|'#!/bin/bash'*|'#!'*'bash'*)
      bash -n "$f" 2>/tmp/mas-synerr.$$ || { bad+=("$f: $(cat /tmp/mas-synerr.$$)"); }; rm -f /tmp/mas-synerr.$$ ;;
  esac
done
find "$HERE/overlay" -depth -iname '__pycache__' -exec rm -rf {} +    # py_compile above just made some
if [[ ${#bad[@]} -gt 0 ]]; then
  echo "These scripts do not parse - fix them before building:" >&2
  printf '%s\n' "${bad[@]}" >&2
  exit 1
fi

# bug 106: nothing checked that the packages MAS's own scripts actually call for were included, so
# a missing-app bug like #20-31 could ship again without anyone noticing until someone tried it.
echo "==> Checking that packages MAS's own scripts rely on are included"
declare -A NEEDS_PKG=(
  [mousepad]=mousepad [ristretto]=ristretto [evince]=evince [galculator]=galculator
  [xfce4-screenshooter]=xfce4-screenshooter [parole]=parole [xdg-user-dirs]=xdg-user-dirs
  [gnome-disks]=gnome-disk-utility [bluetoothctl]=bluez [lpstat]=cups [file-roller]=file-roller
  [redshift]=redshift [zbarcam]=zbar [twm]=xorg-twm [qrencode]=qrencode [wine]=wine [zenity]=zenity
)
have_in_lists() { grep -qxE "$1" "$HERE/packages.txt" "$HERE/optional.txt" 2>/dev/null; }
missing_for_scripts=()
for bin in "${!NEEDS_PKG[@]}"; do
  pkg="${NEEDS_PKG[$bin]}"
  if grep -rlq -- "$bin" "$HERE"/overlay/usr/local/bin/* 2>/dev/null && ! have_in_lists "$pkg"; then
    missing_for_scripts+=("$bin -> $pkg")
  fi
done
if [[ ${#missing_for_scripts[@]} -gt 0 ]]; then
  echo "A script calls a program whose package is not in packages.txt or optional.txt:" >&2
  printf '  %s\n' "${missing_for_scripts[@]}" >&2
  exit 1
fi

echo "==> Adding the MAS layer (setup screen, installer, login screen, launchers, firewall, shield)"
AIR="$PROFILE/airootfs"
# bug 100: leftover __pycache__/*.pyc from testing scripts locally used to get copied straight into
# the ISO (and from there into every update .tar.gz too, via make-update.sh). Never ship them.
find "$HERE/overlay" -depth -iname '__pycache__' -exec rm -rf {} +
cp -a "$HERE/overlay/." "$AIR/"
find "$AIR" -depth -iname '__pycache__' -exec rm -rf {} +
cp -a "$HERE/live/." "$AIR/"
# Leftovers from an older upload of this kit (files from a zip are added over old ones, never removed)
rm -f "$AIR/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml"
mkdir -p "$AIR/var/lib/mas" "$AIR/home/mas"
# Settings that XFCE's own packages also ship (the theme) go in the account's home, not in /etc,
# otherwise pacman stops with "conflicting files". New accounts get them through /etc/skel.
chmod 0755 "$AIR"/etc/skel/Desktop/*.desktop   # XFCE only starts desktop launchers that are executable
cp -a "$AIR/etc/skel/." "$AIR/home/mas/"
# The live account "mas" has no password and is never asked for an administrator password
: > "$AIR/var/lib/mas/default-open"
# The login screen reads this list to show a "Sign In" button for accounts without a password
echo mas > "$AIR/var/lib/mas/passwordless"
chmod 644 "$AIR/var/lib/mas/passwordless"

echo "==> Creating the live user 'mas'"
ensure_line() { # file, key, line  (adds the line if no line starts with "key:")
  touch "$1"
  grep -q "^$2:" "$1" || printf '%s\n' "$3" >> "$1"
}
ensure_line "$AIR/etc/passwd"  root 'root:x:0:0:root:/root:/usr/bin/bash'
ensure_line "$AIR/etc/shadow"  root 'root::14871::::::'
ensure_line "$AIR/etc/group"   root 'root:x:0:root'
ensure_line "$AIR/etc/gshadow" root 'root:!*::root'
ensure_line "$AIR/etc/passwd"  mas  'mas:x:1000:1000:MAS:/home/mas:/bin/bash'
ensure_line "$AIR/etc/shadow"  mas  'mas::14871::::::'
ensure_line "$AIR/etc/group"   mas  'mas:x:1000:'
ensure_line "$AIR/etc/gshadow" mas  'mas:!*::'
# The live account is an administrator (group wheel), like an installed "mas"
add_member() { # file group user  (adds the user to the 4th field of the group line)
  awk -F: -v OFS=: -v g="$2" -v u="$3" '$1==g { n=split($4,a,","); f=0; for(i=1;i<=n;i++) if(a[i]==u) f=1; if(!f) $4=($4==""?u:$4","u) } {print}' "$1" > "$1.new"
  cat "$1.new" > "$1"; rm -f "$1.new"
}
ensure_line "$AIR/etc/group"   wheel 'wheel:x:998:'
ensure_line "$AIR/etc/gshadow" wheel 'wheel:!*::'
add_member "$AIR/etc/group"   wheel mas
add_member "$AIR/etc/gshadow" wheel mas

echo "==> Removing remote-login leftovers of the base ISO (no open ports)"
find "$AIR/etc/systemd/system" -name 'sshd.service' -delete 2>/dev/null || true
rm -f "$AIR/etc/ssh/sshd_config.d/10-archiso.conf"

echo "==> Turning on services"
SYS="$AIR/etc/systemd/system"
mkdir -p "$SYS/multi-user.target.wants"
# MAS uses NetworkManager, so remove the network services the base ISO enables
find "$SYS" \( -name 'systemd-networkd*' -o -name 'dbus-org.freedesktop.network1.service' -o -name 'iwd.service' \) -delete 2>/dev/null || true
ln -sf /usr/lib/systemd/system/graphical.target       "$SYS/default.target"
ln -sf /usr/lib/systemd/system/sddm.service           "$SYS/display-manager.service"
ln -sf /usr/lib/systemd/system/NetworkManager.service "$SYS/multi-user.target.wants/NetworkManager.service"
ln -sf /usr/lib/systemd/system/nftables.service       "$SYS/multi-user.target.wants/nftables.service"
# live only: if MAS is already installed on a disk, start it instead of showing the setup again
ln -sf /etc/systemd/system/mas-live-boot.service      "$SYS/multi-user.target.wants/mas-live-boot.service"
# login screen safety net: falls back to the plain SDDM login if the MAS login theme is broken
ln -sf /etc/systemd/system/mas-theme-check.service    "$SYS/multi-user.target.wants/mas-theme-check.service"
ln -sf /etc/systemd/system/mas-theme-guard.service    "$SYS/multi-user.target.wants/mas-theme-guard.service"
ln -sf /etc/systemd/system/mas-keyblink.service       "$SYS/multi-user.target.wants/mas-keyblink.service"

if [[ $HAVE_PLYMOUTH -eq 1 ]]; then
  echo "==> Boot logo (Plymouth) instead of the [ OK ] text"
  MKCONF="$AIR/etc/mkinitcpio.conf.d/archiso.conf"
  if [[ -f "$MKCONF" ]] && ! grep -q plymouth "$MKCONF"; then
    sed -i '/^HOOKS=/ s/\budev\b/udev plymouth/' "$MKCONF"
  fi
  # "quiet splash" in the boot menus (BIOS syslinux, grub, UEFI systemd-boot)
  for f in "$PROFILE"/syslinux/*.cfg "$PROFILE"/grub/*.cfg "$PROFILE"/efiboot/loader/entries/*.conf; do
    if [[ -f "$f" ]] && grep -q 'archisobasedir=' "$f" && ! grep -q 'splash' "$f"; then
      sed -i 's/archisobasedir=/quiet splash loglevel=3 vt.global_cursor_default=0 rd.udev.log_level=3 systemd.show_status=false rd.systemd.show_status=false archisobasedir=/' "$f"
    fi
  done
fi

echo "==> File permissions"
PERMS="$WORK/perms.txt"
{
  echo '  ["/etc/sudoers.d/mas-live"]="0:0:0440"'
  echo '  ["/etc/sudoers.d/10-mas-wheel"]="0:0:0440"'
  echo '  ["/etc/sudoers.d/20-mas-update"]="0:0:0440"'
  for f in "$AIR"/etc/skel/Desktop/*.desktop; do echo "  [\"/etc/skel/Desktop/$(basename "$f")\"]=\"0:0:0755\""; done
  echo '  ["/home/mas"]="1000:1000:0700"'
  while IFS= read -r p; do
    rel="/home/mas/${p#"$AIR"/home/mas/}"
    if [[ -d "$p" || "$p" == */Desktop/*.desktop ]]; then echo "  [\"$rel\"]=\"1000:1000:0755\""; else echo "  [\"$rel\"]=\"1000:1000:0644\""; fi
  done < <(find "$AIR/home/mas" -mindepth 1)
  for f in "$HERE"/overlay/usr/local/bin/*; do
    # bug 101: __pycache__ is cleaned out well before this point (see "bug 100" above), but this
    # loop would otherwise treat any junk folder that landed here as if it were a program and hand
    # it a 0755 entry - skip anything that is not an actual file, just in case.
    [[ -f "$f" ]] || continue
    echo "  [\"/usr/local/bin/$(basename "$f")\"]=\"0:0:0755\""
  done
} > "$PERMS"
sed -i '/^file_permissions=(/r '"$PERMS" "$PROFILE/profiledef.sh"

echo "==> Building the ISO (this takes a while)"
mkarchiso -v -w "$WORK/tmp" -o "$OUT" "$PROFILE"

( cd "$OUT" && sha256sum mas-*.iso > SHA256SUMS )
echo
echo "Done. Your ISO:"
ls -lh "$OUT"/mas-*.iso
