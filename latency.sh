#!/system/bin/sh
# 隧道延迟测量：测设备到当前连接目标（中转域名或直连服务器）的往返延迟。
# 输出 latency_ms=<整数|空> method=ping|tcp host=<目标> ；无法测量 latency_ms 为空，不编数字。
trim(){ printf '%s' "$1" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
val(){ trim "$(grep "^$2=" "$1" 2>/dev/null | head -n 1 | cut -d= -f2-)"; }
HOST=""; PORT=""
if [ "$(val /data/adb/muse-relay.conf enabled)" = "1" ]; then
  HOST=$(val /data/adb/muse-relay.conf host); PORT=$(val /data/adb/muse-relay.conf port)
  [ -z "$PORT" ] && PORT=443
fi
if [ -z "$HOST" ]; then
  HOST=$(val /data/adb/muse-server.conf server); PORT=$(val /data/adb/muse-server.conf port)
  [ -z "$PORT" ] && PORT=7000
fi
# 地址校验防参数注入
case "$HOST" in ''|-*|*[!A-Za-z0-9._:-]*) echo "latency_ms="; echo "method=none"; echo "host="; exit 0;; esac
case "$PORT" in ''|*[!0-9]*) PORT=443;; esac
MS=""
# 1) ping 3 次取平均（ICMP 通时最准）
OUT=$(ping -c 3 -W 2 "$HOST" 2>/dev/null)
AVG=$(printf '%s' "$OUT" | sed -n 's|.*= [0-9.]*/\([0-9.]*\)/.*|\1|p' | head -n 1)
if [ -n "$AVG" ]; then
  MS=$(printf '%s' "$AVG" | awk '{printf "%d", $1+0.5}')
  echo "latency_ms=$MS"; echo "method=ping"; echo "host=$HOST"; exit 0
fi
# 2) ping 无法连通（Cloudflare 常拦 ICMP）改测 TCP 连接耗时
now_ms(){ _n=$(date +%s%N 2>/dev/null); case "$_n" in *N*|'') echo $(( $(date +%s) * 1000 ));; *) echo $(( _n / 1000000 ));; esac; }
BB=""
for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox; do [ -x "$b" ] && BB="$b" && break; done
S=$(now_ms)
if [ -n "$BB" ]; then "$BB" nc -z -w 5 "$HOST" "$PORT" >/dev/null 2>&1; RC=$?
elif command -v nc >/dev/null 2>&1; then nc -z -w 5 "$HOST" "$PORT" >/dev/null 2>&1; RC=$?
else RC=1; fi
E=$(now_ms)
if [ "$RC" = "0" ] && [ "$E" -gt "$S" ]; then
  echo "latency_ms=$((E-S))"; echo "method=tcp"; echo "host=$HOST"; exit 0
fi
echo "latency_ms="; echo "method=none"; echo "host=$HOST"
