#!/system/bin/sh
# 点击版本号检测最新版本。仅在点击版本号时运行，不后台检测。
# 多来源读取并取最高有效版本，避免单一来源缓存旧版本时误报：
#   1) jsDelivr 最新 Release 标签的 module.prop（@latest）
#   2) jsDelivr 版本列表接口（仓库全部标签版本）
#   3) jsDelivr main 分支 module.prop
#   4) GitHub 最新 Release 接口的 tag_name（带防缓存参数）
#   5) GitHub main 分支 module.prop 原始文件（带防缓存参数）
#   6) 用户自己配置的中转域名下的版本文件（可选）
# 以上均无法读取时，再经系统代理与本机常见代理端口读取 GitHub 来源。
# 任一来源返回旧版本不会覆盖其他来源的新版本；全部失败输出 FAIL，
# 不编造版本号。只读公开文件，不携带密钥，不写死任何个人域名。
REPO="chengshuohub/muse-phone-module"
BEST=""
BEST_KEY=0
FOUND=0
TS=$(date +%s 2>/dev/null); case "$TS" in ''|*[!0-9]*) TS=0;; esac

fetch() {
  # $1 = url, $2 = proxy url or empty, $3 = timeout sec
  _url=$1; _proxy=$2; _to=${3:-8}
  if command -v curl >/dev/null 2>&1; then
    if [ -n "$_proxy" ]; then curl -fsSL --max-time "$_to" -x "$_proxy" -H 'Cache-Control: no-cache' "$_url" 2>/dev/null
    else curl -fsSL --max-time "$_to" --noproxy '*' -H 'Cache-Control: no-cache' "$_url" 2>/dev/null; fi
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

# 语义版本比较键：v主.次.修订 -> 主*1000000+次*1000+修订，正确处理 v1.10 > v1.2。
ver_key() {
  _v=$(printf '%s' "$1" | sed 's/^v//')
  _maj=$(printf '%s' "$_v" | cut -d. -f1)
  _min=$(printf '%s' "$_v" | cut -d. -f2)
  _pat=$(printf '%s' "$_v" | cut -d. -f3)
  case "$_maj" in ''|*[!0-9]*) echo 0; return;; esac
  case "$_min" in ''|*[!0-9]*) echo 0; return;; esac
  case "$_pat" in ''|*[!0-9]*) _pat=0;; esac
  echo $(( _maj * 1000000 + _min * 1000 + _pat ))
}

consider() {
  # $1 = 候选版本号（vX.Y 或 vX.Y.Z）；清洗尾随字符后仅保留最高有效版本
  set -- "$(printf '%s' "$1" | grep -o '^v[0-9][0-9]*\.[0-9][0-9]*\(\.[0-9][0-9]*\)\?' | head -n 1)"
  case "$1" in v[0-9]*.[0-9]*) ;; *) return;; esac
  _k=$(ver_key "$1")
  [ "$_k" -gt 0 ] || return
  FOUND=$((FOUND + 1))
  if [ "$_k" -gt "$BEST_KEY" ]; then BEST_KEY=$_k; BEST=$1; fi
}

# 从 module.prop / 版本文本中提取版本号
try_prop() {
  out=$(fetch "$1" "$2" "$3")
  [ -n "$out" ] || return
  ver=$(printf '%s\n' "$out" | grep '^version=' | head -n 1 | cut -d= -f2- | tr -d ' \r')
  consider "$ver"
  ver=$(printf '%s\n' "$out" | tr -d ' \r' | grep -E '^v[0-9]+\.[0-9]+(\.[0-9]+)?$' | head -n 1)
  consider "$ver"
}

# 从 GitHub Release 接口提取 tag_name
try_release_api() {
  out=$(fetch "$1" "$2" "$3")
  [ -n "$out" ] || return
  ver=$(printf '%s' "$out" | grep -o '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9][0-9.]*"' | head -n 1 | sed 's/.*:"\(v[0-9.]*\)"/\1/')
  consider "$ver"
}

