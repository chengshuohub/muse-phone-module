#!/system/bin/sh
# 浏览器界面的命令通道：仅接受本机 + 随机链接（2 小时有效），校验过才以 root 执行。
# 请求体是 base64 的命令；回包三行：退出码 / base64(输出) / base64(错误)。
BASE=/data/adb/muse-webui
TOKEN_FILE=$BASE/token

fail() { # $1=状态码 $2=说明
  printf 'Status: %s\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n%s\n' "$1" "$2"
  exit 0
}

[ "$REQUEST_METHOD" = POST ] || fail 405 '只接受 POST'
case "$REMOTE_ADDR" in 127.0.0.1|::1) ;; *) fail 403 '只接受本机访问';; esac

_tok=""
case "$QUERY_STRING" in
  t=*) _tok=${QUERY_STRING#t=}; _tok=${_tok%%&*};;
esac
_saved=$(cat "$TOKEN_FILE" 2>/dev/null)
[ -n "$_saved" ] && [ "$_tok" = "$_saved" ] || fail 403 '链接无效，重新点击模块的「执行」'

_mtime=$(stat -c %Y "$TOKEN_FILE" 2>/dev/null)
case "$_mtime" in ''|*[!0-9]*) _mtime=$(date -r "$TOKEN_FILE" +%s 2>/dev/null);; esac
_now=$(date +%s 2>/dev/null)
case "$_mtime" in ''|*[!0-9]*) fail 403 '链接状态无法读取，重新点击模块的「执行」';; esac
case "$_now" in ''|*[!0-9]*) fail 500 '设备时间无法读取';; esac
_age=$((_now - _mtime))
if [ "$_age" -lt 0 ] || [ "$_age" -gt 7200 ]; then
  fail 403 '链接已过期，重新点击模块的「执行」'
fi

_len=$CONTENT_LENGTH
case "$_len" in ''|*[!0-9]*) fail 400 '请求长度不正确';; esac
if [ "$_len" -lt 1 ] || [ "$_len" -gt 1048576 ]; then
  fail 413 '命令太长'
fi

_tmp=$(mktemp -d "$BASE/.cgi.XXXXXX" 2>/dev/null) || fail 500 '临时目录建不了'
chmod 700 "$_tmp" 2>/dev/null
trap 'rm -rf "$_tmp"' EXIT INT TERM

dd bs=1 count="$_len" of="$_tmp/cmd.b64" 2>/dev/null
base64 -d "$_tmp/cmd.b64" > "$_tmp/cmd.sh" 2>/dev/null || fail 400 '命令解码失败'
[ -s "$_tmp/cmd.sh" ] || fail 400 '命令是空的'

sh "$_tmp/cmd.sh" > "$_tmp/out" 2> "$_tmp/err"
_rc=$?

printf 'Status: 200\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n'
printf '%s\n' "$_rc"
base64 "$_tmp/out" 2>/dev/null | tr -d '\n'
printf '\n'
base64 "$_tmp/err" 2>/dev/null | tr -d '\n'
printf '\n'
