#!/usr/bin/env bash
# make-update.sh - makes an update for installed MAS systems.
#
#   ./make-update.sh 0.3.1 "What is new in this version" [reboot=yes|no] [system_upgrade=no|yes]
#
# It writes two files into ./dist/ :
#   mas-update-0.3.1.tar.gz   the changed files (taken from ./overlay)
#   updates.mas               the update list
# Then:
#   1. Make a release called v0.3.1 in the GitHub repo  itzmasgaming/mas-os-updates  and attach mas-update-0.3.1.tar.gz to it.
#   (new programs the update needs:  MAS_UPDATE_PACKAGES="python-xlib bubblewrap" ./make-update.sh ...)
#   (bug 107, a file an older version left behind that this one should delete:  MAS_UPDATE_REMOVE="usr/local/bin/old-tool" ./make-update.sh ...)
#   2. Put updates.mas in the main branch of that repo (replace the old one).
# Every installed MAS finds it within 24 hours and updates itself.
set -euo pipefail
cd "$(dirname "$0")"
VER="${1:?usage: ./make-update.sh VERSION \"notes\" [reboot=yes|no] [system_upgrade=no|yes]}"
NOTES="${2:-}"
REBOOT="${3:-yes}"
SYSUP="${4:-no}"
REPO="${MAS_UPDATE_REPO:-itzmasgaming/mas-os-updates}"
[[ "$VER" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "VERSION must look like 0.3.1" >&2; exit 1; }

# only these places can be updated (the updater refuses anything else - see mas-update's own ALLOWED)
# bug 108: this used to leave out etc/mas-release, etc/nftables.conf and sddm's own config entirely,
# and only the one literal sudoers file "20-mas-update" - an update could never fix any of the rest.
PATHS=(usr/local/bin usr/share/mas usr/share/themes usr/share/icons usr/share/applications usr/share/sddm/themes/mas
       usr/share/plymouth/themes/mas etc/skel etc/xdg etc/mas-release etc/nftables.conf etc/sddm.conf.d
       etc/polkit-1/rules.d/49-mas-default-open.rules)
# (the patterns must be looked up INSIDE overlay/ - before, the sudoers and service files were never included)
for f in overlay/etc/systemd/system/mas-*.service overlay/etc/systemd/system/mas-*.timer overlay/etc/sudoers.d/[0-9]*-mas-* overlay/etc/sudoers.d/mas-*; do
  [[ -e $f ]] && PATHS+=("${f#overlay/}")
done
# bug 100: a __pycache__ left over from testing a script locally used to get packed into every
# update .tar.gz (confirmed in mas-update-0.3.10.tar.gz) - clean it out of overlay/ before packaging.
find overlay -depth -iname '__pycache__' -exec rm -rf {} +

mkdir -p dist
# bug 102: dist/ used to keep every past run's mas-update-*.tar.gz and updates.mas sitting around,
# so an old release could get zipped up and shared by mistake along with the new one. Only the
# small file-hash manifest below (used for bug 111, right below) is meant to persist between runs.
rm -f dist/mas-update-*.tar.gz dist/updates.mas
OUT="dist/mas-update-$VER.tar.gz"

# bug 111: this used to hand the whole usr/share/icons directory (and everything else named in
# PATHS) to tar every single time, so an update that changed one script re-sent the entire icon
# set too. List the actual files under each allowed place, and only include ones that are new or
# whose content changed since the last release (tracked in dist/.manifest-prev.json). The very
# first release has no previous manifest, so everything goes in, same as before.
MANIFEST=dist/.manifest-prev.json
EXIST=()
python3 - "$MANIFEST" "${PATHS[@]}" > "$MANIFEST.new" <<'PY'
import hashlib, json, os, sys
manifest_path, paths = sys.argv[1], sys.argv[2:]
try:
    prev = json.load(open(manifest_path))
except Exception:
    prev = {}
cur = {}
changed = []
for p in paths:
    full = os.path.join('overlay', p)
    if os.path.isdir(full):
        for base, _dirs, files in os.walk(full):
            for fn in files:
                fp = os.path.join(base, fn)
                rel = os.path.relpath(fp, 'overlay')
                h = hashlib.sha256(open(fp, 'rb').read()).hexdigest()
                cur[rel] = h
                if prev.get(rel) != h:
                    changed.append(rel)
    elif os.path.isfile(full):
        rel = p
        h = hashlib.sha256(open(full, 'rb').read()).hexdigest()
        cur[rel] = h
        if prev.get(rel) != h:
            changed.append(rel)
json.dump(cur, open(manifest_path + '.cur', 'w'))
for rel in changed:
    print(rel)
PY
while IFS= read -r rel; do [[ -n "$rel" ]] && EXIST+=("$rel"); done < "$MANIFEST.new"
rm -f "$MANIFEST.new"
mv -f "$MANIFEST.cur" "$MANIFEST"
if [[ ${#EXIST[@]} -eq 0 ]]; then
  echo "Nothing under overlay/ changed since the last release - nothing to package." >&2
  exit 1
fi

EXTRA=()
if [[ -f post-update.sh ]]; then
  TMPX="$(mktemp -d)"; mkdir -p "$TMPX/.mas"; cp post-update.sh "$TMPX/.mas/post-update.sh"; chmod 755 "$TMPX/.mas/post-update.sh"; EXTRA=(-C "$TMPX" .mas/post-update.sh)
fi
tar --owner=0 --group=0 --numeric-owner -C overlay -czf "$OUT" "${EXIST[@]}" "${EXTRA[@]}"
SHA="$(sha256sum "$OUT" | cut -d' ' -f1)"
URL="https://github.com/$REPO/releases/download/v$VER/mas-update-$VER.tar.gz"
python3 - "$VER" "$NOTES" "$URL" "$SHA" "$REBOOT" "$SYSUP" "${MAS_UPDATE_PACKAGES:-}" "${MAS_UPDATE_REMOVE:-}" > dist/updates.mas <<'PY'
import json, sys, time
ver, notes, url, sha, reboot, sysup, pk, rm = sys.argv[1:9]
d = {"latest": ver, "released": time.strftime("%Y-%m-%d"), "notes": notes,
     "payload": {"url": url, "sha256": sha}, "reboot": reboot == "yes", "system_upgrade": sysup == "yes"}
if pk.strip(): d["packages"] = pk.split()      # new programs the update needs (installed with pacman)
if rm.strip(): d["remove"] = rm.split()        # bug 107: files an older version left behind, to delete
print(json.dumps(d, indent=2))
PY
echo "Made:"; ls -lh "$OUT" dist/updates.mas
echo
echo "Next: attach $OUT to a GitHub release named v$VER in $REPO, then upload dist/updates.mas to the main branch."
