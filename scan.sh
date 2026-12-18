#!/system/bin/sh
# 扫描设备正在监听的 TCP/UDP 端口
# 输出每行: proto|port|addr|proc|pid|scope|scope_label|saved
#   scope: loopback|lan|wildcard|public|ipv6-loopback|ipv6-lan|ipv6-wildcard|ipv6
#   scope_label: 本机|局域网|全网|公网地址|IPv6本机|IPv6局域网|IPv6全网|IPv6
#   saved: 1=已在扫描转发配置中勾选 0=未勾选 unknown=保存配置无法读取（界面请勿清空勾选）
# 同一端口监听在多个地址（127.0.0.1 / 局域网 IP / [::] 等）时每个地址一行，
# 不合并、不丢地址，界面按 proto+port 分组时可查看全部监听范围。
# 优先 ss（带进程），无再退回 netstat（TCP+UDP）。
# ss/netstat 都跑不了时 stderr 报错并退出 1，和「扫到了但无监听」区分开。

SCANCONF=/data/adb/muse-scan-ports.conf
SAVED_PORTS=""
SAVED_UNKNOWN=0
if [ -f "$SCANCONF" ]; then
  if [ -r "$SCANCONF" ]; then
    while read -r _name _lport _rport _extra; do
      case "$_lport" in ''|*[!0-9]*) continue;; esac
      SAVED_PORTS="$SAVED_PORTS $_lport"
    done < "$SCANCONF"
  else
    SAVED_UNKNOWN=1
    echo "scan: 已保存的扫描转发配置无法读取，saved 标记为 unknown" >&2
  fi
fi

emit_ss() { # $1=proto $2=ss 参数
  ss "$2" 2>/dev/null | tail -n +2 | while read -r state recvq sendq local peer proc; do
    port=${local##*:}
    addr=${local%:*}
    case "$port" in ''|*[!0-9]*) continue;; esac
    pname=$(printf '%s' "$proc" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | tr -d '|')
    pid=$(printf '%s' "$proc" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')
    echo "$1|$port|$addr|${pname:-未知}|${pid:-}"
  done
}

emit_netstat() { # $1=proto $2=netstat 参数
  netstat "$2" 2>/dev/null | while read -r proto recvq sendq local foreign f6 f7 rest; do
    case "$proto" in tcp|tcp6|udp|udp6) ;; *) continue;; esac
    port=${local##*:}
    addr=${local%:*}
    case "$port" in ''|*[!0-9]*) continue;; esac
    if [ -n "$f7" ]; then pidproc=$f7; else pidproc=$f6; fi
    case "$pidproc" in
      */*) pid=${pidproc%%/*}; pname=${pidproc#*/};;
      *) pid=""; pname="";;
    esac
    case "$pid" in *[!0-9]*) pid=""; pname="";; esac
    pname=$(printf '%s' "$pname" | tr -d '|')
    echo "$1|$port|$addr|${pname:-未知}|${pid:-}"
  done
}

raw=""
scan_ok=0
if command -v ss >/dev/null 2>&1; then
  if ss -tln >/dev/null 2>&1; then
    scan_ok=1
    raw=$(emit_ss tcp -tlnp; emit_ss udp -ulnp)
  fi
fi
if [ "$scan_ok" != 1 ] && command -v netstat >/dev/null 2>&1; then
  if netstat -tln >/dev/null 2>&1; then
    scan_ok=1
    raw=$(emit_netstat tcp -tlnp; emit_netstat udp -ulnp)
  fi
fi
if [ "$scan_ok" != 1 ]; then
  echo "scan: ss 和 netstat 均无法使用，扫描失败（不是无监听端口）" >&2
  exit 1
fi
[ -z "$raw" ] && exit 0

printf '%s\n' "$raw" | awk -F'|' -v saved_ports="$SAVED_PORTS" -v saved_unknown="$SAVED_UNKNOWN" '
function classify(a,    b, o1, o2) {
  b = a
  sub(/%.*/, "", b)            # 去掉 %wlan0 之类的作用域后缀再判断
  if (b == "*" || b == "0.0.0.0") return "wildcard|全网"
  if (b == "[::]" || b == "::") return "ipv6-wildcard|IPv6全网"
  if (b == "[::1]" || b == "::1") return "ipv6-loopback|IPv6本机"
  if (b ~ /:/) {
    if (b ~ /^\[?[fF][eE][89aAbB]/) return "ipv6-lan|IPv6局域网"
    if (b ~ /^\[?[fF][cCdD]/) return "ipv6-lan|IPv6局域网"
    return "ipv6|IPv6"
  }
  if (b ~ /^127\./) return "loopback|本机"
  split(b, oct, ".")
  o1 = oct[1] + 0; o2 = oct[2] + 0
  if (o1 == 10) return "lan|局域网"
  if (o1 == 192 && o2 == 168) return "lan|局域网"
  if (o1 == 172 && o2 >= 16 && o2 <= 31) return "lan|局域网"
  if (o1 == 100 && o2 >= 64 && o2 <= 127) return "lan|局域网"
  if (o1 == 169 && o2 == 254) return "lan|局域网"
  return "public|公网地址"
}
BEGIN {
  n_saved = split(saved_ports, sp, " ")
  for (i = 1; i <= n_saved; i++) if (sp[i] != "") saved[sp[i]] = 1
}
{
  addr = $3
  if (addr == "::") addr = "[::]"
  if (addr == "::1") addr = "[::1]"
  # 只去完全重复行（同协议+端口+地址），不同监听地址全部保留
  key = $1 "|" $2 "|" addr
  if (!(key in seen)) {
    seen[key] = 1; order[++n] = key
    proto[key] = $1; port[key] = $2; addrs[key] = addr; proc[key] = $4; pid[key] = $5
  } else {
    if ((proc[key] == "未知" || proc[key] == "") && $4 != "未知" && $4 != "") {
      proc[key] = $4; pid[key] = $5
    } else if (pid[key] == "" && $5 != "") {
      pid[key] = $5
    }
  }
}
END {
  for (i = 1; i <= n; i++) {
    k = order[i]
    scope = classify(addrs[k])
    if (saved_unknown == 1) sv = "unknown"
    else if (port[k] in saved) sv = 1
    else sv = 0
    print proto[k] "|" port[k] "|" addrs[k] "|" proc[k] "|" pid[k] "|" scope "|" sv
  }
}' | sort -t'|' -k1,1 -k2,2n -k3,3
