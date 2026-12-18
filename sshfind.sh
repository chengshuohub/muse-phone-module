#!/system/bin/sh
# 查找可用的 ssh/sshpass：安装时下载到模块的 > Termux 本地 > 系统（模块包内不带 ssh）
# 用法: . sshfind.sh  (设置 SSH SSHPASS SSH_SRC SSH_LIB SSHPASS_LIB SSH_BROKEN SSHPASS_BROKEN)
# 试运行自愈：候选文件存在无效，必须 ssh -V / sshpass -V 真能跑才采用；
# 跑不启动的（缺库/损坏）记录至 SSH_BROKEN/SSHPASS_BROKEN 并继续找下一个，
# 调用方据此提示「环境损坏，可重新下载并安装」，env.sh 则直接重装修复。
MODDIR=${MODDIR:-/data/adb/modules/muse-phone}
SSH=""; SSHPASS=""; SSH_SRC=""; SSH_LIB=""; SSHPASS_LIB=""; SSH_BROKEN=""; SSHPASS_BROKEN=""
_sshfind_ld0=${LD_LIBRARY_PATH-}
# 库路径：Termux 的 ssh 需要 Termux 的 lib，下载并安装的需要 sshbin/lib。
# ssh 与 sshpass 可能来自不同来源（一个 Termux、一个模块下载），只带其中一个的
# lib 目录将让另一个缺库跑不启动。所以 LD_LIBRARY_PATH 取所有候选 lib 目录的并集：
# 试运行时把该候选自己的 lib 放最前（版本优先），其余候选 lib 保障机制。
_sshfind_all_libs="$MODDIR/sshbin/lib:/data/data/com.termux/files/usr/lib:/data/user/0/com.termux/files/usr/lib"
_sshfind_lib() {
  case "$1" in
    /data/user/0/com.termux*) echo /data/user/0/com.termux/files/usr/lib ;;
    *com.termux*) echo /data/data/com.termux/files/usr/lib ;;
    "$MODDIR"*) echo "$MODDIR/sshbin/lib" ;;
    *) echo "" ;;
  esac
}
# 试运行 $1（-V），$2 为该候选自己的库目录（可空，后面自动并上全部候选 lib）
_sshfind_try() {
  [ -e "$1" ] || return 1
  LD_LIBRARY_PATH="${2:+$2:}$_sshfind_all_libs${_sshfind_ld0:+:$_sshfind_ld0}" "$1" -V >/dev/null 2>&1
}
for d in "$MODDIR/sshbin" \
  /data/data/com.termux/files/usr/bin \
  /data/user/0/com.termux/files/usr/bin \
  /data/data/com.termux/files/home/../usr/bin \
  /system/bin /system/xbin /vendor/bin /product/bin \
  /data/adb/ksu/bin /data/adb/magisk; do
  [ -e "$d/ssh" ] || continue
  _lib=$(_sshfind_lib "$d")
  if _sshfind_try "$d/ssh" "$_lib"; then SSH="$d/ssh"; SSH_SRC="$d"; SSH_LIB="$_lib"; break
  elif [ -z "$SSH_BROKEN" ]; then SSH_BROKEN="$d/ssh"; fi
done
if [ -z "$SSH" ]; then
  for c in ssh /system/bin/ssh; do
    p=$(command -v $c 2>/dev/null)
    [ -n "$p" ] || continue
    if _sshfind_try "$p" ""; then SSH="$p"; SSH_SRC="PATH"; break
    elif [ -z "$SSH_BROKEN" ]; then SSH_BROKEN="$p"; fi
  done
fi
# sshpass 单独找（可能和 ssh 不在同一目录），同样试运行
for d in "$MODDIR/sshbin" /data/data/com.termux/files/usr/bin /data/user/0/com.termux/files/usr/bin /system/bin /system/xbin; do
  [ -e "$d/sshpass" ] || continue
  _lib=$(_sshfind_lib "$d")
  if _sshfind_try "$d/sshpass" "$_lib"; then SSHPASS="$d/sshpass"; SSHPASS_LIB="$_lib"; break
  elif [ -z "$SSHPASS_BROKEN" ]; then SSHPASS_BROKEN="$d/sshpass"; fi
