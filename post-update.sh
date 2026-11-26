#!/bin/bash
# runs as root after the files of an update are in place
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable mas-keyblink.service >/dev/null 2>&1 || true
systemctl enable cups.socket bluetooth.service >/dev/null 2>&1 || true
update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
# accounts that already exist: use the busy pointer / new Files app in their desktop icons and taskbar buttons
# bug 112: a sed rewrite with no backup meant one wrong match could break a launcher with no way
# back. Keep a copy first, and put the original back if the rewrite leaves the file unparsable.
for h in /home/*; do
  for f in "$h"/Desktop/*.desktop "$h"/.config/xfce4/panel/launcher-*/*.desktop; do
    [ -f "$f" ] || continue
    cp -p "$f" "$f.mas-before-update" 2>/dev/null || continue
    sed -i -E 's#^Exec=thunar$#Exec=/usr/local/bin/mas-files#; s#^Exec=mas-files$#Exec=/usr/local/bin/mas-files#; /mas-launch/! s#^Exec=(/usr/local/bin/mas-(brave|files|restore|sandbox|ubuntu))#Exec=/usr/local/bin/mas-launch \1#' "$f" 2>/dev/null
    if python3 -c "
import configparser, sys
c = configparser.ConfigParser(interpolation=None, strict=False)
try:
    c.read(sys.argv[1])
    sys.exit(0 if 'Desktop Entry' in c and c['Desktop Entry'].get('Exec') else 1)
except Exception:
    sys.exit(1)
" "$f" 2>/dev/null; then
      rm -f "$f.mas-before-update"
    else
      mv -f "$f.mas-before-update" "$f" 2>/dev/null || true
      echo "post-update: left '$f' unchanged - the rewrite would have broken it" >&2
    fi
  done
done
exit 0
