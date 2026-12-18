#!/system/bin/sh
# 开机服务：ADB 5555（仅本机隧道可连）+ frp 反向隧道，单实例运行
# 结构：guardian（持锁）→ supervisor → adb_worker / tunnel_worker
#   supervisor 死了 guardian 拉起；worker 死了 supervisor 拉起。
# 状态文件（原子写，key=value，供界面读，不要再靠 pidof 猜）：
#   /data/adb/muse-tunnel.status  state=stopped|waiting_wifi|unauthenticated|connecting|connected
#   /data/adb/muse-adb.status     firewall=ok|fail  adb=on|off|blocked
#   /data/adb/muse-gen.status     gen.sh 写（result/conflict 明细）
# 也可以直接跑 `sh service.sh status` 现场判定并打印同一格式。
MODDIR=${0%/*}
LOG=/data/adb/adb5555.log
TLOG=/data/adb/phone-tunnel.log
LOCKDIR=/data/adb/muse-phone-service.lock
LOCK_TOKEN="$$-$(date +%s 2>/dev/null)"
TUNNEL_STATUS=/data/adb/muse-tunnel.status
ADB_STATUS=/data/adb/muse-adb.status
REASON_FILE=/data/adb/muse-tunnel.reason
SERVICE_STOP=/data/adb/muse-service.stop
AUDIT_LOG=/data/adb/muse-audit.log
AUTH_EXPIRY=/data/adb/muse-auth-expiry.conf
SUP_WATCH=""

now_s() { date +%s 2>/dev/null; }
log_a() { echo "$(date '+%F %T') $1" >> "$LOG"; }
log_t() { echo "$(date '+%F %T') $1" >> "$TLOG"; }
audit_log() {
  echo "$(date '+%F %T') $1" >> "$AUDIT_LOG" 2>/dev/null
  chmod 600 "$AUDIT_LOG" 2>/dev/null || true
  rotate_log "$AUDIT_LOG"
}
auth_expires_at() {
  _exp=$(grep '^expires_at=' "$AUTH_EXPIRY" 2>/dev/null | head -n 1 | cut -d= -f2-)
  case "$_exp" in ''|*[!0-9]*) _exp=0;; esac
  printf '%s' "$_exp"
}
auth_remaining() {
  _exp=$(auth_expires_at); _now=$(now_s)
  case "$_now" in ''|*[!0-9]*) _now=0;; esac
  if [ "$_exp" -gt "$_now" ]; then printf '%s' $((_exp - _now)); else printf '0'; fi
}
auth_expired() {
  _exp=$(auth_expires_at); _now=$(now_s)
  [ "$_exp" -gt 0 ] && [ "$_now" -ge "$_exp" ]
}
clean_val() { printf '%s' "$1" | tr '\n\r' '  ' | sed 's/^ *//;s/ *$//'; }

# ---- 单实例锁（mkdir 原子锁；PID+cmdline+进程启动时间三重校验，活锁不可抢占）----
proc_start() { # /proc/<pid>/stat 第 22 字段，防 PID 复用误判
  sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'
}
lock_owner_alive() {
  _pid=$(cat "$LOCKDIR/pid" 2>/dev/null)
  case "$_pid" in ''|*[!0-9]*) return 1;; esac
  [ -d "/proc/$_pid" ] || return 1
  tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q 'service\.sh' || return 1
  _start=$(cat "$LOCKDIR/start" 2>/dev/null)
  if [ -n "$_start" ] && [ "$(proc_start "$_pid")" != "$_start" ]; then
    return 1
  fi
  return 0
}
lock_is_ours() {
  [ "$(cat "$LOCKDIR/token" 2>/dev/null)" = "$LOCK_TOKEN" ]
}
acquire_lock() {
  _waited=0
  while [ $_waited -lt 8 ]; do
    if mkdir "$LOCKDIR" 2>/dev/null; then
      echo "$LOCK_TOKEN" > "$LOCKDIR/token"
      return 0
    fi
    if lock_owner_alive; then
      return 1
    fi
    # 无 pid 可能是刚抢到锁尚未写 pid，给它 2 秒再判陈旧
    if [ ! -f "$LOCKDIR/pid" ] && [ $_waited -lt 2 ]; then
      sleep 1; _waited=$((_waited+1)); continue
    fi
    # 回收陈旧锁：mv 原子搬走再 mkdir，两个回收者仅有一个能 mv 成功；
    # mv 前复核 pid 未变且仍非活锁，避免把刚被他人重建的活锁搬走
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
release_lock() {
  if lock_is_ours; then
    rm -rf "$LOCKDIR"
  fi
}

# ---- 日志轮转：超 256KB 只留最后 300 行（原地截断，不换 inode）----
rotate_log() {
  [ -f "$1" ] || return 0
  size=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) return 0;; esac
  if [ "$size" -gt 262144 ]; then
    tail -n 300 "$1" > "$1.rot" 2>/dev/null && cat "$1.rot" > "$1"
    rm -f "$1.rot"
  fi
}

# ---- 状态文件：临时文件+原子 mv，界面无法读取半成品 ----
state_label() {
  case "$1" in
    stopped) echo "已停止";;
    waiting_wifi) echo "等待 WiFi";;
    unauthenticated) echo "未认证";;
    connecting) echo "连接中";;
    connected) echo "已连接";;
    *) echo "$1";;
  esac
}
# 模块简介带运行状态：状态变化时改 module.prop 的 description 一行，
# 模块列表刷新就可查看（🟢已连接/🟡连接中/⚪已停止等，带 frpc PID）。
# 内容未变化不写文件（状态每 3 秒写一次，无法跟着反复改简介）。
update_module_desc() { # $1=state $2=frpc_pid
  case "$1" in
    connected) _icon="🟢"; _label="已连接";;
    connecting) _icon="🟡"; _label="连接中";;
    waiting_wifi) _icon="🟡"; _label="等待 WiFi";;
    unauthenticated) _icon="🔴"; _label="未认证";;
    stopped) _icon="⚪"; _label="已停止";;
    *) _icon="⚪"; _label="$1";;
  esac
  _desc="供 Muse 远程操作本设备 · $_icon $_label"
  case "$2" in ''|*[!0-9]*) ;; *) _desc="$_desc [PID: $2]";; esac
  _prop="$MODDIR/module.prop"
  [ -f "$_prop" ] || return 0
  _cur=$(grep '^description=' "$_prop" 2>/dev/null | head -n 1 | cut -d= -f2-)
  [ "$_cur" = "$_desc" ] && return 0
  _ptmp=$(mktemp "$MODDIR/.module.prop.XXXXXX" 2>/dev/null) || return 0
  if grep -v '^description=' "$_prop" > "$_ptmp" 2>/dev/null; then
    echo "description=$_desc" >> "$_ptmp"
    chmod 644 "$_ptmp" 2>/dev/null
    mv "$_ptmp" "$_prop" 2>/dev/null
  fi
  rm -f "$_ptmp"
}

