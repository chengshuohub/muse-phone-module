#!/system/bin/sh
# 生成 frpc.toml：严格解析服务器配置，端口/名称全校验、去重
# - 全程持锁（mkdir 原子锁+PID 存活校验），并发调用排队，不互相覆盖
# - 先写同目录临时文件（600），校验后再原子 mv，读方永远看不到半成品
# - 端口冲突/非法行不静默丢弃：逐条写 stderr + /data/adb/muse-gen.status，
#   并以退出码 2 报告（toml 已生成、冲突项未转发）；1=未认证/致命，3=等锁超时
# - 开关配置缺失/为空/无有效项时不默认全开：仅开启 adb，其余全关并明确报告
MODDIR=${0%/*}
CONF=/data/adb/muse-server.conf
GENSTATUS=/data/adb/muse-gen.status
LOCKDIR=/data/adb/muse-gen.lock
TMP=$MODDIR/.frpc.toml.tmp.$$
SCREEN_TMP=$MODDIR/.frpc-screen.toml.tmp.$$
SCREEN_ENTRY=off
SCREEN_DETAIL="跨设备画面未开启"
LOCK_TOKEN="$$-$(date +%s 2>/dev/null)"
HAVE_LOCK=0
PROXY_LIST=""; PROXY_N=0; SWITCH_SOURCE=unknown
RELAY_MODE=direct; RELAY_HOST=""; RELAY_PORT=443

trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
getconf() { grep "^$1=" "$CONF" 2>/dev/null | head -n 1 | cut -d= -f2-; }
valid_port() {
  case "$1" in ''|*[!0-9]*) return 1;; esac
  v=$1
  while case "$v" in 0?*) true;; *) false;; esac; do v=${v#0}; done
  [ "${#v}" -le 5 ] || return 1
  [ "$v" -ge 1 ] && [ "$v" -le 65535 ] || return 1
  printf '%s' "$v"
}
is_placeholder() {
  case "$1" in ''|*YOUR_*|*your_*|*PLACEHOLDER*|*placeholder*|*CHANGE_ME*|*changeme*|*ChangeMe*|xxx*|XXX*) return 0;; *) return 1;; esac
}
toml_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g;s/"/\\"/g'; }
clean_val() { printf '%s' "$1" | tr '\n\r' '  ' | sed 's/^ *//;s/ *$//'; }

CONFLICTS=""
CONFLICT_N=0
add_conflict() {
  CONFLICT_N=$((CONFLICT_N+1))
  CONFLICTS="$CONFLICTS
$1"
  echo "gen: 冲突/非法，未转发：$1" >&2
}

write_gen_status() { # $1=result $2=detail
  _stmp=$GENSTATUS.tmp.$$
  {
    echo "result=$1"
    echo "detail=$(clean_val "$2")"
    echo "proxies=$PROXY_LIST"
    echo "proxy_count=$PROXY_N"
    echo "conflict_count=$CONFLICT_N"
    _i=0
    printf '%s\n' "$CONFLICTS" | while IFS= read -r _line; do
      [ -n "$_line" ] || continue
      _i=$((_i+1))
      echo "conflict$_i=$(clean_val "$_line")"
    done
    echo "switch_source=$SWITCH_SOURCE"
    echo "relay=$RELAY_MODE"
    echo "relay_host=$RELAY_HOST"
    echo "relay_port=$RELAY_PORT"
    echo "screen_entry=$SCREEN_ENTRY"
    echo "screen_detail=$(clean_val "$SCREEN_DETAIL")"
    echo "updated=$(date +%s 2>/dev/null)"
  } > "$_stmp" 2>/dev/null && chmod 600 "$_stmp" 2>/dev/null && mv "$_stmp" "$GENSTATUS" 2>/dev/null
  rm -f "$_stmp"
}

lock_owner_alive() {
  _pid=$(cat "$LOCKDIR/pid" 2>/dev/null)
  case "$_pid" in ''|*[!0-9]*) return 1;; esac
  [ -d "/proc/$_pid" ] || return 1
  tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'gen\.sh'
}
acquire_gen_lock() {
  _waited=0
  while [ $_waited -lt 15 ]; do
    if mkdir "$LOCKDIR" 2>/dev/null; then
      echo "$$" > "$LOCKDIR/pid"
      echo "$LOCK_TOKEN" > "$LOCKDIR/token"
      HAVE_LOCK=1
      return 0
    fi
    if lock_owner_alive; then
      sleep 1; _waited=$((_waited+1)); continue
    fi
    if [ ! -f "$LOCKDIR/pid" ] && [ $_waited -lt 2 ]; then
      sleep 1; _waited=$((_waited+1)); continue
    fi
    _oldpid=$(cat "$LOCKDIR/pid" 2>/dev/null)
    _trash=$LOCKDIR.stale.$$
    if [ "$(cat "$LOCKDIR/pid" 2>/dev/null)" = "$_oldpid" ] && ! lock_owner_alive; then
      if mv "$LOCKDIR" "$_trash" 2>/dev/null; then
        rm -rf "$_trash"
        continue
      fi
    fi
    sleep 1; _waited=$((_waited+1))
  done
  return 1
}
release_gen_lock() {
  [ "$HAVE_LOCK" = 1 ] || return 0
  if [ "$(cat "$LOCKDIR/token" 2>/dev/null)" = "$LOCK_TOKEN" ]; then
    rm -rf "$LOCKDIR"
  fi
  HAVE_LOCK=0
}
cleanup() {
  rm -f "$TMP" "$SCREEN_TMP"
  release_gen_lock
}
trap cleanup EXIT INT TERM

