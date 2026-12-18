#!/system/bin/sh
# 检测/下载 SSH 环境。check 只检测；无参数下载并安装。
# 安装模式所有出口都写 status（DONE/FAIL …），界面靠它判断结束，不会持续显示等待状态；
# check 只输出检测结果、不写 status，避免覆盖正在安装的 RUNNING。
MODDIR=${MUSE_MODDIR:-/data/adb/modules/muse-phone}
LOG=/data/adb/muse-env.log
STATUS=/data/adb/muse-env.status
. $MODDIR/sshfind.sh
set_status() { echo "$1" > $STATUS; }
report() {
  if [ -n "$SSH" ] && [ -n "$SSHPASS" ]; then
    case "$SSH" in
      *com.termux*) echo "INSTALLED_TERMUX $SSH" ;;
      "$MODDIR"*) echo "INSTALLED $SSH" ;;
      *) echo "INSTALLED_SYSTEM $SSH" ;;
    esac; return 0
  fi
  if [ -n "$SSH" ]; then echo "MISSING_SSHPASS $SSH"; return 1; fi
  if [ -n "$SSH_BROKEN" ]; then echo "BROKEN $SSH_BROKEN ssh 无法运行（缺库/损坏），重新下载并安装可修复"; return 1; fi
  echo "MISSING 查过: $MODDIR/sshbin /data/data/com.termux/files/usr/bin /data/user/0/com.termux/files/usr/bin /system/bin"; return 1
}
if [ "$1" = "check" ]; then report; exit 0; fi
# 后台任务锁：界面超时重试时不并发跑两个安装互相覆盖状态/下载目录。
# 抢不到锁的实例不碰 STATUS/LOG，直接报 RUNNING，界面继续等待先跑的该；
# 锁进程已死或超过最长时限（界面等 3 分钟，300 秒尚未结束算残留）才抢占。
LOCK=/data/adb/.muse-env.lock; LOCK_MAX_AGE=300
release_lock(){ if [ -f "$LOCK/pid" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ]; then rm -rf "$LOCK"; fi; }
acquire_lock(){
  if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; return 0; fi
  [ -d "$LOCK" ] || return 0
  _pid=$(cat "$LOCK/pid" 2>/dev/null)
  _now=$(date +%s 2>/dev/null); _mt=$(stat -c %Y "$LOCK" 2>/dev/null)
  case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
  case "$_mt" in ''|*[!0-9]*) _mt=$_now ;; esac
  _age=$((_now-_mt))
  if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && [ "$_age" -lt "$LOCK_MAX_AGE" ]; then return 1; fi
  if [ -z "$_pid" ] && [ "$_age" -lt 5 ]; then return 1; fi
  rm -rf "$LOCK"
  if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; return 0; fi
  return 1
}
trap 'release_lock; exit 1' INT TERM
env_exit(){ release_lock; exit 0; }
if ! acquire_lock; then echo "RUNNING 已有安装在进行，等待其结束（不会重复启动）"; exit 0; fi
# 启动安装前先清旧状态，防止界面读到上一次的 DONE/FAIL 误判
rm -f $STATUS
: > $LOG; chmod 600 $LOG 2>/dev/null
# 已安装完成就直接 DONE；但模块自带 ssh 缺 libncursesw.so.6（libedit 依赖）时
# ssh -V 可能照样能跑、真登录才缺库，这种不计为安装完成，继续下载修复。
if report >/dev/null; then
  case "$SSH" in
    "$MODDIR"*)
      if [ ! -e "$MODDIR/sshbin/lib/libncursesw.so.6" ]; then
        echo "检测到模块 SSH 缺 libncursesw.so.6，重新下载修复…" >> $LOG
      else set_status DONE; report; env_exit; fi ;;
    *) set_status DONE; report; env_exit ;;
  esac
fi
# 架构守卫：下载的 deb 都是 aarch64，非 aarch64 已安装也跑不了，直接提示退出
ARCH=$(uname -m 2>/dev/null)
case "$ARCH" in
  aarch64|arm64) ;;
  *)
    echo "安装失败：当前架构 $ARCH 不支持下载并安装 SSH 环境（仅 aarch64），请改用 Termux 里的 ssh" >> $LOG
    chmod 600 $LOG 2>/dev/null
    set_status "FAIL 架构 $ARCH 不支持（仅 aarch64），请改用 Termux 的 ssh"
    echo "FAIL 架构 $ARCH 不支持（仅 aarch64）"
    env_exit ;;
