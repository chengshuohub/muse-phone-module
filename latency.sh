#!/system/bin/sh
# 隧道往返延迟测量。
# 不用 nc -z 的 TCP 建连耗时：手机开 TUN/代理时，本机协议栈会先完成本地握手，
# 测到的只是本机代理层响应（如 10ms），不是到服务器的真实往返延迟。
# 测量顺序：
#   1) ping 3 次取中位数（ICMP 往返，最直接）；
#   2) ping 不通时，等待服务器应用层响应：
#      直连读 SSH 横幅，中转发送 HTTP 请求读响应；3 次取中位数并标注估算；
#   3) 两者都拿不到可验证响应时 latency_ms 为空，界面显示无法准确测量，不编数字。
# 输出 latency_ms=<整数|空> method=ping|app|none host=<目标>
trim(){ printf '%s' "$1" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
val(){ trim "$(grep "^$2=" "$1" 2>/dev/null | head -n 1 | cut -d= -f2-)"; }
HOST=""; PORT=""; SSHPORT=""; RELAY=0
if [ "$(val /data/adb/muse-relay.conf enabled)" = "1" ]; then
  HOST=$(val /data/adb/muse-relay.conf host); PORT=$(val /data/adb/muse-relay.conf port); RELAY=1
  [ -z "$PORT" ] && PORT=443
fi
if [ -z "$HOST" ]; then
  HOST=$(val /data/adb/muse-server.conf server); PORT=$(val /data/adb/muse-server.conf port)
  SSHPORT=$(val /data/adb/muse-server.conf ssh_port)
  [ -z "$PORT" ] && PORT=7000
  [ -z "$SSHPORT" ] && SSHPORT=22
fi
# 可选参数仅供本地模拟测试：latency.sh <host> <port> <sshport> <relay>
[ -n "$1" ] && HOST=$1
[ -n "$2" ] && PORT=$2
[ -n "$3" ] && SSHPORT=$3
[ -n "$4" ] && RELAY=$4
case "$HOST" in ''|-*|*[!A-Za-z0-9._:-]*) echo "latency_ms="; echo "method=none"; echo "host="; exit 0;; esac
case "$PORT" in ''|*[!0-9]*) PORT=443;; esac
case "$SSHPORT" in ''|*[!0-9]*) SSHPORT=22;; esac
now_ms(){ _n=$(date +%s%N 2>/dev/null); case "$_n" in *N*|'') echo $(( $(date +%s) * 1000 ));; *) echo $(( _n / 1000000 ));; esac; }
median3(){ printf '%s\n' "$@" | sort -n | sed -n '2p'; }

# 1) ping 往返，中位数
OUT=$(ping -c 3 -W 2 "$HOST" 2>/dev/null)
TIMES=$(printf '%s\n' "$OUT" | sed -n 's/.*time[=<]\([0-9.]*\)[[:space:]]*ms.*/\1/p')
N=$(printf '%s\n' "$TIMES" | grep -c '[0-9]')
if [ "$N" -ge 1 ]; then
  if [ "$N" -ge 3 ]; then
    MS=$(printf '%s\n' "$TIMES" | sort -n | sed -n '2p' | awk '{printf "%d", $1+0.5}')
  else
    MS=$(printf '%s\n' "$TIMES" | awk '{s+=$1;c++} END{printf "%d", s/c+0.5}')
  fi
  echo "latency_ms=$MS"; echo "method=ping"; echo "host=$HOST"; exit 0
fi

# 2) 应用层响应估算
BB=""
for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do [ -x "$b" ] && BB="$b" && break; done
nc_cmd(){ if [ -n "$BB" ]; then "$BB" nc -w 3 "$1" "$2"; elif command -v nc >/dev/null 2>&1; then nc -w 3 "$1" "$2"; else return 1; fi; }
# nc 收到横幅后可能等满超时才退出，故后台运行、轮询首字节到达即停表。
app_sample(){
  _tmpdir=/data/local/tmp; [ -d "$_tmpdir" ] || _tmpdir=/tmp; _tmp="$_tmpdir/.muse-latency.$$"
  rm -f "$_tmp"
  if [ "$RELAY" = "1" ]; then
    (printf 'GET / HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n' "$HOST" | nc_cmd "$HOST" "$PORT" >"$_tmp" 2>/dev/null) &
  else
    (nc_cmd "$HOST" "$SSHPORT" </dev/null >"$_tmp" 2>/dev/null) &
  fi
  _pid=$!; _wait=0
  while [ $_wait -lt 300 ]; do
    [ -s "$_tmp" ] && break
    kill -0 $_pid 2>/dev/null || break
    sleep 0.01 2>/dev/null || sleep 1
    _wait=$((_wait+1))
  done
  kill $_pid 2>/dev/null; wait $_pid 2>/dev/null
  [ -s "$_tmp" ] && RESP=1 || RESP=""
  rm -f "$_tmp"
}
SAMPLES=""
_i=0
while [ $_i -lt 3 ]; do
  _i=$((_i+1)); S=$(now_ms); RESP=""
  app_sample
  E=$(now_ms)
  if [ -n "$RESP" ] && [ "$E" -gt "$S" ]; then
    # 中转 HTTP 含建连+请求响应约两个往返，取一半估算单程往返；
    # SSH 横幅在建连后立即下发，耗时约一个往返。
    if [ "$RELAY" = "1" ]; then SAMPLES="$SAMPLES $(( (E-S+1)/2 ))"
    else SAMPLES="$SAMPLES $((E-S))"; fi
  fi
done
set -- $SAMPLES
if [ $# -ge 3 ]; then MS=$(median3 "$1" "$2" "$3")
elif [ $# -ge 1 ]; then MS=$1
else MS=""; fi
if [ -n "$MS" ] && [ "$MS" -gt 0 ]; then
  echo "latency_ms=$MS"; echo "method=app"; echo "host=$HOST"; exit 0
fi
echo "latency_ms="; echo "method=none"; echo "host=$HOST"