if ! acquire_gen_lock; then
  echo "gen: 等锁超时（另一个 gen 正在运行），本次未生成" >&2
  exit 3
fi

: > "$TMP" || { echo "gen: 无法创建临时文件 $TMP" >&2; exit 1; }
: > "$SCREEN_TMP" || { echo "gen: 无法创建临时文件 $SCREEN_TMP" >&2; exit 1; }
chmod 600 "$TMP" "$SCREEN_TMP" 2>/dev/null

SERVER=$(trim "$(getconf server)")
SPORT_RAW=$(trim "$(getconf port)")
TOKEN=$(trim "$(getconf token)")
[ -z "$SPORT_RAW" ] && SPORT_RAW=7000
SPORT=$(valid_port "$SPORT_RAW")

AUTH_OK=1
[ -n "$SERVER" ] && [ -n "$SPORT" ] || AUTH_OK=0
is_placeholder "$SERVER" && AUTH_OK=0
is_placeholder "$TOKEN" && AUTH_OK=0
case "$SERVER" in *' '*|*'"'*|*'\'*) AUTH_OK=0;; esac
if [ "$AUTH_OK" != 1 ]; then
  cat > "$TMP" <<EOF2
serverAddr = "127.0.0.1"
serverPort = 7000
loginFailExit = false
auth.method = "token"
auth.token = ""
transport.tcpMux = true
transport.tcpMuxKeepaliveInterval = 10
transport.heartbeatInterval = 10
transport.heartbeatTimeout = 30
transport.dialServerTimeout = 10
transport.dialServerKeepalive = 15
transport.poolCount = 5
EOF2
  if [ -s "$TMP" ] && mv "$TMP" "$MODDIR/frpc.toml"; then
    printf 'serverAddr = "127.0.0.1"\nserverPort = 17001\nloginFailExit = false\nauth.method = "token"\nauth.token = ""\n' > "$SCREEN_TMP" && mv "$SCREEN_TMP" "$MODDIR/frpc-screen.toml"
    chmod 600 "$MODDIR/frpc.toml" "$MODDIR/frpc-screen.toml" 2>/dev/null
  else
    echo "gen: 占位配置写入失败" >&2
    write_gen_status error "占位配置写入失败"
    exit 1
  fi
  echo "gen: 服务器配置未认证或非法（server/port/token），不生成代理" >&2
  SCREEN_ENTRY=unauthenticated; SCREEN_DETAIL="服务器配置未认证，跨设备画面入口未生成"
  write_gen_status unauthenticated "服务器配置未认证或非法，不生成代理"
  exit 1
fi