# 连接中断通知与重连次数：由已连接状态转为连接中状态方视为连接中断，手动停止不发送通知；
# 每次点击「重启隧道」时重连次数重置为 0：界面写入 muse-reconnect.reset 标记，
# 该次手动重启造成的中断不计入次数、不发送通知，隧道重新连接成功后清除标记。
# 通知 5 分钟最多一条（时间戳文件节流），开关 /data/adb/muse-disc-notify.conf（0=关，默认开启）。
disc_notify() {
  [ "$(cat /data/adb/muse-disc-notify.conf 2>/dev/null)" = "0" ] && return 0
  _last=$(cat /data/adb/muse-disc-notify.last 2>/dev/null)
  case "$_last" in ''|*[!0-9]*) _last=0;; esac
  _now=$(now_s); case "$_now" in ''|*[!0-9]*) return 0;; esac
  [ $((_now - _last)) -lt 300 ] && return 0
  echo "$_now" > /data/adb/muse-disc-notify.last 2>/dev/null
  cmd notification post -S bigtext -t "Muse 手机助手" muse_tunnel "隧道连接已中断，正在自动重连" >/dev/null 2>&1 &
}
reconnect_count() {
  _c=$(cat /data/adb/muse-reconnect.count 2>/dev/null)
  case "$_c" in ''|*[!0-9]*) _c=0;; esac
  printf '%s' "$_c"
}
# write_tunnel_status <state> <detail> <frpc_pid>
write_tunnel_status() {
  _state=$1; _detail=$(clean_val "$2"); _fpid=$3
  _old_state=$(grep '^state=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)
  _since=$(grep '^since=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)
  case "$_since" in ''|*[!0-9]*) _since=$(now_s);; esac
  [ "$_old_state" = "$_state" ] || _since=$(now_s)
  if [ -f /data/adb/muse-reconnect.reset ]; then
    echo 0 > /data/adb/muse-reconnect.count 2>/dev/null
    [ "$_state" = "connected" ] && rm -f /data/adb/muse-reconnect.reset
  elif [ "$_old_state" = "connected" ] && [ "$_state" = "connecting" ]; then
    echo $(( $(reconnect_count) + 1 )) > /data/adb/muse-reconnect.count 2>/dev/null
    disc_notify
  fi
  _last_success=$(grep '^last_success=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)
  _last_disconnect=$(grep '^last_disconnect=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)
  case "$_last_success" in ''|*[!0-9]*) _last_success="";; esac
  case "$_last_disconnect" in ''|*[!0-9]*) _last_disconnect="";; esac
  [ "$_state" = connected ] && _last_success=$(now_s)
  if [ "$_old_state" = connected ] && [ "$_state" != connected ]; then _last_disconnect=$(now_s); fi
  if [ "$_old_state" != connected ] && [ "$_state" = connected ]; then audit_log "隧道已连接：方式 $(relay_on && echo Cloudflare中转 || echo 直连)，网络模式 $(net_mode)"; fi
  if [ "$_old_state" = connected ] && [ "$_state" != connected ]; then audit_log "隧道已断开：新状态 $(state_label "$_state")"; fi
  _wifi=no; wifi_ok && _wifi=ok
  _conflicts=$(grep '^conflict_count=' /data/adb/muse-gen.status 2>/dev/null | head -n 1 | cut -d= -f2-)
  case "$_conflicts" in ''|*[!0-9]*) _conflicts=0;; esac
  _tmp=$(mktemp /data/adb/.muse-tunnel.status.XXXXXX 2>/dev/null) || _tmp=$TUNNEL_STATUS.tmp.$$
  {
    echo "state=$_state"
    echo "label=$(state_label "$_state")"
    echo "detail=$_detail"
    echo "pid=$_fpid"
    echo "net_mode=$(net_mode)"
    if relay_on; then echo "relay=cloudflare"; else echo "relay=direct"; fi
    echo "relay_host=$(relay_conf_val host)"
    echo "wifi=$_wifi"
    echo "conflict_count=$_conflicts"
    echo "reconnects=$(reconnect_count)"
    echo "since=$_since"
    echo "last_success=$_last_success"
    echo "last_disconnect=$_last_disconnect"
    echo "auth_expires_at=$(auth_expires_at)"
    echo "auth_remaining=$(auth_remaining)"
    echo "updated=$(now_s)"
  } > "$_tmp" 2>/dev/null && mv "$_tmp" "$TUNNEL_STATUS" 2>/dev/null
  rm -f "$_tmp"
  update_module_desc "$_state" "$_fpid"
}
# write_adb_status <firewall ok|fail> <adb on|off|blocked> <detail>
write_adb_status() {
  _tmp=$(mktemp /data/adb/.muse-adb.status.XXXXXX 2>/dev/null) || _tmp=$ADB_STATUS.tmp.$$
  {
    echo "firewall=$1"
    echo "adb=$2"
    echo "detail=$(clean_val "$3")"
    echo "updated=$(now_s)"
  } > "$_tmp" 2>/dev/null && mv "$_tmp" "$ADB_STATUS" 2>/dev/null
  rm -f "$_tmp"
}

# ---- 网络模式 / WiFi 判定 ----
net_mode() {
  if [ "$(cat /data/adb/tunnel.net 2>/dev/null)" = "wifi" ]; then
    echo wifi
  else
    echo all
  fi
}
wifi_ok() {
  for _if in wlan0 wlan1; do
    if ip addr show "$_if" 2>/dev/null | grep -q 'inet '; then
      return 0
    fi
  done
  # ip 命令不可用时退回网卡状态文件
  if ! command -v ip >/dev/null 2>&1; then
    [ "$(cat /sys/class/net/wlan0/operstate 2>/dev/null)" = "up" ] && return 0
  fi
  return 1
}

# ---- ADB：默认仅转发 5555，服务运行时始终开启并由防火墙限定本机 ----
adb_switch() { printf '1'; }
adb_prop() { getprop service.adb.tcp.port 2>/dev/null; }
adb_apply() {
  cur=$(adb_prop)
  if [ "$1" = 1 ]; then
    [ "$cur" = 5555 ] && return 0
    setprop service.adb.tcp.port 5555
  else
    [ "$cur" = -1 ] && return 0
    setprop service.adb.tcp.port -1
  fi
  stop adbd
  start adbd
}

# ---- 防火墙：5555 仅本机可连。先装防火墙、校验通过，才允许开 ADB（失败关闭）----
# 校验不只是「规则存在」：INPUT 链里前两条 5555 规则必须是
# 本机 ACCEPT 在前、全网 DROP 在后，顺序错了等于未受保护。
fw_del4() { n=0; while [ $n -lt 20 ] && iptables -D INPUT "$@" 2>/dev/null; do n=$((n+1)); done; }
fw_del6() { n=0; while [ $n -lt 20 ] && ip6tables -D INPUT "$@" 2>/dev/null; do n=$((n+1)); done; }
ipv6_present() {
  [ -f /proc/net/if_inet6 ] && grep -q . /proc/net/if_inet6 2>/dev/null
}
fw_rules_ok() {
  command -v iptables >/dev/null 2>&1 || return 1
  _rules=$(iptables -S INPUT 2>/dev/null | grep -E -- '--dport 5555( |$)')
  [ -n "$_rules" ] || return 1
  _first=$(printf '%s\n' "$_rules" | sed -n '1p')
  _second=$(printf '%s\n' "$_rules" | sed -n '2p')
  case "$_first" in *127.0.0.1*ACCEPT*) ;; *) return 1;; esac
  case "$_second" in *' -s '*) return 1;; *DROP*) ;; *) return 1;; esac
  if ipv6_present; then
    command -v ip6tables >/dev/null 2>&1 || return 1
    _rules6=$(ip6tables -S INPUT 2>/dev/null | grep -E -- '--dport 5555( |$)')
    [ -n "$_rules6" ] || return 1
    _first6=$(printf '%s\n' "$_rules6" | sed -n '1p')
    _second6=$(printf '%s\n' "$_rules6" | sed -n '2p')
    case "$_first6" in *'::1'*ACCEPT*) ;; *) return 1;; esac
    case "$_second6" in *' -s '*) return 1;; *DROP*) ;; *) return 1;; esac
  fi
  return 0
}
setup_firewall() {
  if ! command -v iptables >/dev/null 2>&1; then
    log_a "防火墙安装失败：找不到 iptables，ADB 不会开启"
    return 1
  fi
  _rc=0
  fw_del4 -p tcp --dport 5555 -j DROP
  fw_del4 -p tcp --dport 5555 -s 127.0.0.1 -j ACCEPT
  fw_del4 -p tcp --dport 5555 -s 100.64.0.0/10 -j ACCEPT
  iptables -I INPUT -p tcp --dport 5555 -j DROP >> "$LOG" 2>&1 || _rc=1
  iptables -I INPUT -p tcp --dport 5555 -s 127.0.0.1 -j ACCEPT >> "$LOG" 2>&1 || _rc=1
  if ipv6_present; then
    if command -v ip6tables >/dev/null 2>&1; then
      fw_del6 -p tcp --dport 5555 -j DROP
      fw_del6 -p tcp --dport 5555 -s ::1 -j ACCEPT
      ip6tables -I INPUT -p tcp --dport 5555 -j DROP >> "$LOG" 2>&1 || _rc=1
      ip6tables -I INPUT -p tcp --dport 5555 -s ::1 -j ACCEPT >> "$LOG" 2>&1 || _rc=1
    else
      log_a "防火墙安装失败：有 IPv6 但找不到 ip6tables，ADB 不会开启"
      _rc=1
    fi
  fi
  if [ "$_rc" != 0 ] || ! fw_rules_ok; then
    log_a "防火墙安装/校验失败（规则缺失或顺序不正确），ADB 保持关闭，稍后自动重试"
    return 1
  fi
  return 0
}

