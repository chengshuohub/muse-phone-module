#!/system/bin/sh
# 查找可用的 ssh/sshpass：安装时下载到模块的 > Termux 本地 > 系统（模块包内不带 ssh）
# 用法: . sshfind.sh  (设置 SSH SSHPASS SSH_SRC SSH_LIB SSHPASS_LIB SSH_BROKEN SSHPASS_BROKEN)
# 试运行自愈：候选文件存在不算数，必须 ssh -V / sshpass -V 真能跑才采用；
# 跑不起来的（缺库/损坏）记到 SSH_BROKEN/SSHPASS_BROKEN 并继续找下一个，
# 调用方据此提示「环境损坏，可重新下载安装」，env.sh 则直接重装修复。
MODDIR=${MODDIR:-/data/adb/modules/muse-phone}
SSH=""; SSHPASS=""; SSH_SRC=""; SSH_LIB=""; SSHPASS_LIB=""; SSH_BROKEN=""; SSHPASS_BROKEN=""
_sshfind_ld0=${LD_LIBRARY_PATH-}
# 库路径：Termux 的 ssh 需要 Termux 的 lib，下载安装的需要 sshbin/lib。
# ssh 与 sshpass 可能来自不同来源（一个 Termux、一个模块下载），只带其中一个的
# lib 目录会让另一个缺库跑不起来。所以 LD_LIBRARY_PATH 取所有候选 lib 目录的并集：
# 试运行时把该候选自己的 lib 放最前（版本优先），其余候选 lib 兜底。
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
# 导出库路径并集：选中 ssh 的 lib 最前、sshpass 的 lib 次之、其余候选 lib 兜底，
# 最后接调用方原有的。ssh/sshpass 不同来源时两边都找得到自己的库。
if [ -n "$SSH" ] || [ -n "$SSHPASS" ]; then
  export LD_LIBRARY_PATH="${SSH_LIB:+$SSH_LIB:}${SSHPASS_LIB:+$SSHPASS_LIB:}$_sshfind_all_libs${_sshfind_ld0:+:$_sshfind_ld0}"
elif [ -n "$_sshfind_ld0" ]; then
  export LD_LIBRARY_PATH="$_sshfind_ld0"
else
  unset LD_LIBRARY_PATH
fi
# Termux 的 ssh 有写死的 prefix，HOME 指向不存在目录会报错，给个可写 HOME
[ -z "$HOME" ] || [ ! -w "$HOME" ] && export HOME=/data/local/tmp
mkdir -p $HOME/.ssh 2>/dev/null &
# 直连绕代理：清掉代理环境变量，不读用户 ssh_config（里面可能有 ProxyCommand 跳板）
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY ftp_proxy FTP_PROXY
# 主机指纹：首次连接记录到本模块 known_hosts（600），之后每次校验；
# 指纹变了（服务器重装或中间人）ssh 直接拒绝，调用方按「指纹变更」分类报错，
# 不再 StrictHostKeyChecking=no 无条件放行。确认是自己重装后，
# 删掉 /data/adb/muse-known-hosts 里对应行即可重新记录。
MUSE_KNOWN_HOSTS=/data/adb/muse-known-hosts
if [ ! -e "$MUSE_KNOWN_HOSTS" ]; then : > "$MUSE_KNOWN_HOSTS" 2>/dev/null; fi
chmod 600 "$MUSE_KNOWN_HOSTS" 2>/dev/null
# 公共 ssh 参数：指纹首次记录后校验（accept-new）、禁 GSSAPI（krb5 查找会挂）、
# 只用密码认证；ConnectTimeout 只管建连，另靠调用方的 timeout 做全程硬超时
SSH_OPTS="-F /dev/null -o ProxyCommand=none -o ProxyJump=none -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$MUSE_KNOWN_HOSTS -o GlobalKnownHostsFile=/dev/null -o CheckHostIP=no -o UpdateHostKeys=no -o VerifyHostKeyDNS=no -o GSSAPIAuthentication=no -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1 -o ConnectTimeout=10 -o ConnectionAttempts=1 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o TCPKeepAlive=yes -o LogLevel=VERBOSE"
