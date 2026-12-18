#!/system/bin/sh
# 点击版本号检测最新：真去读 GitHub 最新 Release 的 module.prop 的 version。
# v1.0 改 @latest：CDN 中转源（jsDelivr）读最新 Release 标签，不再读 @main；
# @main 分支文件将被 CDN 长时间缓存（曾缓存旧版号），@latest 跟随最新 Release。
# 本设备直连 GitHub 被墙、未开启代理时也能测；中转源无法读取再依次试
# 用户自己配的中转域名、GitHub 直连、系统代理、本机常见代理端口。
# 不写死任何人的域名/代理端口；只读公开文件，不带密钥；
# 都无法读取就明确提示 FAIL，不编版本号。仅在点击版本号时运行，不后台测。
GH_PATH="chengshuohub/muse-phone-module@latest/module.prop"
RAW_URL="https://raw.githubusercontent.com/chengshuohub/muse-phone-module/main/module.prop"

fetch() {
  # $1 = url, $2 = proxy url or empty, $3 = timeout sec
  _url=$1; _proxy=$2; _to=${3:-8}
  if command -v curl >/dev/null 2>&1; then
    if [ -n "$_proxy" ]; then curl -fsSL --max-time "$_to" -x "$_proxy" "$_url" 2>/dev/null
    else curl -fsSL --max-time "$_to" --noproxy '*' "$_url" 2>/dev/null; fi
    return
  fi
  case "$_proxy" in socks*) return 1;; esac
  if command -v wget >/dev/null 2>&1; then
    if [ -n "$_proxy" ]; then https_proxy="$_proxy" http_proxy="$_proxy" wget -qO- -T "$_to" "$_url" 2>/dev/null
    else wget -qO- -T "$_to" "$_url" 2>/dev/null; fi
    return
  fi
  for bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$bb" ]; then
      if [ -n "$_proxy" ]; then https_proxy="$_proxy" http_proxy="$_proxy" "$bb" wget -qO- -T "$_to" "$_url" 2>/dev/null
      else "$bb" wget -qO- -T "$_to" "$_url" 2>/dev/null; fi
      return
    fi
  done
  return 1
}

try() {
  # $1 = url, $2 = proxy or empty, $3 = timeout
  out=$(fetch "$1" "$2" "$3")
  ver=$(printf '%s\n' "$out" | grep '^version=' | head -n 1 | cut -d= -f2- | tr -d ' \r')
  case "$ver" in
    v[0-9]*.[0-9]*) echo "latest=$ver"; exit 0;;
  esac
  ver=$(printf '%s\n' "$out" | tr -d ' \r' | grep -E '^v[0-9]+\.[0-9]+(\.[0-9]+)?$' | head -n 1)
  case "$ver" in
    v[0-9]*.[0-9]*) echo "latest=$ver"; exit 0;;
  esac
}

# 1) CDN 中转源（jsDelivr 镜像 GitHub 仓库文件，无需代理）
for cdn in cdn.jsdelivr.net fastly.jsdelivr.net gcore.jsdelivr.net; do
  try "https://$cdn/gh/$GH_PATH" "" 8
done

# 2) 用户自己配的中转域名（工具页「中转」里填写的，读 /data/adb/muse-relay.conf）。
#    服务器在中转域名下放了 muse-phone-version.txt 或 module.prop 时可读取；
#    未放就快速失败往下走，不影响后面的检测。
if [ -f /data/adb/muse-relay.conf ]; then
  _en=$(grep '^enabled=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
  _host=$(grep '^host=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
  _port=$(grep '^port=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
  case "$_port" in ''|*[!0-9]*) _port=443;; esac
  case "$_host" in
    ''|*[!A-Za-z0-9.-]*|.*|*..*) _host="";;
  esac
  if [ "$_en" = "1" ] && [ -n "$_host" ]; then
    try "https://$_host:$_port/muse-phone-version.txt" "" 5
    try "https://$_host:$_port/module.prop" "" 5
  fi
fi

# 3) GitHub 直连
try "$RAW_URL" "" 8

# 4) 系统代理设置
sp=$(settings get global http_proxy 2>/dev/null)
case "$sp" in ""|null|:0|*:0) ;; *:* ) try "$RAW_URL" "http://$sp" 8;; esac
[ -n "$https_proxy" ] && try "$RAW_URL" "$https_proxy" 8
[ -n "$HTTPS_PROXY" ] && try "$RAW_URL" "$HTTPS_PROXY" 8
[ -n "$all_proxy" ] && try "$RAW_URL" "$all_proxy" 8

# 5) 本机监听的常见代理端口
ports="7890 1080 8080 10809 20171 7891 8888 3128 1087 6152"
listening=""
if command -v ss >/dev/null 2>&1; then listening=$(ss -tln 2>/dev/null)
elif command -v netstat >/dev/null 2>&1; then listening=$(netstat -tln 2>/dev/null); fi
case "$listening" in *LISTEN*|*tcp*) known=1;; *) known=0;; esac
for p in $ports; do
  if [ "$known" = 1 ]; then
    printf '%s\n' "$listening" | grep -Eq "[:.]$p[[:space:]]" || continue
    try "$RAW_URL" "http://127.0.0.1:$p" 6
    try "$RAW_URL" "socks5h://127.0.0.1:$p" 6
  else
    try "$RAW_URL" "http://127.0.0.1:$p" 3
    try "$RAW_URL" "socks5h://127.0.0.1:$p" 3
  fi
done
echo "FAIL"; exit 1