done
if [ -z "$SSHPASS" ]; then
  p=$(command -v sshpass 2>/dev/null)
  if [ -n "$p" ]; then
    if _sshfind_try "$p" ""; then SSHPASS="$p"
    elif [ -z "$SSHPASS_BROKEN" ]; then SSHPASS_BROKEN="$p"; fi
  fi
fi
# 导出库路径并集：选中 ssh 的 lib 最前、sshpass 的 lib 次之、其余候选 lib 保障机制，
# 最后接调用方原有的。ssh/sshpass 不同来源时两边都找得到自己的库。
if [ -n "$SSH" ] || [ -n "$SSHPASS" ]; then
  export LD_LIBRARY_PATH="${SSH_LIB:+$SSH_LIB:}${SSHPASS_LIB:+$SSHPASS_LIB:}$_sshfind_all_libs${_sshfind_ld0:+:$_sshfind_ld0}"
elif [ -n "$_sshfind_ld0" ]; then
  export LD_LIBRARY_PATH="$_sshfind_ld0"
else
  unset LD_LIBRARY_PATH
fi
# Termux 的 ssh 有写死的 prefix，HOME 指向不存在目录将报错，给个可写 HOME
[ -z "$HOME" ] || [ ! -w "$HOME" ] && export HOME=/data/local/tmp
mkdir -p $HOME/.ssh 2>/dev/null &
# SSH 走本设备本地代理规避丢包影响（v1.2）：直连远服务器在移动网络下常丢包，
# SSH 握手超时（banner exchange timed out），而本地代理（如 Mihomo 7890
# 混合端口）已有稳定线路。OpenSSH 本身不会走 SOCKS/HTTP 代理，所以用
# 模块自带的小连接器 sshproxy 当 ProxyCommand。
# 选路规则：先探查连通再用，探查未连通回退直连，绝不会误报经代理：
#   1) /data/adb/muse-ssh-proxy.conf 或环境变量 MUSE_SSH_PROXY 可指定
#      「host:port」强制用某个代理，或写 off 强制直连；
#   2) 否则依次试系统/环境代理（限本机）和常见本地代理端口
#      7890 1080 8080 10809 20171 7891 8888 3128 1087 6152，
#      只试真在监听的端口，并用 --probe 实际连接一次目标服务器 SSH 端口，
#      探查连通才选它（避免把其他本地服务误当代理）；
#   3) 都探查未连通就直连，和旧版行为一致。
# 注意：如果代理规则把服务器 IP 设成了 DIRECT（如自建节点防止回环规则），
# 经代理仍是直连、照样丢包，探查连通也可能失败后回退直连；要规避丢包影响需让
# 服务器地址在代理里经节点（删除该 IP 的 DIRECT 规则）。
# 目标地址取调用方的 $IP/$PORT（login/deploy/uninstall 都有）；无目标
# （如 env.sh 只检测工具）时不探路、保持直连参数。
SSH_ROUTE="direct"; SSH_PROXY_ADDR=""
_sshproxy_env=${MUSE_SSH_PROXY-}
_sshproxy_conf=""
[ -f /data/adb/muse-ssh-proxy.conf ] && _sshproxy_conf=$(head -n 1 /data/adb/muse-ssh-proxy.conf 2>/dev/null | tr -d ' \r')
[ -n "$_sshproxy_env" ] && _sshproxy_conf=$_sshproxy_env
# 先记下环境/系统代理再清除（清除是防 ssh 误读环境，选路仅接受下方探查连通的）
_sshproxy_sys=""
for _v in "$https_proxy" "$HTTPS_PROXY" "$all_proxy" "$ALL_PROXY" "$http_proxy" "$HTTP_PROXY"; do
  case "$_v" in *127.0.0.1:*|*localhost:*) _sshproxy_sys=$_v; break ;; esac
done
if [ -z "$_sshproxy_sys" ]; then
  _sp=$(settings get global http_proxy 2>/dev/null)
  case "$_sp" in 127.0.0.1:*|localhost:*) _sshproxy_sys=$_sp ;; esac
