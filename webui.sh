#!/system/bin/sh
# 浏览器打开界面：本地网页服务（仅绑定 127.0.0.1）+ 随机链接（2 小时有效）
# 界面命令走 cgi-bin/exec（webui-cgi.sh），校验随机链接后才以 root 执行；
# 请勿的设备应用连得上本机端口也拿不到链接，执行不了。每次点击执行换新链接，旧链接作废。
MODDIR=${0%/*}
[ -f "$MODDIR/webroot/index.html" ] || MODDIR=/data/adb/modules/muse-phone
BASE=/data/adb/muse-webui
WWW=$BASE/www
TOKEN_FILE=$BASE/token
PID_FILE=$BASE/httpd.pid

# 找带 httpd 的 busybox（KernelSU / Magisk / APatch 自带的都有）
BB=""
for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox busybox; do
  _p=$(command -v "$b" 2>/dev/null) || _p=""
  [ -n "$_p" ] || _p=$b
  if [ -x "$_p" ] && "$_p" --list 2>/dev/null | grep -qx httpd; then BB=$_p; break; fi
done
if [ -z "$BB" ]; then
  echo "❌ 未找到带网页服务的 busybox，浏览器打开失败。请点击模块的「打开」进界面。"
  exit 1
fi
if [ ! -f "$MODDIR/webroot/index.html" ] || [ ! -f "$MODDIR/webui-cgi.sh" ]; then
  echo "❌ 模块界面文件缺失，浏览器打开失败。建议重新安装模块。"
  exit 1
fi

mkdir -p "$WWW/cgi-bin" 2>/dev/null
chmod 700 "$BASE" "$WWW" "$WWW/cgi-bin" 2>/dev/null
cp "$MODDIR/webroot/index.html" "$WWW/index.html" 2>/dev/null
cp "$MODDIR/webui-cgi.sh" "$WWW/cgi-bin/exec" 2>/dev/null
chmod 644 "$WWW/index.html" 2>/dev/null
chmod 755 "$WWW/cgi-bin/exec" 2>/dev/null
if [ ! -s "$WWW/index.html" ] || [ ! -x "$WWW/cgi-bin/exec" ]; then
  echo "❌ 界面文件准备失败，浏览器打开失败。请点击模块的「打开」进界面。"
  exit 1
fi

# 随机链接：16 字节随机数，写文件 600 权限，旧链接立刻作废
TOKEN=$(head -c 16 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')
case "$TOKEN" in *[!0-9a-f]*|'') TOKEN="";; esac
if [ "${#TOKEN}" != 32 ]; then
  echo "❌ 随机链接生成失败，浏览器打开失败。请点击模块的「打开」进界面。"
  exit 1
fi
umask 077
printf '%s\n' "$TOKEN" > "$TOKEN_FILE.tmp.$$" 2>/dev/null && mv "$TOKEN_FILE.tmp.$$" "$TOKEN_FILE" 2>/dev/null
chmod 600 "$TOKEN_FILE" 2>/dev/null
if [ "$(cat "$TOKEN_FILE" 2>/dev/null)" != "$TOKEN" ]; then
  echo "❌ 随机链接保存失败，浏览器打开失败。请点击模块的「打开」进界面。"
  exit 1
fi

# 停止上一次的网页服务（只杀自己记的、命令行对得上的进程，不误杀他人）
_oldpid=$(cat "$PID_FILE" 2>/dev/null)
case "$_oldpid" in ''|*[!0-9]*) _oldpid="";; esac
if [ -n "$_oldpid" ] && [ -d "/proc/$_oldpid" ]; then
  if tr '\0' ' ' < "/proc/$_oldpid/cmdline" 2>/dev/null | grep -q 'httpd.*muse-webui'; then
    kill "$_oldpid" 2>/dev/null
    _w=0
    while [ $_w -lt 3 ] && kill -0 "$_oldpid" 2>/dev/null; do sleep 1; _w=$((_w+1)); done
    kill -9 "$_oldpid" 2>/dev/null
  fi
fi
rm -f "$PID_FILE"

# 启动服务并实测能打开界面才拉浏览器，不会误报成功；端口被占就更换为下一个
PORT=""
for p in 18765 18766 18767 18768 18769; do
  nohup "$BB" httpd -f -p "127.0.0.1:$p" -h "$WWW" >/dev/null 2>&1 &
  _pid=$!
  sleep 1
  if kill -0 "$_pid" 2>/dev/null && "$BB" wget -q -T 3 -O - "http://127.0.0.1:$p/" 2>/dev/null | grep -q 'Muse 手机助手'; then
    PORT=$p
    echo "$_pid" > "$PID_FILE"
    chmod 600 "$PID_FILE" 2>/dev/null
    break
  fi
  kill "$_pid" 2>/dev/null
done
if [ -z "$PORT" ]; then
  echo "❌ 本地网页服务启动失败（端口被占或被拦截），浏览器打开失败。请点击模块的「打开」进界面。"
  exit 1
fi

URL="http://127.0.0.1:$PORT/?t=$TOKEN"
_out=$(am start --user 0 -a android.intent.action.VIEW -d "$URL" 2>&1)
_rc=$?
case "$_out" in *Error*|*error*) _rc=1;; esac
if [ "$_rc" = 0 ]; then
  echo "✅ 界面已在浏览器打开（链接 2 小时有效，过期重新点击执行）"
else
  echo "⚠️ 网页服务已启动，但自动打开浏览器失败。手动在浏览器打开："
  echo "$URL"
  echo "（链接仅在本机有效、2 小时过期，请勿发送给他人）"
fi