# ---- 未认证不启动：server 与 token 都必须有效（非空、非占位、端口合法）----
trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
valid_port() {
  case "$1" in ''|*[!0-9]*) return 1;; esac
  v=$1
  while case "$v" in 0?*) true;; *) false;; esac; do v=${v#0}; done
  [ "${#v}" -le 5 ] || return 1
  [ "$v" -ge 1 ] && [ "$v" -le 65535 ]
}
is_placeholder() {
  case "$1" in ''|*YOUR_*|*your_*|*PLACEHOLDER*|*placeholder*|*CHANGE_ME*|*changeme*|*ChangeMe*|xxx*|XXX*) return 0;; *) return 1;; esac
}
server_conf_val() {
  trim "$(grep "^$1=" /data/adb/muse-server.conf 2>/dev/null | head -n 1 | cut -d= -f2-)"
}
auth_ok() {
  [ -f /data/adb/muse-server.conf ] || return 1
  server=$(server_conf_val server)
  token=$(server_conf_val token)
  port=$(server_conf_val port)
  is_placeholder "$server" && return 1
  is_placeholder "$token" && return 1
  case "$server" in *' '*|*'"'*|*'\'*) return 1;; esac
  [ -z "$port" ] || valid_port "$port" || return 1
  return 0
}
server_port() {
  _p=$(server_conf_val port)
  if valid_port "$_p"; then printf '%s' "$_p"; else printf '7000'; fi
}
config_fp() {
  cat /data/adb/muse-server.conf /data/adb/muse-scan-ports.conf /data/adb/muse-relay.conf \
      /data/adb/tunnel.net "$MODDIR/frpc.toml" 2>/dev/null | cksum
}
# Cloudflare 中转开关（工具页保存至 muse-relay.conf，gen.sh 生成 wss 配置）：
# 状态判定要认中转端口（默认 443），无法仍盯着直连隧道端口判已连接。
relay_conf_val() {
  trim "$(grep "^$1=" /data/adb/muse-relay.conf 2>/dev/null | head -n 1 | cut -d= -f2-)"
}
relay_on() { [ "$(relay_conf_val enabled)" = 1 ]; }
peer_port() {
  if relay_on; then
    _rp=$(relay_conf_val port)
    if valid_port "$_rp"; then printf '%s' "$_rp"; else printf '443'; fi
  else
    server_port
  fi
}

