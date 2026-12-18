#!/system/bin/sh
# 跨设备实时画面服务：仅绑定本机 127.0.0.1:18770。
# 独立画面隧道将该服务映射至用户服务器的公开画面端口 18770；浏览器须以访问密码登录认证。
# 主隧道的其他转发仍仅绑定服务器本地地址，不因画面入口公开而暴露。
MODDIR=${0%/*}
[ -f "$MODDIR/screen.html" ] || MODDIR=/data/adb/modules/muse-phone
BASE=/data/adb/muse-screen
WWW=$BASE/www
PID_FILE=$BASE/httpd.pid
PORT=18770
find_bb() {
  for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox busybox; do
    _p=$(command -v "$b" 2>/dev/null) || _p=""
    [ -n "$_p" ] || _p=$b
    if [ -x "$_p" ] && "$_p" --list 2>/dev/null | grep -qx httpd; then printf '%s' "$_p"; return 0; fi
  done
  return 1
}
running_pid() {
  _pid=$(cat "$PID_FILE" 2>/dev/null)
  case "$_pid" in ''|*[!0-9]*) return 1;; esac
  [ -d "/proc/$_pid" ] || return 1
  tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'httpd.*muse-screen' || return 1
  printf '%s' "$_pid"
}
stop_service() {
  _pid=$(running_pid) || { rm -f "$PID_FILE"; return 0; }
  kill "$_pid" 2>/dev/null
  _w=0; while [ $_w -lt 3 ] && kill -0 "$_pid" 2>/dev/null; do sleep 1; _w=$((_w+1)); done
  kill -9 "$_pid" 2>/dev/null
  rm -f "$PID_FILE"
}
start_service() {
  [ -s "$BASE/pass.hash" ] || { echo 'screen: 访问密码尚未设置，未启动'; return 1; }
  [ -f "$MODDIR/screen.html" ] && [ -f "$MODDIR/screen-cgi.sh" ] || { echo 'screen: 画面服务文件缺失，未启动'; return 1; }
  BB=$(find_bb) || { echo 'screen: 未找到带网页服务的 busybox，未启动'; return 1; }
  mkdir -p "$WWW/cgi-bin" 2>/dev/null || return 1
  chmod 700 "$BASE" "$WWW" "$WWW/cgi-bin" 2>/dev/null
  cp "$MODDIR/screen.html" "$WWW/index.html" 2>/dev/null
  cp "$MODDIR/screen-cgi.sh" "$WWW/cgi-bin/screen" 2>/dev/null
  chmod 644 "$WWW/index.html" 2>/dev/null
  chmod 755 "$WWW/cgi-bin/screen" 2>/dev/null
  [ -s "$WWW/index.html" ] && [ -x "$WWW/cgi-bin/screen" ] || return 1
  if running_pid >/dev/null; then
    # 文件可能已随热更新变化，重启以确保使用当前版本
    stop_service
  fi
  nohup "$BB" httpd -f -p "127.0.0.1:$PORT" -h "$WWW" >/dev/null 2>&1 &
  _pid=$!
  sleep 1
  if kill -0 "$_pid" 2>/dev/null && "$BB" wget -q -T 3 -O - "http://127.0.0.1:$PORT/" 2>/dev/null | grep -q 'Muse 实时画面'; then
    umask 077; printf '%s\n' "$_pid" > "$PID_FILE"; chmod 600 "$PID_FILE" 2>/dev/null
    echo "screen: 已启动 127.0.0.1:$PORT"
    return 0
  fi
  kill "$_pid" 2>/dev/null
  rm -f "$PID_FILE"
  echo 'screen: 启动失败（端口被占用或被拦截）'
  return 1
}
case "$1" in
  start) start_service;;
  stop) stop_service; echo 'screen: 已停止';;
  status) if running_pid >/dev/null; then echo running; else echo stopped; fi;;
  *) echo '用法: screen.sh start|stop|status'; exit 2;;
esac