# Cloudflare 中转（可选，默认关闭）：/data/adb/muse-relay.conf 里 enabled=1 时，
# frpc 改为经 wss 连中转域名 443（Cloudflare 终止 TLS 后把 WebSocket 转给服务器 frps），
# 不再直连服务器 IP，移动出口换 IP/回程丢包时更稳，代价增加一跳延迟。
# 前提：域名已在 Cloudflare 开启代理（橙云）指向服务器，且源站端口是 Cloudflare
# 支持的 HTTPS 端口（443/8443/2087/2096/2053/2083）、frps 就监听在该端口
# （部署时把隧道端口填写成该端口），或服务器上跑 cloudflared 把域名转到 frps。
# 域名/端口无效时不硬连：记冲突并改为直连，隧道不因中转配置写错而全断。
EFF_SERVER=$SERVER; EFF_PORT=$SPORT; PROTO_LINE=""
if [ -f /data/adb/muse-relay.conf ]; then
  _ren=$(trim "$(grep '^enabled=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2-)")
  if [ "$_ren" = 1 ]; then
    _rhost=$(trim "$(grep '^host=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2-)")
    _rport_raw=$(trim "$(grep '^port=' /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2-)")
    [ -z "$_rport_raw" ] && _rport_raw=443
    _rport=$(valid_port "$_rport_raw")
    _rhost_ok=1
    case "$_rhost" in ''|.*|*.|*..*|-*|*-|*.-*|*-.*|*[!A-Za-z0-9.-]*) _rhost_ok=0;; esac
    case "$_rhost" in *.*) ;; *) _rhost_ok=0;; esac
    case "$_rhost" in *[!0-9.]*) ;; *) _rhost_ok=0;; esac
    [ ${#_rhost} -le 253 ] || _rhost_ok=0
    if [ "$_rhost_ok" = 1 ] && [ -n "$_rport" ]; then
      RELAY_MODE=cloudflare; RELAY_HOST=$_rhost; RELAY_PORT=$_rport
      EFF_SERVER=$_rhost; EFF_PORT=$_rport
      PROTO_LINE='transport.protocol = "wss"'
    else
      add_conflict "Cloudflare 中转域名/端口无效（host=$_rhost port=$_rport_raw），已改为直连；在工具页修正域名再保存"
    fi
  fi
fi

# 稳定性参数（直连/中转都生效）：
# - tcpMuxKeepaliveInterval 10 秒：复用通道心跳，保 NAT 映射不被运营商回收
#   （默认 30 秒，移动网络 NAT 超时短，映射死了连接就无响应）
# - heartbeatInterval/Timeout 10/30 秒：应用层心跳，连接真死了 30 秒内发现并重连
#   （默认 tcpMux 开时应用心跳是关的、超时 90 秒，半死连接拖很久）
# - dialServerKeepalive 15 秒：底层 TCP 保活探针（默认 7200 秒，等于无）
# - poolCount 5：预建工作连接，Muse 从外部连接时无需现建，少一次往返等待
cat > "$TMP" <<EOF2
serverAddr = "$(toml_escape "$EFF_SERVER")"
serverPort = $EFF_PORT
loginFailExit = false
auth.method = "token"
auth.token = "$(toml_escape "$TOKEN")"
$PROTO_LINE
transport.tcpMux = true
transport.tcpMuxKeepaliveInterval = 10
transport.heartbeatInterval = 10
transport.heartbeatTimeout = 30
transport.dialServerTimeout = 10
transport.dialServerKeepalive = 15
transport.poolCount = 5
EOF2
[ -s "$TMP" ] || { echo "gen: 配置写入失败" >&2; write_gen_status error "配置写入失败"; exit 1; }

ADB_R=15555; AGH_R=41227; PROXY_R=17890; MIHOMO_R=19090
if [ -f /data/adb/muse-defports.conf ]; then
  while read -r k v extra; do
    case "$k" in ''|'#'*) continue;; esac
    p=$(valid_port "$v")
    if [ -z "$p" ]; then
      add_conflict "默认端口配置 $k=$v 无效，已保留内置默认"
      continue
    fi
    case "$k" in
      adb) ADB_R=$p;; adguard) AGH_R=$p;; proxy) PROXY_R=$p;; mihomo) MIHOMO_R=$p;;
      *) add_conflict "默认端口配置中无法识请勿的项 $k，已忽略";;
    esac
  done < /data/adb/muse-defports.conf
fi

