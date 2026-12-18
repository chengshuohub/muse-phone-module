#!/system/bin/sh
# 跨设备实时画面接口：浏览器必须先以访问密码登录，取得随机会话后方可查看画面与操作。
BASE=/data/adb/muse-screen
PASS_HASH_FILE=$BASE/pass.hash
SESSION_FILE=$BASE/session
fail() { printf 'Status: %s\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n%s\n' "$1" "$2"; exit 0; }
param() { printf '%s' "$QUERY_STRING" | tr '&' '\n' | sed -n "s/^$1=//p" | head -n 1; }
action=$(param action)
[ -s "$PASS_HASH_FILE" ] || fail 503 '跨设备画面访问密码尚未设置'
auth_ok() {
  [ -s "$SESSION_FILE" ] || return 1
  _saved=$(sed -n '1p' "$SESSION_FILE" 2>/dev/null)
  _exp=$(sed -n '2p' "$SESSION_FILE" 2>/dev/null)
  _now=$(date +%s 2>/dev/null)
  case "$_exp" in ''|*[!0-9]*) return 1;; esac
  [ -n "$_saved" ] && [ "$_now" -lt "$_exp" ] || return 1
  case "; $HTTP_COOKIE" in *"; muse_screen=$_saved;"*|*"; muse_screen=$_saved") return 0;; *) return 1;; esac
}
if [ "$action" = login ]; then
  [ "$REQUEST_METHOD" = POST ] || fail 405 '仅接受 POST'
  _len=$CONTENT_LENGTH
  case "$_len" in ''|*[!0-9]*) fail 400 '请求长度不正确';; esac
  [ "$_len" -ge 9 ] && [ "$_len" -le 512 ] || fail 400 '请求长度不正确'
  _body=$(dd bs=1 count="$_len" 2>/dev/null)
  case "$_body" in password=*) _enc=${_body#password=};; *) fail 400 '请求格式不正确';; esac
  # 界面限制密码为字母、数字及 . _ -，浏览器表单编码后与原文一致，无需解码。
  _pass=$_enc
  case "$_pass" in ''|*[!A-Za-z0-9._-]*) fail 401 '密码不正确';; esac
  _hash=$(printf '%s' "$_pass" | sha256sum 2>/dev/null | cut -d' ' -f1)
  [ -n "$_hash" ] && [ "$_hash" = "$(cat "$PASS_HASH_FILE" 2>/dev/null)" ] || fail 401 '密码不正确'
  _token=$(head -c 24 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')
  case "$_token" in *[!0-9a-f]*|'') fail 500 '会话生成失败';; esac
  [ "${#_token}" = 48 ] || fail 500 '会话生成失败'
  _exp=$(( $(date +%s) + 7200 ))
  umask 077
  printf '%s\n%s\n' "$_token" "$_exp" > "$SESSION_FILE.tmp.$$" && mv "$SESSION_FILE.tmp.$$" "$SESSION_FILE" || fail 500 '会话保存失败'
  chmod 600 "$SESSION_FILE" 2>/dev/null
  printf 'Status: 200\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nSet-Cookie: muse_screen=%s; Path=/; Max-Age=7200; HttpOnly; SameSite=Strict\r\n\r\nok\n' "$_token"
  exit 0
fi
auth_ok || fail 401 '需要登录认证'
case "$action" in
  check)
    printf 'Status: 200\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\nok\n';;
  logout)
    [ "$REQUEST_METHOD" = POST ] || fail 405 '仅接受 POST'
    rm -f "$SESSION_FILE"
    printf 'Status: 200\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nSet-Cookie: muse_screen=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict\r\n\r\nok\n';;
  shot)
    _tmp=$BASE/.shot.$$.png
    if screencap -p "$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
      printf 'Status: 200\r\nContent-Type: image/png\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n'
      cat "$_tmp"
    else
      rm -f "$_tmp"; fail 500 '截图失败'
    fi
    rm -f "$_tmp";;
  tap)
    [ "$REQUEST_METHOD" = POST ] || fail 405 '仅接受 POST'
    _x=$(param x); _y=$(param y)
    case "$_x" in ''|*[!0-9.]*|*.*.*) fail 400 '坐标不正确';; esac
    case "$_y" in ''|*[!0-9.]*|*.*.*) fail 400 '坐标不正确';; esac
    _size=$(wm size 2>/dev/null | sed -n 's/.*: \([0-9][0-9]*\)x\([0-9][0-9]*\).*/\1 \2/p' | tail -n 1)
    set -- $_size
    case "$1$2" in ''|*[!0-9]*) fail 500 '屏幕尺寸无法读取';; esac
    _px=$(awk -v a="$_x" -v b="$1" 'BEGIN{if(a<0)a=0;if(a>1)a=1;printf "%d",a*b}')
    _py=$(awk -v a="$_y" -v b="$2" 'BEGIN{if(a<0)a=0;if(a>1)a=1;printf "%d",a*b}')
    input tap "$_px" "$_py" >/dev/null 2>&1 || fail 500 '点按执行失败'
    printf 'Status: 200\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\nok\n';;
  key)
    [ "$REQUEST_METHOD" = POST ] || fail 405 '仅接受 POST'
    case "$(param key)" in back) input keyevent KEYCODE_BACK;; home) input keyevent KEYCODE_HOME;; *) fail 400 '按键不正确';; esac
    printf 'Status: 200\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\nok\n';;
  *) fail 404 '接口不存在';;
esac