esac
echo "开始下载 SSH 环境…" >> $LOG; set_status RUNNING
[ -n "$SSH_BROKEN" ] && echo "检测到损坏的 ssh（$SSH_BROKEN 无法运行），重新下载修复…" >> $LOG
[ -n "$SSHPASS_BROKEN" ] && echo "检测到损坏的 sshpass（$SSHPASS_BROKEN 无法运行），重新下载修复…" >> $LOG
# 下载工具带超时：curl 连接 10 秒/单文件 60 秒/重试 1 次，wget 读超时 20 秒/试 2 次
DL=""
if command -v curl >/dev/null 2>&1; then DL="curl -fSL --connect-timeout 10 --max-time 60 --retry 1 --retry-delay 2 -o"
elif command -v wget >/dev/null 2>&1; then DL="wget -T 20 -t 2 -O"
elif [ -x /data/adb/ksu/bin/busybox ]; then DL="/data/adb/ksu/bin/busybox wget -T 20 -t 2 -O"
elif [ -x /data/adb/magisk/busybox ]; then DL="/data/adb/magisk/busybox wget -T 20 -t 2 -O"
fi
if [ -z "$DL" ]; then
  echo "安装失败：本设备上无 curl/wget 下载工具" >> $LOG
  set_status "FAIL 无下载工具（curl/wget）"
  echo "FAIL 无下载工具"; env_exit
fi
BB=""; for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox busybox; do command -v $b >/dev/null 2>&1 && { BB=$b; break; }; done
# 清旧下载目录：上次残留的 deb/解包目录无法混进这次安装
rm -rf /data/local/tmp/sshdl
if ! mkdir -p $MODDIR/sshbin/lib /data/local/tmp/sshdl 2>>$LOG; then
  echo "安装失败：无法创建 $MODDIR/sshbin/lib 或 /data/local/tmp/sshdl 目录" >> $LOG
  set_status "FAIL 建目录失败（sshbin/lib 或下载目录）"
  echo "FAIL 建目录失败"; env_exit
fi
cd /data/local/tmp/sshdl || {
  echo "安装失败：无法进入下载目录 /data/local/tmp/sshdl" >> $LOG
  set_status "FAIL 建目录失败（无法进入下载目录）"
  echo "FAIL 建目录失败"; env_exit
}
# 备用镜像：主镜像失败/文件异常自动更换为下一个
# 已删整体 404 的镜像；只留 hit + official
BASES="https://mirrors.hit.edu.cn/termux/termux-main/pool/main https://packages.termux.dev/apt/termux-main/pool/main"
# ncurses 必须带：libedit 依赖 libncursesw.so.6，缺了 ssh 真登录时跑不启动
# （包名已在 hit/official 镜像 HEAD 验证存在，包内确含 libncursesw.so.6）
FILES="o/openssh/openssh_10.6p2-1_aarch64.deb s/sshpass/sshpass_1.10-1_aarch64.deb o/openssl/openssl_1%3a4.1.1_aarch64.deb l/ldns/ldns_1.9.2-1_aarch64.deb k/krb5/krb5_1.22.4-1_aarch64.deb z/zlib/zlib_1.4_aarch64.deb liba/libandroid-support/libandroid-support_29-1_aarch64.deb libe/libedit/libedit_20260512-3.1-0_aarch64.deb libr/libresolv-wrapper/libresolv-wrapper_1.1.8_aarch64.deb liba/libandroid-glob/libandroid-glob_0.6-3_aarch64.deb n/ncurses/ncurses_6.6.20260307%2Breally6.5.20250830_aarch64.deb"
i=0; total=11; fail=""
bar() { _n=$(( $1 * 10 / total )); _b=""; _j=0; while [ $_j -lt 10 ]; do if [ $_j -lt $_n ]; then _b="${_b}█"; else _b="${_b}░"; fi; _j=$((_j+1)); done; echo "$_b"; }
progress() { _pct=$(( $1 * 100 / total )); echo "PROGRESS $1/$total ${_pct}% [$(bar $1)] $2" >> $LOG; echo "PROGRESS $1/$total ${_pct}% [$(bar $1)] $2"; }
for f in $FILES; do
  i=$((i+1)); name=$(basename $f); ok=""
  for base in $BASES; do
    rm -f "$name"
    if $DL "$name" "$base/$f" >>$LOG 2>&1; then
      sz=$(stat -c %s "$name" 2>/dev/null || echo 0)
      if [ "$sz" -ge 1000 ]; then ok=1; break; fi
      echo "镜像 $base 下载的 $name 仅有 ${sz} 字节（可能被拦截），换备用镜像…" >> $LOG
    else
      echo "镜像 $base 下载 $name 失败，换备用镜像…" >> $LOG
    fi
  done
  if [ -z "$ok" ]; then fail="下载失败 $name（网络无法连通或所有镜像都无此文件）"; break; fi
  mkdir -p ex$i && cd ex$i
  if command -v ar >/dev/null 2>&1; then ar x ../$name 2>>$LOG
  elif [ -n "$BB" ]; then $BB ar x ../$name 2>>$LOG
  else fail="本设备上无 ar 解包工具"; cd ..; break; fi
  if ! tar xf data.tar.* 2>>$LOG && ! $BB tar xf data.tar.* 2>>$LOG; then fail="解包失败 $name"; cd ..; break; fi
  cd ..
  find ex$i \( -name ssh -o -name sshpass \) -type f | while read b; do cp "$b" $MODDIR/sshbin/; done
  find ex$i -name "*.so*" -exec cp -P {} $MODDIR/sshbin/lib/ \; 2>/dev/null
  progress $i "${name%%_*}"