fi
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY ftp_proxy FTP_PROXY
_sshproxy_try() {
  # $1=proxy host $2=proxy port；校验字符防 ProxyCommand 注入，探查连通才选
  case "$1" in ''|*[!A-Za-z0-9.-]*) return 1 ;; esac
  case "$2" in ''|*[!0-9]*) return 1 ;; esac
  [ "$2" -ge 1 ] && [ "$2" -le 65535 ] || return 1
  [ -x "$MODDIR/sshproxy" ] || return 1
  "$MODDIR/sshproxy" --check "$1" "$2" >/dev/null 2>&1 || return 1
  "$MODDIR/sshproxy" --probe "$1" "$2" "$IP" "${PORT:-22}" >/dev/null 2>&1 || return 1
  SSH_PROXY_ADDR="$1:$2"
  SSH_ROUTE="proxy $SSH_PROXY_ADDR"
  return 0
}
if [ -n "${IP-}" ] && [ -x "$MODDIR/sshproxy" ]; then
  chmod 755 "$MODDIR/sshproxy" 2>/dev/null
  case "$_sshproxy_conf" in
    off|OFF|direct|DIRECT) SSH_ROUTE="direct（已按设置强制直连）" ;;
    *:*)
      _ph=${_sshproxy_conf%:*}; _pp=${_sshproxy_conf##*:}
      _ph=${_ph##*://}; _ph=${_ph%%/*}
      _sshproxy_try "$_ph" "$_pp" || SSH_ROUTE="direct（指定代理 $_sshproxy_conf 探查未连通，已回退直连）"
      ;;
    *)
      _tried=""
      if [ -n "$_sshproxy_sys" ]; then
        _ph=${_sshproxy_sys##*://}; _ph=${_ph%%/*}
        _pp=${_ph##*:}; _ph=${_ph%:*}
        _tried=" $_pp"
        _sshproxy_try "$_ph" "$_pp"
      fi
      if [ -z "$SSH_PROXY_ADDR" ]; then
        for _pp in 7890 1080 8080 10809 20171 7891 8888 3128 1087 6152; do
          case "$_tried" in *" $_pp"*) continue ;; esac
          _sshproxy_try 127.0.0.1 "$_pp" && break
        done
      fi
      ;;
  esac
fi
[ -n "${LOG-}" ] && [ -n "${IP-}" ] && echo "SSH 连接方式：$SSH_ROUTE" >> "$LOG" 2>/dev/null
# 主机指纹：首次连接记录到本模块 known_hosts（600），之后每次校验；
# 指纹变了（服务器重装或中间人）ssh 直接拒绝，调用方按「指纹变更」分类报错，
# 不再 StrictHostKeyChecking=no 无条件放行。确认是自己重装后，
# 删除 /data/adb/muse-known-hosts 里对应行即可重新记录。
MUSE_KNOWN_HOSTS=/data/adb/muse-known-hosts
if [ ! -e "$MUSE_KNOWN_HOSTS" ]; then : > "$MUSE_KNOWN_HOSTS" 2>/dev/null; fi
chmod 600 "$MUSE_KNOWN_HOSTS" 2>/dev/null
# 公共 ssh 参数：指纹首次记录后校验（accept-new）、禁 GSSAPI（krb5 查找将挂）、
# 只用密码认证；ConnectTimeout 只管建连，另靠调用方的 timeout 做全程硬超时
if [ -n "$SSH_PROXY_ADDR" ]; then
  # 代理和目标地址经环境变量传给连接器：$SSH_OPTS 在调用方是不带引号
  # 展开的，ProxyCommand 的值必须是单个词、不得包含空格
  MUSE_SSH_PROXY_ADDR=$SSH_PROXY_ADDR; export MUSE_SSH_PROXY_ADDR
  MUSE_SSH_TARGET_ADDR="$IP:${PORT:-22}"; export MUSE_SSH_TARGET_ADDR
  _proxy_cmd="$MODDIR/sshproxy"
  _connect_timeout=20
else
  _proxy_cmd="none"
  _connect_timeout=10
fi
SSH_OPTS="-F /dev/null -o ProxyCommand=$_proxy_cmd -o ProxyJump=none -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$MUSE_KNOWN_HOSTS -o GlobalKnownHostsFile=/dev/null -o CheckHostIP=no -o UpdateHostKeys=no -o VerifyHostKeyDNS=no -o GSSAPIAuthentication=no -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1 -o ConnectTimeout=$_connect_timeout -o ConnectionAttempts=1 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o TCPKeepAlive=yes -o LogLevel=VERBOSE"
