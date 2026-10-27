#!/system/bin/sh
# Keep public mod sources editable over USB while the injected loader reads
# ordinary files in each game's private directory. Never bind or symlink.
for PUB in /data/media/0/UnrealModloader/*; do
  [ -d "$PUB/mods" ] || continue
  PKG=${PUB##*/}
  case "$PKG" in *.*) ;; *) continue ;; esac
  APP="/data/user/0/$PKG"
  [ -d "$APP" ] || continue
  DEST="$APP/files/modloader"
  OWNER=$(stat -c '%u:%g' "$APP" 2>/dev/null)
  [ -n "$OWNER" ] || continue
  mkdir -p "$DEST/mods" || continue
  cp -a "$PUB/mods/." "$DEST/mods/" || continue
  chown -R "$OWNER" "$DEST"
  chmod -R u+rwX "$DEST"
  restorecon -R "$DEST" >/dev/null 2>&1
  log -t UMLCopy "copied mods for $PKG to app files"
done
