#!/system/bin/sh
# 生成 frpc.toml：严格解析服务器配置，端口/名称全校验、去重
# - 全程持锁（mkdir 原子锁+PID 存活校验），并发调用排队，不互相覆盖
# - 先写同目录临时文件（600），校验后再原子 mv，读方永远看不到半成品
# - 端口冲突/非法行不静默丢弃：逐条写 stderr + /data/adb/muse-gen.status，
#   并以退出码 2 报告（toml 已生成、冲突项未转发）；1=未认证/致命，3=等锁超时
# - 开关配置缺失/为空/无有效项时不默认全开：只开 adb，其余全关并明确报告
MODDIR=${0%/*}
CONF=/data/adb/muse-server.conf
GENSTATUS=/data/adb/muse-gen.status
LOCKDIR=/data/adb/muse-gen.lock
TMP=$MODDIR/.frpc.toml.tmp.$$
LOCK_TOKEN="$$-$(date +%s 2>/dev/null)"
HAVE_LOCK=0
PROXY_LIST=""; PROXY_N=0; SWITCH_SOURCE=unknown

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
  rm -f "$TMP"
  release_gen_lock
}
trap cleanup EXIT INT TERM

if ! acquire_gen_lock; then
  echo "gen: 等锁超时（另一个 gen 正在运行），本次未生成" >&2
  exit 3
fi

: > "$TMP" || { echo "gen: 无法创建临时文件 $TMP" >&2; exit 1; }
chmod 600 "$TMP" 2>/dev/null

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
EOF2
  if [ -s "$TMP" ] && mv "$TMP" "$MODDIR/frpc.toml"; then
    chmod 600 "$MODDIR/frpc.toml" 2>/dev/null
  else
    echo "gen: 占位配置写入失败" >&2
    write_gen_status error "占位配置写入失败"
    exit 1
  fi
  echo "gen: 服务器配置未认证或非法（server/port/token），不生成代理" >&2
  write_gen_status unauthenticated "服务器配置未认证或非法，不生成代理"
  exit 1
fi

cat > "$TMP" <<EOF2
serverAddr = "$(toml_escape "$SERVER")"
serverPort = $SPORT
loginFailExit = false
auth.method = "token"
auth.token = "$(toml_escape "$TOKEN")"
EOF2
[ -s "$TMP" ] || { echo "gen: 配置写入失败" >&2; write_gen_status error "配置写入失败"; exit 1; }

ADB_R=15555; AGH_R=41227; PROXY_R=17890; MIHOMO_R=19090
if [ -f /data/adb/muse-defports.conf ]; then
  while read -r k v extra; do
    case "$k" in ''|'#'*) continue;; esac
    p=$(valid_port "$v")
    if [ -z "$p" ]; then
      add_conflict "默认端口配置 $k=$v 不合法，已保留内置默认"
      continue
    fi
    case "$k" in
      adb) ADB_R=$p;; adguard) AGH_R=$p;; proxy) PROXY_R=$p;; mihomo) MIHOMO_R=$p;;
      *) add_conflict "默认端口配置里不认识的项 $k，已忽略";;
    esac
  done < /data/adb/muse-defports.conf
fi

SW_ADB=0; SW_AGH=0; SW_PROXY=0; SW_MIHOMO=0; SW_RD=0; SW_SSH=0; SW_FILES=0
SWITCH_SOURCE=default_adb_only
if [ -f /data/adb/muse-switch.conf ] && [ -s /data/adb/muse-switch.conf ]; then
  _valid=0
  while read -r k v extra; do
    case "$k" in ''|'#'*) continue;; esac
    case "$v" in 0|1) ;; *)
      add_conflict "开关配置 $k=$v 不合法（只认 0/1），该项按关处理"
      continue;;
    esac
    case "$k" in
      adb) SW_ADB=$v; _valid=1;; adguard) SW_AGH=$v; _valid=1;;
      proxy) SW_PROXY=$v; _valid=1;; mihomo) SW_MIHOMO=$v; _valid=1;;
      rustdesk) SW_RD=$v; _valid=1;; ssh) SW_SSH=$v; _valid=1;;
      files) SW_FILES=$v; _valid=1;;
      *) add_conflict "开关配置里不认识的项 $k，已忽略";;
    esac
  done < /data/adb/muse-switch.conf
  [ "$_valid" = 1 ] && SWITCH_SOURCE=explicit
fi
if [ "$SWITCH_SOURCE" = default_adb_only ]; then
  SW_ADB=1
  echo "gen: 开关配置缺失/为空，不默认全开，只转发 adb（在界面保存开关后按保存的来）" >&2
fi

USED_NAME=""; USED_LOCAL=""; USED_REMOTE=""
emit() { # $1=name $2=localPort $3=remotePort $4=来源说明
  case "$1" in ''|*[!A-Za-z0-9._-]*)
    add_conflict "$4 名称「$1」不合法，未转发"; return 1;; esac
  lp=$(valid_port "$2")
  if [ -z "$lp" ]; then
    add_conflict "$4（$1）手机端口「$2」不合法，未转发"; return 1
  fi
  rp=$(valid_port "$3")
  if [ -z "$rp" ]; then
    add_conflict "$4（$1）服务器端口「$3」不合法，未转发"; return 1
  fi
  if [ "$rp" = "$SPORT" ]; then
    add_conflict "$4（$1）服务器端口 $rp 是隧道服务本身的端口，不能占用，未转发"
    return 1
  fi
  case " $USED_NAME " in *" $1 "*)
    add_conflict "$4 名称「$1」和已转发的重名，未转发"; return 1;; esac
  case " $USED_LOCAL " in *" $lp "*)
    add_conflict "$4（$1）手机端口 $lp 已有其他转发，未转发"; return 1;; esac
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
      add_conflict "$_src「$name $lport $rport $extra」格式不对（应为 名称 手机端口 服务器端口），未转发"
      continue
    fi
    emit "$name" "$lport" "$rport" "$_src"
  done < "$conf"
done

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

if [ "$CONFLICT_N" -gt 0 ]; then
  echo "gen: 已生成 $PROXY_N 个转发，$CONFLICT_N 项冲突/非法未转发（见上）" >&2
  write_gen_status conflict "已生成 $PROXY_N 个转发，$CONFLICT_N 项冲突未转发"
  exit 2
fi
write_gen_status ok "已生成 $PROXY_N 个转发"
exit 0