SW_ADB=0; SW_AGH=0; SW_PROXY=0; SW_MIHOMO=0; SW_RD=0; SW_SSH=0; SW_FILES=0; SW_SCREEN=0
SWITCH_SOURCE=default_adb_only
if [ -f /data/adb/muse-switch.conf ] && [ -s /data/adb/muse-switch.conf ]; then
  _valid=0
  while read -r k v extra; do
    case "$k" in ''|'#'*) continue;; esac
    case "$v" in 0|1) ;; *)
      add_conflict "开关配置 $k=$v 无效（仅接受 0/1），该项按关处理"
      continue;;
    esac
    case "$k" in
      adb) SW_ADB=$v; _valid=1;; adguard) SW_AGH=$v; _valid=1;;
      proxy) SW_PROXY=$v; _valid=1;; mihomo) SW_MIHOMO=$v; _valid=1;;
      rustdesk) SW_RD=$v; _valid=1;; ssh) SW_SSH=$v; _valid=1;;
      files) SW_FILES=$v; _valid=1;;
      screen) SW_SCREEN=$v; _valid=1;;
      *) add_conflict "开关配置中无法识请勿的项 $k，已忽略";;
    esac
  done < /data/adb/muse-switch.conf
  [ "$_valid" = 1 ] && SWITCH_SOURCE=explicit
fi
if [ "$SWITCH_SOURCE" = default_adb_only ]; then
  SW_ADB=1
  echo "gen: 开关配置缺失/为空，不默认全开，仅转发 adb（在界面保存开关后按保存的来）" >&2
fi

USED_NAME=""; USED_LOCAL=""; USED_REMOTE=""
emit() { # $1=name $2=localPort $3=remotePort $4=来源说明
  case "$1" in ''|*[!A-Za-z0-9._-]*)
    add_conflict "$4 名称「$1」无效，未转发"; return 1;; esac
  lp=$(valid_port "$2")
  if [ -z "$lp" ]; then
    add_conflict "$4（$1）设备端口「$2」无效，未转发"; return 1
  fi
  rp=$(valid_port "$3")
  if [ -z "$rp" ]; then
    add_conflict "$4（$1）服务器端口「$3」无效，未转发"; return 1
  fi
  if [ "$rp" = "$SPORT" ]; then
    add_conflict "$4（$1）服务器端口 $rp 是隧道服务本身的端口，无法占用，未转发"
    return 1
  fi
  if [ "$lp" = 18770 ] || [ "$rp" = 18770 ] || [ "$rp" = 17001 ]; then
    add_conflict "$4（$1）端口与跨设备实时画面专用端口冲突（本机 18770、服务器 18770/17001），未转发"
    return 1
  fi
  case " $USED_NAME " in *" $1 "*)
    add_conflict "$4 名称「$1」和已转发的重名，未转发"; return 1;; esac
  case " $USED_LOCAL " in *" $lp "*)
    add_conflict "$4（$1）设备端口 $lp 已有其他转发，未转发"; return 1;; esac
  case " $USED_REMOTE " in *" $rp "*)
    add_conflict "$4（$1）服务器端口 $rp 已被其他转发占用，未转发"; return 1;; esac
  USED_NAME="$USED_NAME $1"; USED_LOCAL="$USED_LOCAL $lp"; USED_REMOTE="$USED_REMOTE $rp"
  cat >> "$TMP" <<EOF2
[[proxies]]
name = "$1"
type = "tcp"
localIP = "127.0.0.1"
localPort = $lp
remotePort = $rp
EOF2
  PROXY_N=$((PROXY_N+1))
  PROXY_LIST="${PROXY_LIST:+$PROXY_LIST,}$1:$lp->$rp"
}

[ "$SW_ADB" = 1 ] && emit adb 5555 "$ADB_R" "默认转发"
[ "$SW_AGH" = 1 ] && emit adguard 41227 "$AGH_R" "默认转发"
[ "$SW_PROXY" = 1 ] && emit proxy 7890 "$PROXY_R" "默认转发"
[ "$SW_MIHOMO" = 1 ] && emit mihomo 9090 "$MIHOMO_R" "默认转发"
[ "$SW_RD" = 1 ] && emit rustdesk 21118 21118 "默认转发"
[ "$SW_SSH" = 1 ] && emit ssh 8022 18022 "默认转发"
[ "$SW_FILES" = 1 ] && emit files 8080 18080 "默认转发"

for conf in /data/adb/muse-scan-ports.conf /data/adb/muse-ports.conf; do
  [ -f "$conf" ] || continue
  case "$conf" in *scan*) _src="扫描转发";; *) _src="自定义转发";; esac
  while read -r name lport rport extra; do
    case "$name" in ''|'#'*) continue;; esac
    if [ -n "$extra" ] || [ -z "$lport" ] || [ -z "$rport" ]; then
      add_conflict "$_src「$name $lport $rport $extra」格式不正确（应为 名称 设备端口 服务器端口），未转发"
      continue
    fi
    emit "$name" "$lport" "$rport" "$_src"
  done < "$conf"