# 从 jsDelivr 版本列表提取全部版本，逐个比较取最高
try_jsdelivr_versions() {
  out=$(fetch "$1" "$2" "$3")
  [ -n "$out" ] || return
  for ver in $(printf '%s' "$out" | grep -o '"version"[[:space:]]*:[[:space:]]*"[0-9][0-9.]*"' | sed 's/.*:"\([0-9.]*\)"/\1/'); do
    # jsDelivr 将 v1.3 记为 1.3.0；还原为 v1.3，修订号非零时保留三段
    case "$ver" in
      *.0) consider "v${ver%.0}";;
      *) consider "v$ver";;
    esac
  done
}

API_URL="https://api.github.com/repos/$REPO/releases/latest?t=$TS"
RAW_URL="https://raw.githubusercontent.com/$REPO/main/module.prop?t=$TS"

# 第一阶段：直连多来源全部读取后取最高，不因首个来源返回旧版本提前结束
try_prop "https://cdn.jsdelivr.net/gh/$REPO@latest/module.prop" "" 8
try_jsdelivr_versions "https://data.jsdelivr.com/v1/packages/gh/$REPO" "" 8
try_prop "https://cdn.jsdelivr.net/gh/$REPO@main/module.prop" "" 8
try_release_api "$API_URL" "" 8
try_prop "$RAW_URL" "" 8

# 用户自己配置的中转域名（工具页「中转」中填写）；未放置版本文件时快速失败
if [ -f /data/adb/muse-relay.conf ]; then
  _en=$(grep '^enabled=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
  _host=$(grep '^host=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
  _port=$(grep '^port=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
  case "$_port" in ''|*[!0-9]*) _port=443;; esac
  case "$_host" in
    ''|*[!A-Za-z0-9.-]*|.*|*..*) _host="";;
  esac
  if [ "$_en" = "1" ] && [ -n "$_host" ]; then
    try_prop "https://$_host:$_port/muse-phone-version.txt" "" 5
    try_prop "https://$_host:$_port/module.prop" "" 5
  fi
fi

if [ -n "$BEST" ]; then
  echo "latest=$BEST"
  echo "sources=$FOUND"
  exit 0
fi

# 第二阶段：直连全部失败时，经系统代理与本机常见代理端口读取 GitHub 来源
sp=$(settings get global http_proxy 2>/dev/null)
case "$sp" in ""|null|:0|*:0) ;; *:* )
  try_release_api "$API_URL" "http://$sp" 8
  try_prop "$RAW_URL" "http://$sp" 8;;
esac
for _p in "$https_proxy" "$HTTPS_PROXY" "$all_proxy"; do
  if [ -n "$_p" ]; then
    try_release_api "$API_URL" "$_p" 8
    try_prop "$RAW_URL" "$_p" 8
  fi
done
ports="7890 1080 8080 10809 20171 7891 8888 3128 1087 6152"
listening=""
if command -v ss >/dev/null 2>&1; then listening=$(ss -tln 2>/dev/null)
elif command -v netstat >/dev/null 2>&1; then listening=$(netstat -tln 2>/dev/null); fi
case "$listening" in *LISTEN*|*tcp*) known=1;; *) known=0;; esac
for p in $ports; do
  if [ "$known" = 1 ]; then
    printf '%s\n' "$listening" | grep -Eq "[:.]$p[[:space:]]" || continue
    try_release_api "$API_URL" "http://127.0.0.1:$p" 6
    try_prop "$RAW_URL" "http://127.0.0.1:$p" 6
    try_release_api "$API_URL" "socks5h://127.0.0.1:$p" 6
    try_prop "$RAW_URL" "socks5h://127.0.0.1:$p" 6
  else
    try_release_api "$API_URL" "http://127.0.0.1:$p" 3
    try_prop "$RAW_URL" "http://127.0.0.1:$p" 3
    try_release_api "$API_URL" "socks5h://127.0.0.1:$p" 3
    try_prop "$RAW_URL" "socks5h://127.0.0.1:$p" 3
  fi
done

if [ -n "$BEST" ]; then
  echo "latest=$BEST"
  echo "sources=$FOUND"
  exit 0
fi
echo "FAIL"
exit 1
