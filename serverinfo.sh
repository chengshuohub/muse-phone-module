#!/system/bin/sh
# 服务器厂商/地区识请勿：参数 base64(主机)，不传则读已保存配置
# 输出一行：厂商 · 城市 · 国家；查不到只输出 IP/主机
# https 接口优先，http 只作最后保障机制；成功缓存 7 天，失败只缓存 1 小时
dec(){ echo "$1" | base64 -d 2>/dev/null; }
HOST=$(dec "$1" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
[ -z "$HOST" ] && HOST=$(grep '^server=' /data/adb/muse-server.conf 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
[ -z "$HOST" ] && { echo "未配置"; exit 0; }
# 地址校验：防 ping/curl 参数注入（以 - 开头将被当选项）；仅接受 IPv4 / IPv6 / 域名
valid_host() {
  [ ${#1} -ge 1 ] && [ ${#1} -le 253 ] || return 1
  case "$1" in ''|.*|*.|*..*|*[!A-Za-z0-9.:-]*) return 1 ;; esac
  case "$1" in
    *:*)
      case "$1" in *:::*|*[!0-9A-Fa-f:.]*|:[!:]*|*[!:]:) return 1 ;; esac
      ;;
    *[!0-9.]*)
      case "$1" in -*|*-|*.-*|*-.*) return 1 ;; esac
      ;;
    *)
      _ifs=$IFS; IFS=.; set -- $1; IFS=$_ifs
      [ $# -eq 4 ] || return 1
      for _o in "$@"; do
        case "$_o" in ''|*[!0-9]*) return 1 ;; esac
        [ ${#_o} -le 3 ] && [ "$_o" -le 255 ] || return 1
      done
      ;;
  esac
}

# 地址校验：防 ping/curl 参数注入，非法地址不查
valid_host "$HOST" || { echo "地址无效"; exit 0; }
CACHE=/data/adb/muse-server-info.conf
NOW=$(date +%s)
# 缓存：同主机，成功 7 天 / 失败 1 小时内直接用
if [ -f "$CACHE" ]; then
  CH=$(grep '^host=' "$CACHE" | head -n 1 | cut -d= -f2-)
  CT=$(grep '^ts=' "$CACHE" | head -n 1 | cut -d= -f2-)
  CI=$(grep '^info=' "$CACHE" | head -n 1 | cut -d= -f2-)
  COK=$(grep '^ok=' "$CACHE" | head -n 1 | cut -d= -f2-)
  TTL=604800; [ "$COK" = 0 ] && TTL=3600
  case "$CT" in ''|*[!0-9]*) CT="";; esac
  if [ "$CH" = "$HOST" ] && [ -n "$CI" ] && [ -n "$CT" ]; then
    AGE=$((NOW - CT))
    if [ "$AGE" -ge 0 ] && [ "$AGE" -lt "$TTL" ]; then
      echo "$CI"; exit 0
    fi
  fi
fi
# 解析域名到 IP
IP="$HOST"
case "$HOST" in
  *[!0-9.]*)
    IP=$(ping -c 1 -W 2 "$HOST" 2>/dev/null | head -1 | sed -n 's/.*(\([0-9.]*\)).*/\1/p')
    [ -z "$IP" ] && IP=$(getent hosts "$HOST" 2>/dev/null | awk '{print $1}' | head -1)
    ;;
esac
[ -z "$IP" ] && { echo "$HOST"; exit 0; }
# 内网/保留地址不查（IPv4 私网+回环+链路本地+CGNAT，IPv6 回环+ULA+链路本地）
case "$IP" in
  10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|127.*|0.*|169.254.*|\
  100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*|\
  ::1|::|[fF][cCdD]*:*|[fF][eE][89aAbB]*:*)
    echo "$IP（内网）"; exit 0;;
esac
fetch(){
  if command -v curl >/dev/null 2>&1; then curl -s -m 8 "$1";
  else wget -q -T 8 -O - "$1"; fi
}
field(){ echo "$1" | sed -n "s/.*\"$2\"[ ]*:[ ]*\"\([^\"]*\)\".*/\1/p" | head -1; }
join_info(){ # org city country
  INFO=""
  [ -n "$1" ] && INFO="$1"
  [ -n "$2" ] && INFO="${INFO:+$INFO · }$2"
  [ -n "$3" ] && INFO="${INFO:+$INFO · }$3"
}
INFO=""
# 主接口 ipwho.is（https）
R=$(fetch "https://ipwho.is/$IP")
if echo "$R" | grep -q '"success":true'; then
  ORG=$(field "$R" org); [ -z "$ORG" ] && ORG=$(field "$R" isp)
  join_info "$ORG" "$(field "$R" city)" "$(field "$R" country)"
fi
# 备接口 ipapi.co（https）
if [ -z "$INFO" ]; then
  R=$(fetch "https://ipapi.co/$IP/json/")
  if [ -n "$R" ] && ! echo "$R" | grep -q '"error":[ ]*true'; then
    join_info "$(field "$R" org)" "$(field "$R" city)" "$(field "$R" country_name)"
  fi
fi
# 最后保障机制 ip-api（仅有 http 版）
if [ -z "$INFO" ]; then
  R=$(fetch "http://ip-api.com/json/$IP?fields=status,country,city,isp,org&lang=zh-CN")
  if echo "$R" | grep -q '"status":"success"'; then
    ORG=$(field "$R" org); [ -z "$ORG" ] && ORG=$(field "$R" isp)
    join_info "$ORG" "$(field "$R" city)" "$(field "$R" country)"
  fi
fi
# 接口返回内容清洗：去掉换行/竖线，避免污染缓存的 key=value 格式
INFO=$(printf '%s' "$INFO" | tr '\n\r|' '   ' | sed 's/  */ /g;s/^ *//;s/ *$//')
# 缓存原子写：临时文件+mv，并发查询/中途被杀不会留下半截缓存
write_cache() { # $1=ok $2=info
  _ctmp=$CACHE.tmp.$$
  if printf 'host=%s\nts=%s\nok=%s\ninfo=%s\n' "$HOST" "$NOW" "$1" "$2" > "$_ctmp" 2>/dev/null; then
    chmod 600 "$_ctmp" 2>/dev/null
    mv "$_ctmp" "$CACHE" 2>/dev/null
  fi
  rm -f "$_ctmp"
}
if [ -n "$INFO" ]; then
  write_cache 1 "$INFO"
  echo "$INFO"
else
  # 失败只缓存 1 小时，避免网络恢复后仍长期显示裸 IP
  write_cache 0 "$IP"
  echo "$IP"
fi