done

# 跨设备画面使用独立 frpc 与独立服务器入口：主 frps 的 proxyBindAddr 固定为
# 127.0.0.1，全部主隧道转发仅绑定服务器本地；独立画面 frps 以 allowPorts
# 仅允许 18770 一个公开端口。未部署独立入口时明确报告，不生成公开转发。
SCREEN_TOKEN=$(trim "$(getconf screen_token)")
SCREEN_PORT_RAW=$(trim "$(getconf screen_port)"); [ -z "$SCREEN_PORT_RAW" ] && SCREEN_PORT_RAW=17001
SCREEN_PORT=$(valid_port "$SCREEN_PORT_RAW")
if [ "$SW_SCREEN" = 1 ] && [ -n "$SCREEN_TOKEN" ] && ! is_placeholder "$SCREEN_TOKEN" && [ "$SCREEN_PORT" = 17001 ] && [ "$SPORT" != 17001 ] && [ "$SPORT" != 18770 ]; then
  cat > "$SCREEN_TMP" <<EOF2
serverAddr = "$(toml_escape "$SERVER")"
serverPort = 17001
loginFailExit = false
auth.method = "token"
auth.token = "$(toml_escape "$SCREEN_TOKEN")"
transport.tcpMux = true
transport.tcpMuxKeepaliveInterval = 10
transport.heartbeatInterval = 10
transport.heartbeatTimeout = 30
transport.dialServerTimeout = 10
transport.dialServerKeepalive = 15
transport.poolCount = 5
[[proxies]]
name = "screen"
type = "tcp"
localIP = "127.0.0.1"
localPort = 18770
remotePort = 18770
EOF2
  SCREEN_ENTRY=ready; SCREEN_DETAIL="独立画面入口配置已生成"
elif [ "$SW_SCREEN" = 1 ]; then
  printf 'serverAddr = "127.0.0.1"\nserverPort = 17001\nloginFailExit = false\nauth.method = "token"\nauth.token = ""\n' > "$SCREEN_TMP"
  SCREEN_ENTRY=missing_gateway; SCREEN_DETAIL="服务器独立画面入口尚未部署，请重新执行一键部署"
  add_conflict "跨设备实时画面服务器入口尚未部署，未公开画面端口；请在向导中重新执行一键部署"
else
  printf 'serverAddr = "127.0.0.1"\nserverPort = 17001\nloginFailExit = false\nauth.method = "token"\nauth.token = ""\n' > "$SCREEN_TMP"
  SCREEN_ENTRY=off; SCREEN_DETAIL="跨设备画面未开启"
fi
chmod 600 "$SCREEN_TMP" 2>/dev/null
if [ ! -s "$TMP" ] || ! grep -q '^serverAddr' "$TMP"; then
  echo "gen: 生成的配置不完整，保留旧配置不动" >&2
  write_gen_status error "生成的配置不完整，保留旧配置"
  exit 1
fi
if ! mv "$TMP" "$MODDIR/frpc.toml"; then
  echo "gen: 原子替换 frpc.toml 失败，保留旧配置" >&2
  write_gen_status error "原子替换 frpc.toml 失败"
  exit 1
fi
chmod 600 "$MODDIR/frpc.toml" 2>/dev/null
if ! mv "$SCREEN_TMP" "$MODDIR/frpc-screen.toml"; then
  echo "gen: 原子替换 frpc-screen.toml 失败" >&2
  SCREEN_ENTRY=error; SCREEN_DETAIL="独立画面入口配置写入失败"
  write_gen_status error "独立画面入口配置写入失败"
  exit 1
fi
chmod 600 "$MODDIR/frpc-screen.toml" 2>/dev/null

if [ "$CONFLICT_N" -gt 0 ]; then
  echo "gen: 已生成 $PROXY_N 个转发，$CONFLICT_N 项冲突/非法未转发（见上）" >&2
  write_gen_status conflict "已生成 $PROXY_N 个转发，$CONFLICT_N 项冲突未转发"
  exit 2
fi
write_gen_status ok "已生成 $PROXY_N 个转发"
exit 0