# ---- 真实连接判定：进程活着 + 到服务器的连接已建立 + 本次启动后认证成功日志 ----
# 三者齐全方视为 connected；仅有进程/仅有连接都只是 connecting，不报假已连接。
frpc_pid() {
  for _p in $(pidof frpc 2>/dev/null); do
    _cmd=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)
    case "$_cmd" in *frpc-screen.toml*) continue;; *frpc.toml*) printf '%s' "$_p"; return 0;; esac
  done
  _p=$(grep '^pid=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)
  case "$_p" in ''|*[!0-9]*) return 1;; esac
  if [ -d "/proc/$_p" ]; then
    _cmd=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)
    case "$_cmd" in *frpc-screen.toml*) return 1;; *frpc.toml*) printf '%s' "$_p"; return 0;; esac
  fi
  return 1
}
screen_frpc_pid() {
  for _p in $(pidof frpc 2>/dev/null); do
    _cmd=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)
    case "$_cmd" in *frpc-screen.toml*) printf '%s' "$_p"; return 0;; esac
  done
  return 1
}
kill_main_frpc() { _p=$(frpc_pid); [ -n "$_p" ] && kill "$_p" 2>/dev/null; return 0; }
kill_screen_frpc() { _p=$(screen_frpc_pid); [ -n "$_p" ] && kill "$_p" 2>/dev/null; return 0; }
kill_all_frpc() { kill_main_frpc; kill_screen_frpc; return 0; }
# worker 绑定启动时的 supervisor：supervisor 被杀（kill -9/OOM）时 worker
# 自己退出，不当孤儿和新 supervisor 的 worker 双跑。guardian 把当前
# supervisor pid 写在锁目录里，worker 启动时认领并只盯这一个 pid。
claim_supervisor() {
  _guardian=$(cat "$LOCKDIR/pid" 2>/dev/null)
  _tries=0
  while [ $_tries -lt 10 ]; do
    _sup=$(cat "$LOCKDIR/supervisor" 2>/dev/null)
    case "$_sup" in ''|*[!0-9]*) _sup="";; esac
    if [ -n "$_sup" ] && [ -d "/proc/$_sup" ]; then
      _ppid=$(sed 's/^.*) //' "/proc/$_sup/stat" 2>/dev/null | awk '{print $2}')
      if [ "$_ppid" = "$_guardian" ]; then
        printf '%s' "$_sup"
        return 0
      fi
    fi
    sleep 1; _tries=$((_tries+1))
  done
  printf ''
}
supervisor_alive() {
  [ -z "$SUP_WATCH" ] && return 0
  kill -0 "$SUP_WATCH" 2>/dev/null
}
established_ok() { # $1=frpc pid；仅认该进程自身已建立的连接
  _sport=$(peer_port)
  if ss -tnp state established 2>/dev/null | grep "pid=$1," | grep -qE ":$_sport( |$)"; then
    return 0
  fi
  # ss 无进程信息时，核对 frpc 进程文件描述符的 socket inode 与
  # /proc/net/tcp 中已建立连接的远端端口。不得以任意应用的 443 连接
  # 作为隧道已连接依据，代理节点连接会造成误判。
  _hex=$(printf '%04X' "$_sport" 2>/dev/null)
  [ -n "$_hex" ] || return 1
  _inodes=""
  for _fd in /proc/"$1"/fd/*; do
    _target=$(readlink "$_fd" 2>/dev/null)
    case "$_target" in socket:\[\*\]) _inodes="$_inodes ${_target#socket:\[}"; _inodes=${_inodes%\]};; esac
  done
  [ -n "$_inodes" ] || return 1
  awk -v hex="$_hex" -v inodes="$_inodes" '
    BEGIN { n=split(inodes,a," "); for(i=1;i<=n;i++) want[a[i]]=1 }
    NR>1 && $4=="01" { split($3,r,":"); if (r[2]==hex && ($10 in want)) found=1 }
    END { exit(found?0:1) }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}
auth_log_ok() { # $1=本次启动前日志行数偏移
  tail -n "+$1" "$TLOG" 2>/dev/null | \
    grep -Eq 'login to server success|start proxy success'
}
auth_log_ok_since_marker() {
  _marker=$(grep -n '隧道启动' "$TLOG" 2>/dev/null | tail -n 1 | cut -d: -f1)
  case "$_marker" in ''|*[!0-9]*) _marker=1;; esac
  auth_log_ok "$_marker"
}

# 可中断等待：配置/停止标记/重启请求/网络模式/WiFi 状态/认证状态任一变化立刻醒来
restart_mark() { cat /data/adb/muse-tunnel.restart 2>/dev/null; }
sleep_interruptible() {
  _secs=$1; _fp0=$(config_fp); _net0=$(net_mode); _rst0=$(restart_mark)
  _stop0=0; [ -f /data/adb/tunnel.stop ] && _stop0=1
  _auth0=0; auth_ok && _auth0=1
  _wifi0=0; wifi_ok && _wifi0=1
  _waited=0
  while [ $_waited -lt $_secs ]; do
    sleep 2; _waited=$((_waited+2))
    supervisor_alive || return 1
    _stop1=0; [ -f /data/adb/tunnel.stop ] && _stop1=1
    [ "$_stop1" != "$_stop0" ] && return 1
    [ "$(restart_mark)" != "$_rst0" ] && return 1
    [ "$(net_mode)" != "$_net0" ] && return 1
    _wifi1=0; wifi_ok && _wifi1=1
    [ "$_wifi1" != "$_wifi0" ] && return 1
    [ "$(config_fp)" != "$_fp0" ] && return 1
    _auth1=0; auth_ok && _auth1=1
    [ "$_auth1" != "$_auth0" ] && return 1
  done
  return 0
}

# ---- ADB worker：防火墙先行、周期校验补装、开关边沿、定时关闭、连接监控 ----
adb_worker() {
  trap 'exit 0' TERM INT
  SUP_WATCH=$(claim_supervisor)
  prev=""; prev_since=0; last_sw=""; timer_closed=0; fw_ok=0; cycle=0
  # 先防火墙，后 ADB：规则已好就不动它（worker 重启时不制造未受保护窗口）；
  # 规则不好先把可能未受保护的 5555 关闭，再装防火墙
  if fw_rules_ok; then
    fw_ok=1
  elif { [ "$(adb_prop)" = 5555 ] && adb_apply 0; setup_firewall; }; then
    fw_ok=1
  else
    [ "$(adb_prop)" = 5555 ] && adb_apply 0
    write_adb_status fail blocked "防火墙未正确安装，ADB 已保持关闭"
  fi
  while true; do
    if ! supervisor_alive; then
      log_a "supervisor 已退出，ADB worker 退出避免双跑"
      exit 0
    fi
    cycle=$((cycle+1))
    rotate_log "$LOG"
    cur_sw=$(adb_switch)
    if [ -n "$last_sw" ] && [ "$cur_sw" != "$last_sw" ]; then
      timer_closed=0
      if [ "$cur_sw" = 1 ]; then
        log_a "ADB 开关打开"
      else
        log_a "ADB 开关关闭"
        prev=""
      fi
    fi
    last_sw="$cur_sw"
    # 定时关闭（合并进本 worker；关闭后之后开关不顶回去，重新拨开关才恢复）
    if [ -f /data/adb/adb5555.offat ]; then
      offat=$(cat /data/adb/adb5555.offat 2>/dev/null)
      case "$offat" in ''|*[!0-9]*) offat=0;; esac
      if [ "$offat" -gt 0 ] && [ "$(now_s)" -ge "$offat" ]; then
        timer_closed=1
        adb_apply 0
        rm -f /data/adb/adb5555.offat
        log_a "定时关闭 ADB"
        cmd notification post -S bigtext -t "ADB 已定时关闭" adb5555 "到时间自动关闭了" 2>/dev/null
      fi
    fi
    desired=0
    [ "$cur_sw" = 1 ] && [ "$timer_closed" = 0 ] && desired=1
    # 防火墙周期校验：每 30 秒查一次（开关刚打开/上次失败时立刻查），
    # 规则被清/顺序被改就补装；补装前先关 ADB，不留未受保护窗口
    if [ "$fw_ok" != 1 ] || [ $((cycle % 3)) -eq 0 ]; then
      if ! fw_rules_ok; then
        if [ "$(adb_prop)" = 5555 ]; then
          log_a "防火墙规则缺失/顺序不正确，先关闭 ADB 再补装"
          adb_apply 0
        else
          log_a "防火墙规则缺失/顺序不正确，补装中"
        fi
        if setup_firewall; then
          fw_ok=1
          log_a "防火墙已补装并校验通过（5555 仅本机可连）"
        else
          fw_ok=0
        fi
      else
        fw_ok=1
      fi
    fi
    if [ "$desired" = 1 ] && [ "$fw_ok" = 1 ]; then
      if [ "$(adb_prop)" != 5555 ]; then
        adb_apply 1
        log_a "ADB 5555 已开启（防火墙已校验，仅本机隧道可连）"
      fi
      write_adb_status ok on "ADB 5555 已开启，仅本机隧道可连"
    elif [ "$desired" = 1 ]; then
      [ "$(adb_prop)" = 5555 ] && adb_apply 0
      write_adb_status fail blocked "防火墙未正确安装，ADB 已保持关闭，自动重试中"
    else
      if [ "$(adb_prop)" = 5555 ]; then
        adb_apply 0
        log_a "ADB 5555 已关闭"
      fi
      if [ "$fw_ok" = 1 ]; then
        write_adb_status ok off "ADB 已关闭"
      else
        write_adb_status fail off "ADB 已关闭，防火墙未正确配置"
      fi
      prev=""
    fi
    # ADB 连接监控
    if [ "$desired" = 1 ] && [ "$fw_ok" = 1 ]; then
      cur=$(ss -tn 2>/dev/null | grep ':5555' | grep ESTAB | awk '{print $5}' | sort | tr '\n' ' ')
      if [ "$cur" != "$prev" ]; then
        if [ -n "$cur" ]; then
          prev_since=$(now_s)
          log_a "连接中: $cur"
          audit_log "设备操作连接已建立：来源 $cur"
          cmd notification post -S bigtext -t "ADB 已连接" adb5555 "本机隧道正在连接您的设备" 2>/dev/null
        fi
        if [ -z "$cur" ] && [ -n "$prev" ]; then
          _dur=0; case "$prev_since" in ''|*[!0-9]*) ;; *) _dur=$(( $(now_s) - prev_since )); [ "$_dur" -lt 0 ] && _dur=0;; esac
          log_a "已断开: $prev 持续 ${_dur} 秒"
          audit_log "设备操作连接已断开：来源 $prev，持续 ${_dur} 秒"
          prev_since=0
          cmd notification post -S bigtext -t "ADB 已断开" adb5555 "本机隧道已断开连接" 2>/dev/null
        fi
        prev="$cur"
      fi
    fi
    # 分段睡，supervisor 死了能及时退出不当孤儿
    _s=0
    while [ $_s -lt 10 ]; do
      sleep 2; _s=$((_s+2))
      supervisor_alive || break
    done
  done
}

# ---- frpc 运行期间的看守：状态判定 + 主动断开条件 ----
# 仅 WiFi 模式切换至流量（或模式刚切成仅 WiFi 且不在 WiFi）真断 frpc；
# 停止标记/重启请求/修改配置/认证失效同样真断，并写明原因供主循环区分。
# 网络指纹：本机全局 IPv4 地址集合。WiFi↔流量切换、飞行模式更换出口时地址将变，
# 旧连接绑在旧网络上必死，与其等心跳超时，不如立刻终止 frpc 用新网络重拨。
net_fingerprint() {
  ip -4 addr show scope global 2>/dev/null | grep 'inet ' | awk '{print $2}' | sort | tr '\n' ' '
}
frpc_watcher() { # $1=frpc pid $2=日志偏移 $3=配置指纹 $4=重启标记
  _fpid=$1; _offset=$2; _fp=$3; _rst=$4
  _watch_start=$(now_s); _last_ok=$_watch_start; _netmode0=$(net_mode)
  _net_fp0=$(net_fingerprint)
  while kill -0 "$_fpid" 2>/dev/null; do
    if ! supervisor_alive; then
      echo supervisor > "$REASON_FILE"; kill "$_fpid" 2>/dev/null; return 0
    fi
    if [ -f /data/adb/tunnel.stop ]; then
      echo stop > "$REASON_FILE"; kill "$_fpid" 2>/dev/null; return 0
    fi
    if [ "$(restart_mark)" != "$_rst" ]; then
      echo restart > "$REASON_FILE"; kill "$_fpid" 2>/dev/null; return 0
    fi
    if [ "$(net_mode)" != "$_netmode0" ]; then
      echo netmode > "$REASON_FILE"; kill "$_fpid" 2>/dev/null; return 0
    fi
    if [ "$(config_fp)" != "$_fp" ]; then
      echo config > "$REASON_FILE"; kill "$_fpid" 2>/dev/null; return 0
    fi
    if ! auth_ok; then
      echo unauth > "$REASON_FILE"; kill "$_fpid" 2>/dev/null; return 0
    fi
    if [ "$(net_mode)" = wifi ] && ! wifi_ok; then
      sleep 2
      if [ "$(net_mode)" = wifi ] && ! wifi_ok && kill -0 "$_fpid" 2>/dev/null; then
        echo wifi > "$REASON_FILE"
        log_t "仅 WiFi 模式下 WiFi 已断开，主动断开隧道（不经流量）"
        kill "$_fpid" 2>/dev/null
        return 0
      fi
    fi
    # 网络变了（切换 WiFi/流量、飞行模式更换出口）：旧连接必死，立刻重拨，
    # 不等心跳超时。启动后 10 秒内不判，避免刚启动地址尚未稳就误杀。
    _net_fp1=$(net_fingerprint)
    if [ -n "$_net_fp0" ] && [ -n "$_net_fp1" ] && [ "$_net_fp1" != "$_net_fp0" ] \
       && [ $(( $(now_s) - _watch_start )) -ge 10 ]; then
      echo netchange > "$REASON_FILE"
      log_t "网络已切换（地址变化），立刻用新网络重连隧道"
      kill "$_fpid" 2>/dev/null
      return 0
    fi
    if established_ok "$_fpid" && auth_log_ok "$_offset"; then
      _last_ok=$(now_s)
      write_tunnel_status connected "已连接服务器，认证成功" "$_fpid"
    elif established_ok "$_fpid"; then
      write_tunnel_status connecting "已连接服务器，等待认证" "$_fpid"
    else
      write_tunnel_status connecting "正在连接服务器" "$_fpid"
    fi
    # 半死看门狗：进程仍活着但 60 秒未确认连接成功（回程丢包时连接无响应、
    # frpc 自己不退出），终止重拨，不无限等下去。
    if [ $(( $(now_s) - _last_ok )) -ge 60 ]; then
      echo stale > "$REASON_FILE"
      log_t "隧道 60 秒未确认连接成功（连接可能无响应），终止重拨"
      kill "$_fpid" 2>/dev/null
      return 0
    fi
    sleep 3
  done
}

# ---- 隧道 worker ----
tunnel_worker() {
  FRPC_PID=""; WATCH_PID=""
  trap '[ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null; [ -n "$FRPC_PID" ] && kill "$FRPC_PID" 2>/dev/null; exit 0' TERM INT
  SUP_WATCH=$(claim_supervisor)
  # 快速重连退避：2 秒起、翻倍、30 秒封顶。原来 10 秒起翻倍到 300 秒，
  # 断一次最长等 5 分钟；移动回程丢包时连接本就活十几秒，慢退避等于长期连接中断。
  backoff=2; last_notify=0
  while true; do
    if ! supervisor_alive; then
      log_t "supervisor 已退出，隧道 worker 退出避免双跑"
      exit 0
    fi
    if [ -f /data/adb/tunnel.stop ]; then
      backoff=2
      write_tunnel_status stopped "已手动停止" ""
      sleep_interruptible 10
      continue
    fi
    if [ "$(net_mode)" = wifi ] && ! wifi_ok; then
      backoff=2
      write_tunnel_status waiting_wifi "仅 WiFi 模式，当前不在 WiFi，等待 WiFi 后自动连接" ""
      sleep_interruptible 10
      continue
    fi
    if ! auth_ok; then
      backoff=2
      write_tunnel_status unauthenticated "仍未完成认证（服务器/密钥无效），不启动隧道" ""
      sleep_interruptible 10
      continue
    fi
    rotate_log "$TLOG"
    sh "$MODDIR/gen.sh" >> "$TLOG" 2>&1
    grc=$?
    if [ "$grc" = 1 ]; then
      _gres=$(grep '^result=' /data/adb/muse-gen.status 2>/dev/null | head -n 1 | cut -d= -f2-)
      if [ "$_gres" = unauthenticated ]; then
        write_tunnel_status unauthenticated "仍未完成认证（服务器/密钥无效），不启动隧道" ""
      else
        write_tunnel_status connecting "隧道配置生成失败，查看日志，30 秒后重试" ""
      fi
      sleep_interruptible 30
      continue
    elif [ "$grc" = 3 ]; then
      write_tunnel_status connecting "另一个配置生成正在运行，稍后重试" ""
      sleep_interruptible 10
      continue
    elif [ "$grc" = 2 ]; then
      log_t "配置有端口冲突，冲突项未转发，其余照常连接（明细见 muse-gen.status）"
    elif [ "$grc" != 0 ]; then
      write_tunnel_status connecting "隧道配置生成失败（rc=$grc），30 秒后重试" ""
      sleep_interruptible 30
      continue
    fi
    fp_before=$(config_fp)
    rst_before=$(restart_mark)
    log_offset=$(wc -l < "$TLOG" 2>/dev/null | tr -d ' ')
    case "$log_offset" in ''|*[!0-9]*) log_offset=0;; esac
    log_offset=$((log_offset+1))
    rm -f "$REASON_FILE"
    start_ts=$(now_s)
    log_t "隧道启动（网络模式 $(net_mode)）"
    write_tunnel_status connecting "正在连接服务器" ""
    "$MODDIR/frpc" -c "$MODDIR/frpc.toml" >> "$TLOG" 2>&1 &
    FRPC_PID=$!
    frpc_watcher "$FRPC_PID" "$log_offset" "$fp_before" "$rst_before" &
    WATCH_PID=$!
    write_tunnel_status connecting "正在连接服务器" "$FRPC_PID"
    wait "$FRPC_PID"
    rc=$?
    kill "$WATCH_PID" 2>/dev/null
    wait "$WATCH_PID" 2>/dev/null
    WATCH_PID=""; FRPC_PID=""
    reason=$(cat "$REASON_FILE" 2>/dev/null)
    now=$(now_s); runtime=$((now - start_ts))
    _was=$(grep '^state=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)
    if [ "$runtime" -ge 300 ] || [ "$_was" = connected ]; then backoff=2; fi
    case "$reason" in
      supervisor)
        log_t "supervisor 已退出，隧道 worker 退出避免双跑"
        exit 0;;
      wifi)
        backoff=2
        write_tunnel_status waiting_wifi "仅 WiFi 模式，WiFi 已断开，等待 WiFi 后自动连接" ""
        sleep 2; continue;;
      stop)
        backoff=2
        write_tunnel_status stopped "已手动停止" ""
        sleep 2; continue;;
      restart)
        backoff=2
        touch /data/adb/muse-reconnect.reset 2>/dev/null
        echo 0 > /data/adb/muse-reconnect.count 2>/dev/null
        log_t "隧道已按手动操作重启，重连次数已重置为 0，不发送连接中断通知"
        write_tunnel_status connecting "正在重启隧道" ""
        sleep 2; continue;;
      netmode)
        backoff=2
        log_t "网络连接模式已变更（当前：$(net_mode)），按新模式重新判定连接"
        if [ "$(net_mode)" = wifi ] && ! wifi_ok; then
          write_tunnel_status waiting_wifi "仅 WiFi 模式，当前未连接 WiFi，等待 WiFi 后自动连接" ""
        else
          write_tunnel_status connecting "网络连接模式已变更，正在重新连接服务器" ""
        fi
        sleep 1; continue;;
      config)
        backoff=2
        log_t "隧道因配置变更主动重启，不发送连接中断通知"
        write_tunnel_status connecting "正在重启隧道" ""
        sleep 2; continue;;
      stale|netchange)
        backoff=2
        log_t "隧道快速重连（$reason），不发送连接中断通知"
        write_tunnel_status connecting "正在重新连接服务器" ""
        sleep 1; continue;;
      unauth)
        backoff=2
        write_tunnel_status unauthenticated "认证已失效，隧道已断开" ""
        sleep 2; continue;;
    esac
    if [ -f /data/adb/tunnel.stop ] || [ "$rc" = 0 ] || [ "$rc" = 143 ] || [ "$(config_fp)" != "$fp_before" ]; then
      log_t "隧道主动停止/修改配置重启（rc=$rc），不发送断开启通知"
      backoff=2
      sleep 2
      continue
    fi
    log_t "隧道异常退出 rc=$rc 运行${runtime}秒，${backoff}秒后重连"
    write_tunnel_status connecting "隧道断开，${backoff} 秒后重连" ""
    if [ $((now - last_notify)) -ge 1800 ]; then
      cmd notification post -S bigtext -t "隧道已断开" tunnel "反向隧道断开，${backoff}秒后重连" 2>/dev/null
      last_notify=$now
    fi
    if ! sleep_interruptible "$backoff"; then
      log_t "退避等待被打断（修改配置/停止标记/重启请求/网络变化），立刻重判"
      backoff=2
      continue
    fi
    backoff=$((backoff * 2)); [ "$backoff" -gt 30 ] && backoff=30
  done
}

# ---- Root 命令通道（默认关闭，界面开关控制）----
# 开关文件 /data/adb/muse-root.enabled 存在才执行（仅有界面 root 能创建）。
# Muse 经 ADB（普通权限）把命令写入 /data/local/tmp/muse-root/req，
# 本 worker 以 root 执行（单条超时 120 秒），输出+退出码写回同目录 resp。
# 已关闭时收到请求直接回 ROOT_DISABLED 并删请求，不执行。每次执行记日志。
# 系统分区只读：/system /vendor 等系统文件的写/删/改一律拦截（ROOT_SYSTEM_PROTECTED），
# 读可以（ls/cat/grep 等）；/data 等非系统区不受影响。
ROOT_DIR=/data/local/tmp/muse-root
ROOT_LOG=/data/adb/muse-root.log
# 受保护的系统路径（分区 + 指向分区的根目录软链 + 内核设置 + 块设备）
# 仅接受根目录下的系统路径：/data/system、/data/vendor 是数据区，不拦
ROOT_SYS_RE='/(system|vendor|product|system_ext|odm|oem|apex|prism|optics|sys|etc|bin|lib|lib64|sbin)(/|[[:space:]"'"'"';|&)<>:]|$)'
ROOT_SYS_RE2='/(init|init\.rc|default\.prop|proc/sys|dev/block)(/|[[:space:]"'"'"';|&)<>:]|$)'
ROOT_PROTECTED_RE="(^|[[:space:]\"';|&(<:=])$ROOT_SYS_RE"
ROOT_PROTECTED_RE2="(^|[[:space:]\"';|&(<:=])$ROOT_SYS_RE2"
root_cmd_blocked() { # $1=命令；命中系统文件写删改返回 0（拦截）
  _c=$(printf '%s' "$1" | tr '\n\r' ';;')
  # 重新挂载读写 / 挂载卸载 / 块设备改读写：直接拦（mount 无参只是列出，放行）
  printf '%s' "$_c" | grep -Eq 'remount[^;|&]*[,[:space:]]rw([,[:space:]]|$)|(^|[;|&[:space:]])(umount|blockdev)[[:space:]]|(^|[;|&[:space:]])mount[[:space:]]+[^|;&]' && return 0
  # 重定向写进系统区 / 块设备（/dev/null 等除外）
  printf '%s' "$_c" | grep -Eq ">>?[[:space:]]*[\"']?($ROOT_SYS_RE|$ROOT_SYS_RE2)" && return 0
  printf '%s' "$_c" | grep -Eq ">>?[[:space:]]*[\"']?/dev/(block|mapper)(/|[[:space:]\"';|&)<>:]|$)" && return 0
  # dd 写系统区/块设备
  printf '%s' "$_c" | grep -Eq "of=[\"']?($ROOT_SYS_RE|$ROOT_SYS_RE2|/dev/)" && return 0
  # 相对路径写系统区（cd / 后 rm system/x、rm ./vendor/x）
  if printf '%s' "$_c" | grep -Eq '(^|[;|&[:space:]"'"'"'])(rm|rmdir|mv|cp|chmod|chown|chcon|touch|mkdir|ln|install|tee|truncate|shred|dd|rsync|tar|unzip|cpio|patch)([[:space:]]|$)'; then
    printf '%s' "$_c" | grep -Eq '(^|[;|&[:space:]"'"'"'])(\./|\.\./)*(system|vendor|product|system_ext|odm|oem|apex|prism|optics)/' && return 0
  fi
  # 未碰系统路径：放行
  printf '%s' "$_c" | grep -Eq "$ROOT_PROTECTED_RE|$ROOT_PROTECTED_RE2" || return 1
  # 碰了系统路径 + 写删改类命令：拦（读类 ls/cat/grep/stat 等不在此列，放行；
  # 读写混在一条命令里也将拦，拆成两条即可，这是故意的从严）
  printf '%s' "$_c" | grep -Eq '(^|[;|&[:space:]"'"'"'])(rm|rmdir|mv|cp|chmod|chown|chcon|touch|mkdir|ln|install|tee|truncate|shred|dd|rsync|tar|unzip|cpio|patch)([[:space:]]|$)' && return 0
  # sed/perl 原地改、find 删除/执行
  printf '%s' "$_c" | grep -Eq '(^|[;|&[:space:]])(sed|perl)([[:space:]][^;|&]*)?[[:space:]]-i([[:space:]]|$)' && return 0
  printf '%s' "$_c" | grep -Eq '[[:space:]](-delete|-exec|-execdir)([[:space:]]|$)' && return 0
  # 先 cd/变量指向系统区、再重定向写（规避字面路径的写法）
  if printf '%s' "$_c" | grep -Eq "(^|[;|&[:space:]])(cd[[:space:]]+|[A-Za-z_][A-Za-z0-9_]*=)[\"']?($ROOT_SYS_RE|$ROOT_SYS_RE2)"; then
    printf '%s' "$_c" | grep -Eq '>>?[[:space:]]*[^[:space:];&|]' && return 0
  fi
  return 1
}
root_dir_fix() { # 目录本身也要让 shell 能进：权限+属主+SELinux 标签一起修
  mkdir -p "$ROOT_DIR" 2>/dev/null
  chmod 777 "$ROOT_DIR" 2>/dev/null
  chown 2000:2000 "$ROOT_DIR" 2>/dev/null
  chcon u:object_r:shell_data_file:s0 "$ROOT_DIR" 2>/dev/null
}
root_publish_resp() { # $1=临时回包文件（须在 ROOT_DIR 内）；修复后权限/标签再原子改名
  chmod 666 "$1" 2>/dev/null
  chown 2000:2000 "$1" 2>/dev/null
  chcon u:object_r:shell_data_file:s0 "$1" 2>/dev/null
  mv -f "$1" "$ROOT_DIR/resp" 2>/dev/null
  chmod 666 "$ROOT_DIR/resp" 2>/dev/null
  chown 2000:2000 "$ROOT_DIR/resp" 2>/dev/null
  chcon u:object_r:shell_data_file:s0 "$ROOT_DIR/resp" 2>/dev/null
}
root_worker() {
  trap 'exit 0' TERM INT
  SUP_WATCH=$(claim_supervisor)
  root_dir_fix
  while true; do
    if ! supervisor_alive; then
      exit 0
    fi
    if [ -f "$ROOT_DIR/req" ]; then
      # 先原子搬走再读，避免读到写一半的命令、也防符号链接指向请勿处
      if mv "$ROOT_DIR/req" /data/adb/.muse-root-req.run 2>/dev/null; then
        _cmd=$(cat /data/adb/.muse-root-req.run 2>/dev/null)
        rm -f /data/adb/.muse-root-req.run
        root_dir_fix
        # 回包临时文件直接写在 ROOT_DIR 里（旧版写 /data/adb 再搬过来，
        # SELinux 标签不正确，shell 读不了 resp）；发布时再修权限/属主/标签
        _rtmp="$ROOT_DIR/.resp.tmp"
        rm -f "$_rtmp"
        if [ ! -f /data/adb/muse-root.enabled ]; then
          echo "$(date '+%F %T') root 通道已关闭，拒绝执行：$(printf '%s' "$_cmd" | head -c 200)" >> "$ROOT_LOG"; audit_log "Root 命令被拒绝：通道已关闭"
          printf 'ROOT_DISABLED\n__RC__=126\n' > "$_rtmp"
        elif [ -z "$_cmd" ]; then
          printf 'ROOT_EMPTY\n__RC__=2\n' > "$_rtmp"
        elif root_cmd_blocked "$_cmd"; then
          echo "$(date '+%F %T') root 拦截系统文件写删改：$(printf '%s' "$_cmd" | head -c 500)" >> "$ROOT_LOG"; audit_log "Root 命令被拦截：尝试修改系统文件"
          rotate_log "$ROOT_LOG"
          printf 'ROOT_SYSTEM_PROTECTED 系统文件只读，写/删/改已被拦截（读可以，/data 等非系统区不受影响）\n__RC__=126\n' > "$_rtmp"
        else
          echo "$(date '+%F %T') root 执行：$(printf '%s' "$_cmd" | head -c 500)" >> "$ROOT_LOG"; audit_log "Root 命令已执行：$(printf '%s' "$_cmd" | head -c 200)"
          rotate_log "$ROOT_LOG"
          if command -v timeout >/dev/null 2>&1; then
            timeout 120 sh -c "$_cmd" > "$_rtmp" 2>&1
          else
            sh -c "$_cmd" > "$_rtmp" 2>&1
          fi
          _rc=$?
          echo "__RC__=$_rc" >> "$_rtmp"
          echo "$(date '+%F %T') root 执行完 rc=$_rc" >> "$ROOT_LOG"; audit_log "Root 命令执行完成：退出码 $_rc"
        fi
        root_publish_resp "$_rtmp"
      fi
    fi
    sleep 1
  done
}


# ---- 通知转发 worker（默认关闭，界面开关 /data/adb/muse-notify.enabled）----
notify_worker() {
  trap 'exit 0' TERM INT
  SUP_WATCH=$(claim_supervisor)
  while true; do
    supervisor_alive || exit 0
    if [ -f /data/adb/muse-notify.enabled ]; then
      sh "$MODDIR/notify.sh" 2>/dev/null
    fi
    sleep 15
  done
}

# ---- supervisor：拉起并看守两个 worker；锁被他人拿走就退出（42=不要重启）----
supervisor() {
  ADB_PID=""; TUN_PID=""; ROOT_PID=""; NOTIFY_PID=""
  trap '[ -n "$ADB_PID" ] && kill "$ADB_PID" 2>/dev/null; [ -n "$TUN_PID" ] && kill "$TUN_PID" 2>/dev/null; [ -n "$ROOT_PID" ] && kill "$ROOT_PID" 2>/dev/null; [ -n "$NOTIFY_PID" ] && kill "$NOTIFY_PID" 2>/dev/null; kill_all_frpc; write_tunnel_status stopped "服务已停止" ""; exit 0' TERM INT
  while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do sleep 2; done
  sleep 5
  rotate_log "$LOG"; rotate_log "$TLOG"
  chmod 755 "$MODDIR/frpc" 2>/dev/null
  # 仅在本次开机第一次启动时清停止标记；守护重启无法把用户手动停止覆盖
  _boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  if [ -n "$_boot_id" ] && [ "$(cat /data/adb/.muse-boot-id 2>/dev/null)" != "$_boot_id" ]; then
    rm -f /data/adb/tunnel.stop "$SERVICE_STOP"
    echo "$_boot_id" > /data/adb/.muse-boot-id
  fi
  log_a "模块服务启动（guardian+supervisor 守护）"
  audit_log "全部模块服务已启动"
  write_tunnel_status connecting "服务启动中" ""
  adb_worker &
  ADB_PID=$!
  tunnel_worker &
  TUN_PID=$!
  root_worker &
  ROOT_PID=$!
  notify_worker &
  NOTIFY_PID=$!
  # 已删除旧版独立画面入口：清理旧版残留进程与数据
  kill_screen_frpc
  rm -f "$MODDIR/screen.sh" "$MODDIR/screen-cgi.sh" "$MODDIR/screen.html" "$MODDIR/frpc-screen.toml"
  rm -rf /data/adb/muse-screen
  rm -f /data/adb/muse-screen.status /data/adb/muse-screen-frpc.log
  while true; do
    sleep 5
    if auth_expired; then
      log_a "连接授权已到期，停止全部模块服务"
      audit_log "连接授权已到期，全部模块服务已自动停止"
      cmd notification post -S bigtext -t "Muse 手机助手" muse_auth_expiry "连接授权已到期，服务已自动停止" >/dev/null 2>&1 &
      : > "$SERVICE_STOP"
    fi
    if [ -f "$SERVICE_STOP" ]; then
      log_a "收到停止全部服务请求，supervisor 退出"
      [ -n "$ADB_PID" ] && kill "$ADB_PID" 2>/dev/null
      [ -n "$TUN_PID" ] && kill "$TUN_PID" 2>/dev/null
      [ -n "$ROOT_PID" ] && kill "$ROOT_PID" 2>/dev/null
      [ -n "$NOTIFY_PID" ] && kill "$NOTIFY_PID" 2>/dev/null
      kill_all_frpc
      write_tunnel_status stopped "全部模块服务已停止" ""
      exit 43
    fi
    if ! lock_is_ours; then
      log_a "单实例锁已被其他实例接管，本实例退出，避免双跑"
      [ -n "$ADB_PID" ] && kill "$ADB_PID" 2>/dev/null
      [ -n "$TUN_PID" ] && kill "$TUN_PID" 2>/dev/null
      [ -n "$ROOT_PID" ] && kill "$ROOT_PID" 2>/dev/null
      [ -n "$NOTIFY_PID" ] && kill "$NOTIFY_PID" 2>/dev/null
      _fp=$(frpc_pid); [ -n "$_fp" ] && kill "$_fp" 2>/dev/null
      exit 42
    fi
    if ! kill -0 "$ADB_PID" 2>/dev/null; then
      wait "$ADB_PID" 2>/dev/null
      log_a "ADB 守护进程退出，重新拉起"
      adb_worker &
      ADB_PID=$!
    fi
    if ! kill -0 "$TUN_PID" 2>/dev/null; then
      wait "$TUN_PID" 2>/dev/null
      log_t "隧道守护进程退出，重新拉起"
      tunnel_worker &
      TUN_PID=$!
    fi
    if ! kill -0 "$ROOT_PID" 2>/dev/null; then
      wait "$ROOT_PID" 2>/dev/null
      log_a "root 通道守护进程退出，重新拉起"
      root_worker &
      ROOT_PID=$!
    fi
    if ! kill -0 "$NOTIFY_PID" 2>/dev/null; then
      wait "$NOTIFY_PID" 2>/dev/null
      log_a "通知转发守护进程退出，重新拉起"
      notify_worker &
      NOTIFY_PID=$!
    fi
  done
}

# ---- guardian：持锁看守 supervisor，死了就拉起（退避防崩溃重复发送）----
guardian() {
  SUP_PID=""
  trap '[ -n "$SUP_PID" ] && kill "$SUP_PID" 2>/dev/null; wait "$SUP_PID" 2>/dev/null; release_lock; exit 0' TERM INT
  _backoff=5
  while true; do
    if [ -f "$SERVICE_STOP" ]; then
      release_lock
      exit 43
    fi
    if ! lock_is_ours; then
      exit 42
    fi
    _start=$(now_s)
    supervisor &
    SUP_PID=$!
    echo "$SUP_PID" > "$LOCKDIR/supervisor"
    wait "$SUP_PID"
    rc=$?
    SUP_PID=""
    if [ "$rc" = 42 ]; then
      exit 42
    fi
    if [ "$rc" = 43 ] || [ -f "$SERVICE_STOP" ]; then
      release_lock
      exit 43
    fi
    _ran=$(( $(now_s) - _start ))
    [ "$_ran" -ge 300 ] && _backoff=5
    log_a "supervisor 退出（rc=$rc，运行 ${_ran} 秒），${_backoff} 秒后重新拉起"
    write_tunnel_status connecting "守护进程正在重启" ""
    sleep "$_backoff"
    _backoff=$((_backoff * 2)); [ "$_backoff" -gt 60 ] && _backoff=60
  done
}

# ---- 全部服务状态、通道测试、停止/启动服务 ----
service_pid_alive() { # $1=pid 文件
  _p=$(cat "$1" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*) return 1;; esac
  [ -d "/proc/$_p" ] || return 1
  tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'service\.sh' || return 1
  printf '%s' "$_p"
}
service_state() {
  if service_pid_alive "$LOCKDIR/pid" >/dev/null || service_pid_alive "$LOCKDIR/supervisor" >/dev/null; then
    echo running
  else
    echo stopped
  fi
}
channel_target() {
  if relay_on; then
    _host=$(relay_conf_val host); _port=$(relay_conf_val port)
    valid_port "$_port" || _port=443
    echo "cloudflare|$_host|$_port"
  else
    _host=$(server_conf_val server); _port=$(server_port)
    echo "direct|$_host|$_port"
  fi
}
test_channel() {
  _target=$(channel_target)
  _mode=$(printf '%s' "$_target" | cut -d'|' -f1)
  _host=$(printf '%s' "$_target" | cut -d'|' -f2)
  _port=$(printf '%s' "$_target" | cut -d'|' -f3)
  _dns=fail; _tcp=fail; _latency=""
  case "$_host" in
    ''|-*|*[!A-Za-z0-9._:-]*) _dns=fail;;
    *[!0-9.]*) 
      if command -v getent >/dev/null 2>&1 && getent hosts "$_host" >/dev/null 2>&1; then _dns=ok
      elif command -v nslookup >/dev/null 2>&1 && nslookup "$_host" >/dev/null 2>&1; then _dns=ok
      elif ping -c 1 -W 2 "$_host" >/dev/null 2>&1; then _dns=ok
      else
        _ping_out=$(ping -c 1 -W 2 "$_host" 2>&1)
        case "$_ping_out" in *"unknown host"*|*"Name or service not known"*|*"bad address"*) _dns=fail;; *) _dns=ok;; esac
      fi;;
    *) _dns=skip;;
  esac
  _bb=""
  for _b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox; do
    [ -x "$_b" ] && _bb=$_b && break
  done
  # TCP 只判入口可达，不用建连耗时当延迟：TUN/代理会先完成本机握手，
  # 测到的十几毫秒是本机代理层响应，不是到服务器的往返延迟。
  if [ -n "$_host" ] && valid_port "$_port"; then
    if [ -n "$_bb" ]; then "$_bb" nc -z -w 5 "$_host" "$_port" >/dev/null 2>&1 && _tcp=ok
    elif command -v nc >/dev/null 2>&1; then nc -z -w 5 "$_host" "$_port" >/dev/null 2>&1 && _tcp=ok
    fi
  fi
  _latency=""; _latency_method=none
  if [ "$_tcp" = ok ] && [ -f "$MODDIR/latency.sh" ]; then
    _lat_out=$(sh "$MODDIR/latency.sh" 2>/dev/null)
    _latency=$(printf '%s\n' "$_lat_out" | sed -n 's/^latency_ms=//p' | head -n 1)
    _latency_method=$(printf '%s\n' "$_lat_out" | sed -n 's/^method=//p' | head -n 1)
    case "$_latency" in ''|*[!0-9]*) _latency="";; esac
    case "$_latency_method" in ping|app) ;; *) _latency_method=none; _latency="";; esac
  fi
  _fpid=$(frpc_pid); _frpc=stopped; [ -n "$_fpid" ] && _frpc=running
  _est=fail; [ -n "$_fpid" ] && established_ok "$_fpid" && _est=ok
  _auth=fail; auth_log_ok_since_marker && _auth=ok
  _service=$(service_state)
  if [ "$_service" = running ] && [ "$_frpc" = running ] && [ "$_est" = ok ] && [ "$_auth" = ok ]; then
    _overall=ok; _state=connected; _detail="已连接服务器，认证成功"
  elif [ "$_tcp" = ok ]; then
    _overall=partial; _state=connecting; _detail="入口可达，但隧道尚未确认登录"
  else
    _overall=fail; _state=connecting; _detail="入口不可达或隧道进程未运行"
  fi
  if [ -f /data/adb/tunnel.stop ]; then _state=stopped; _detail="已手动停止隧道"; fi
  if [ "$_service" = stopped ]; then _state=stopped; _detail="全部模块服务已停止"; fi
  echo "result=test_done"
  echo "overall=$_overall"
  echo "mode=$_mode"
  echo "host=$_host"
  echo "port=$_port"
  echo "dns=$_dns"
  echo "tcp=$_tcp"
  echo "latency_ms=$_latency"
  echo "latency_method=$_latency_method"
  echo "service=$_service"
  echo "frpc=$_frpc"
  echo "pid=$_fpid"
  echo "established=$_est"
  echo "auth_log=$_auth"
  echo "state=$_state"
  echo "detail=$_detail"
}
stop_all_service() {
  atomic_write_file "$SERVICE_STOP" "stopped
" || return 1
  kill_all_frpc
  _guardian=$(service_pid_alive "$LOCKDIR/pid")
  _supervisor=$(service_pid_alive "$LOCKDIR/supervisor")
  [ -n "$_guardian" ] && kill "$_guardian" 2>/dev/null
  [ -n "$_supervisor" ] && kill "$_supervisor" 2>/dev/null
  _i=0
  while [ $_i -lt 8 ] && [ "$(service_state)" = running ]; do sleep 1; _i=$((_i+1)); done
  # 守护链未在限时内退出时，终止其余模块服务进程；排除当前 control 进程。
  for _proc in /proc/[0-9]*; do
    _p=${_proc#/proc/}
    [ "$_p" = "$$" ] && continue
    _cmd=$(tr '\0' ' ' < "$_proc/cmdline" 2>/dev/null)
    case "$_cmd" in *"$MODDIR/service.sh"*" control "*) continue;; *"$MODDIR/service.sh"*) kill "$_p" 2>/dev/null;; esac
  done
  kill_all_frpc
  _i=0
  while [ $_i -lt 5 ] && [ "$(service_state)" = running ]; do sleep 1; _i=$((_i+1)); done
  if [ "$(service_state)" != running ]; then rm -rf "$LOCKDIR"; fi
  write_tunnel_status stopped "全部模块服务已停止" ""
  log_a "全部模块服务已按界面操作停止"
  audit_log "全部模块服务已手动停止"
  echo "result=service_stopped"
  echo "service=$(service_state)"
  echo "pid=$(frpc_pid)"
}
start_all_service() {
  if auth_expired; then
    rm -f "$AUTH_EXPIRY"
    audit_log "用户手动启动服务，已清除到期的连接授权"
  fi
  rm -f "$SERVICE_STOP" /data/adb/tunnel.stop
  if [ "$(service_state)" != running ]; then
    rm -rf "$LOCKDIR"
    sh "$MODDIR/service.sh" >/dev/null 2>&1
  fi
  _i=0
  while [ $_i -lt 10 ] && [ "$(service_state)" != running ]; do sleep 1; _i=$((_i+1)); done
  echo "result=service_start_requested"
  echo "service=$(service_state)"
  echo "guardian_pid=$(service_pid_alive "$LOCKDIR/pid")"
  echo "supervisor_pid=$(service_pid_alive "$LOCKDIR/supervisor")"
  echo "pid=$(frpc_pid)"
}

# ---- 现场状态判定（sh service.sh status）：不启动服务，只打印真实状态 ----
print_status() {
  _fpid=$(frpc_pid)
  _service=$(service_state)
  if [ "$_service" = stopped ]; then
    _state=stopped; _detail="全部模块服务已停止"
  elif [ -f /data/adb/tunnel.stop ]; then
    _state=stopped; _detail="已手动停止"
  elif [ "$(net_mode)" = wifi ] && ! wifi_ok; then
    _state=waiting_wifi; _detail="仅 WiFi 模式，当前不在 WiFi"
  elif ! auth_ok; then
    _state=unauthenticated; _detail="仍未完成认证（服务器/密钥无效）"
  elif [ -n "$_fpid" ] && established_ok "$_fpid" && auth_log_ok_since_marker; then
    _state=connected; _detail="已连接服务器，认证成功"
  elif [ -n "$_fpid" ]; then
    _state=connecting; _detail="隧道进程运行中，尚未确认连接成功"
  else
    _state=connecting; _detail="隧道进程未运行（重连等待或服务未启动）"
  fi
  echo "state=$_state"
  echo "label=$(state_label "$_state")"
  echo "detail=$_detail"
  echo "pid=$_fpid"
  echo "service=$_service"
  echo "guardian_pid=$(service_pid_alive "$LOCKDIR/pid")"
  echo "supervisor_pid=$(service_pid_alive "$LOCKDIR/supervisor")"
  echo "net_mode=$(net_mode)"
  if relay_on; then echo "relay=cloudflare"; else echo "relay=direct"; fi
  echo "relay_host=$(relay_conf_val host)"
  if wifi_ok; then echo "wifi=ok"; else echo "wifi=no"; fi
  echo "reconnects=$(reconnect_count)"
  echo "since=$(grep '^since=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)"
  echo "last_success=$(grep '^last_success=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)"
  echo "last_disconnect=$(grep '^last_disconnect=' "$TUNNEL_STATUS" 2>/dev/null | head -n 1 | cut -d= -f2-)"
  echo "auth_expires_at=$(auth_expires_at)"
  echo "auth_remaining=$(auth_remaining)"
  echo "updated=$(now_s)"
}


# ---- 界面四项隧道控制：统一入口，标记原子写入并回读，进程真实终止 ----
# restart：清除停止标记、写入重启标记、重连次数重置为 0、终止隧道进程，守护按新进程重连。
# stop：写入停止标记并终止隧道进程；守护见停止标记不拉起，直至 restart 清除标记。
# wifi/all：原子写入网络模式并终止当前 frpc，守护按新模式重新判定；仅 WiFi 且未连 WiFi 不连接。
atomic_write_file() { # $1=path $2=content
  _tmp=$1.tmp.$$
  printf '%s' "$2" > "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
  chmod 600 "$_tmp" 2>/dev/null || true
  mv "$_tmp" "$1" 2>/dev/null || { rm -f "$_tmp"; return 1; }
  [ "$(cat "$1" 2>/dev/null)" = "$(printf '%s' "$2" | sed 's/[[:space:]]*$//')" ]
}
control_tunnel() {
  _action=$1; _arg=$2; _old_pid=$(frpc_pid)
  case "$_action" in
    test)
      test_channel
      ;;
    stop-service)
      stop_all_service
      ;;
    start-service)
      start_all_service
      ;;
    auth-expiry)
      case "$_arg" in
        0)
          rm -f "$AUTH_EXPIRY" || return 1
          audit_log "连接授权已设置为长期有效"
          echo "result=auth_expiry_saved"
          echo "auth_expires_at=0"
          echo "auth_remaining=0"
          ;;
        3600|14400|43200|86400)
          _expires=$(( $(now_s) + _arg ))
          atomic_write_file "$AUTH_EXPIRY" "expires_at=$_expires
" || return 1
          audit_log "连接授权时限已设置：${_arg} 秒后自动停止服务"
          echo "result=auth_expiry_saved"
          echo "auth_expires_at=$_expires"
          echo "auth_remaining=$_arg"
          ;;
        *) echo "result=invalid_auth_expiry"; return 2;;
      esac
      ;;
    restart)
      rm -f /data/adb/tunnel.stop || return 1
      _mark="$(now_s)-$$"
      atomic_write_file /data/adb/muse-tunnel.restart "$_mark
" || return 1
      touch /data/adb/muse-reconnect.reset || return 1
      atomic_write_file /data/adb/muse-reconnect.count "0
" || return 1
      if [ "$(service_state)" != running ]; then start_all_service >/dev/null; fi
      kill_all_frpc
      echo "result=restart_requested"
      echo "old_pid=$_old_pid"
      echo "reconnects=0"
      echo "net_mode=$(net_mode)"
      ;;
    stop)
      atomic_write_file /data/adb/tunnel.stop "stopped
" || return 1
      kill_all_frpc
      write_tunnel_status stopped "已手动停止" ""
      echo "result=stop_requested"
      echo "old_pid=$_old_pid"
      echo "net_mode=$(net_mode)"
      ;;
    config-restart)
      # 配置变更专用重启：终止当前 frpc 并立即写入连接中状态，
      # 守护进程按已重写的 frpc.toml 重新登录；不重置重连次数。
      # 若全部服务未运行，先启动守护链，避免只杀 frpc 后无人重新拉起。
      if [ "$(service_state)" != running ]; then start_all_service >/dev/null; fi
      kill_all_frpc
      write_tunnel_status connecting "配置已变更，正在按新配置重新连接服务器" ""
      echo "result=config_restart_requested"
      echo "old_pid=$_old_pid"
      if relay_on; then echo "relay=cloudflare"; else echo "relay=direct"; fi
      echo "relay_host=$(relay_conf_val host)"
      ;;
    wifi|all)
      atomic_write_file /data/adb/tunnel.net "$_action
" || return 1
      kill_all_frpc
      if [ "$_action" = wifi ] && ! wifi_ok; then
        write_tunnel_status waiting_wifi "仅 WiFi 模式，当前未连接 WiFi，等待 WiFi 后自动连接" ""
      else
        write_tunnel_status connecting "网络连接模式已变更，正在重新连接服务器" ""
      fi
      echo "result=netmode_saved"
      echo "old_pid=$_old_pid"
      echo "net_mode=$(net_mode)"
      if wifi_ok; then echo "wifi=ok"; else echo "wifi=no"; fi
      ;;
    *) echo "result=invalid_action"; return 2;;
  esac
}
if [ "$1" = control ]; then
  control_tunnel "$2" "$3"
  exit $?
fi

if [ "$1" = status ]; then
  print_status
  exit 0
fi

if ! acquire_lock; then
  exit 0
fi
guardian &
_gpid=$!
echo "$_gpid" > "$LOCKDIR/pid"
proc_start "$_gpid" > "$LOCKDIR/start"
exit 0