done
if [ -n "$fail" ]; then set_status "FAIL $fail"; echo "安装失败：$fail" >> $LOG; echo "FAIL $fail"; env_exit; fi
chmod 755 $MODDIR/sshbin/ssh $MODDIR/sshbin/sshpass 2>/dev/null
# 安装完成后试运行：sshfind 已按 -V 试运行筛选，此处再明确验一遍，缺库不会误报成功
SSH=""; SSHPASS=""; SSH_BROKEN=""; SSHPASS_BROKEN=""; . $MODDIR/sshfind.sh
# DONE 仅接受试运行退出码（+模块自带时 libncursesw.so.6 确实落盘），不认日志短语
_nc_ok=1
case "$SSH" in "$MODDIR"*) [ -e "$MODDIR/sshbin/lib/libncursesw.so.6" ] || _nc_ok="" ;; esac
if [ -n "$SSH" ] && [ -n "$SSHPASS" ] && [ -n "$_nc_ok" ] && $SSH -V >>$LOG 2>&1 && $SSHPASS -V >>$LOG 2>&1; then
  rm -rf /data/local/tmp/sshdl
  set_status DONE; echo "安装完成，ssh 试运行正常" >> $LOG; report
elif [ -z "$_nc_ok" ]; then
  set_status "FAIL 缺 libncursesw.so.6（ncurses 包未能安装），可重新下载并安装"
  echo "安装失败：ncurses 包未能安装，缺 libncursesw.so.6，可重新下载并安装" >> $LOG
  echo "FAIL 缺 libncursesw.so.6，可重新下载并安装"
elif [ -n "$SSH_BROKEN" ] || [ -n "$SSHPASS_BROKEN" ]; then
  set_status "FAIL ssh 试运行失败（缺库/损坏），可重新下载并安装"
  echo "安装失败：ssh/sshpass 安已安装但无法运行（缺库/损坏：ssh=$SSH_BROKEN sshpass=$SSHPASS_BROKEN），可重新下载并安装" >> $LOG
  echo "FAIL ssh 试运行失败（缺库/损坏），可重新下载并安装"
else
  set_status "FAIL 未找到 ssh 可执行文件"
  echo "安装失败：包下载解包了但未找到 ssh/sshpass 可执行文件" >> $LOG
  echo "FAIL 未找到 ssh 可执行文件"
fi
release_lock
