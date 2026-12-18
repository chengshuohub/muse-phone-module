#!/system/bin/sh
# 通知转发记录：解析 dumpsys notification 新通知，去重追加到本地日志（Muse 经隧道读）
LOG=/data/adb/muse-notifications.log
SEEN=/data/adb/.muse-notify.seen
[ -f /data/adb/muse-notify.enabled ] || exit 0
touch "$LOG" "$SEEN" 2>/dev/null
chmod 600 "$LOG" "$SEEN" 2>/dev/null
dumpsys notification --noredact 2>/dev/null | awk '
  /NotificationRecord\(/ {
    pkg=""; id="";
    if (match($0,/pkg=[^ ]+/)) pkg=substr($0,RSTART+4,RLENGTH-4);
    if (match($0,/ id=[^ ]+/)) id=substr($0,RSTART+4,RLENGTH-4);
    title=""; text=""; next
  }
  /android\.title=String \(/ {
    line=$0; sub(/.*android\.title=String \(/,"",line); sub(/\)[[:space:]]*$/,"",line); title=line; next
  }
  /android\.(text|bigText)=String \(/ {
    line=$0; sub(/.*android\.(text|bigText)=String \(/,"",line); sub(/\)[[:space:]]*$/,"",line);
    if (text=="") text=line;
    if (pkg!="" && (title!="" || text!="")) print pkg "\t" id "\t" title "\t" text;
    next
  }
' | while IFS="$(printf '\t')" read -r pkg id title text; do
  [ -n "$pkg" ] || continue
  key=$(printf '%s|%s|%s|%s' "$pkg" "$id" "$title" "$text" | md5sum 2>/dev/null | cut -d' ' -f1)
  [ -n "$key" ] || continue
  grep -qx "$key" "$SEEN" 2>/dev/null && continue
  echo "$key" >> "$SEEN"
  printf '%s [%s] %s %s\n' "$(date '+%F %T')" "$pkg" "$title" "$text" >> "$LOG"
done
# 只保留最近约 500 条 / 500 个去重键
tail -n 500 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
tail -n 500 "$SEEN" > "$SEEN.tmp" 2>/dev/null && mv "$SEEN.tmp" "$SEEN"
chmod 600 "$LOG" "$SEEN" 2>/dev/null
