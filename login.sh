#!/system/bin/sh
# SSH 登录验证：参数为 base64(IP SSH端口 用户)，第 4 参数不放密码（见下）。
dec(){ echo "$1" | base64 -d 2>/dev/null; }
IP=$(dec "$1"); PORT=$(dec "$2"); USER=$(dec "$3")
[ -z "$PORT" ] && PORT=22; [ -z "$USER" ] && USER=root
LOG=/data/adb/muse-login.log
STATUS=/data/adb/muse-login.status
# 后台任务锁：界面超时重试时不并发跑两个登录互相覆盖状态/日志。
# 抢不到锁的实例不碰 STATUS/LOG，直接报 LOGIN_RUNNING，界面继续等待先跑的该；
# 锁进程已死或超过最长时限（登录硬超时 25 秒，60 秒尚未结束算残留）才抢占。
LOCK=/data/adb/.muse-login.lock; LOCK_MAX_AGE=60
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
# 密码传递（不进进程参数，base64 也不行，ps 可查看）：界面把密码原文写进 600 文件
# /data/adb/.muse-ssh-pass（或环境变量 MUSE_PASS_FILE 指定路径，或第 4 参数直接给
# 该文件路径/@路径/stdin），第 4 参数传空字符串。脚本读完立即删除文件，之后密码只进
# sshpass -e 的环境变量。也认环境变量 MUSE_SSH_PASS / MUSE_PASS_B64（读后 unset）。
PASS=""; PASS_SRC=""
_pass_file=${MUSE_PASS_FILE:-/data/adb/.muse-ssh-pass}
case "$4" in
  ''|-) ;;
  stdin) PASS_SRC=stdin ;;
  @/data/adb/*) _pass_file=${4#@}; PASS_SRC=file ;;
  /data/adb/*) case "$4" in *..*) PASS_SRC=bad ;; *) _pass_file=$4; PASS_SRC=file ;; esac ;;
  *) PASS_SRC=argv ;;
esac
drop_pass_file(){ [ "$PASS_SRC" = stdin ] || rm -f "$_pass_file" 2>/dev/null; unset MUSE_SSH_PASS MUSE_PASS_B64; }
read_pass(){
  if [ -n "${MUSE_SSH_PASS-}" ]; then PASS=$MUSE_SSH_PASS; unset MUSE_SSH_PASS MUSE_PASS_B64; return; fi
  if [ -n "${MUSE_PASS_B64-}" ]; then PASS=$(dec "$MUSE_PASS_B64"); unset MUSE_PASS_B64; return; fi
  if [ "$PASS_SRC" = stdin ]; then IFS= read -r PASS || true; return; fi
  if [ -f "$_pass_file" ]; then
    PASS=$(cat "$_pass_file" 2>/dev/null); rm -f "$_pass_file"
    case "$PASS" in b64:*) PASS=$(dec "${PASS#b64:}") ;; esac
  fi
}
if ! acquire_lock; then drop_pass_file; echo LOGIN_RUNNING; exit 0; fi
read_pass
echo RUNNING > $STATUS
finish(){ echo "$1" > $STATUS; echo "$1"; release_lock; exit 0; }
: > $LOG; chmod 600 $LOG 2>/dev/null
if [ "$PASS_SRC" = argv ]; then echo "密码不得再经参数传递（进程参数中可查看），已拒绝；界面须将密码写入 600 文件 /data/adb/.muse-ssh-pass 后再启动" >> $LOG; finish LOGIN_FAIL; fi
if [ -z "$PASS" ]; then echo "未收到密码（密码文件不存在或为空），已拒绝；界面须先将密码写入 600 文件 /data/adb/.muse-ssh-pass" >> $LOG; finish LOGIN_FAIL; fi
# 地址/用户名校验：防 ssh 参数注入（以 - 开头将被当选项，如 -oProxyCommand）
# 地址仅接受 IPv4 / IPv6 / 域名，用户名仅接受字母数字 _ . - 且不以 -/. 开头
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
valid_user() {
  [ ${#1} -ge 1 ] && [ ${#1} -le 64 ] || return 1
  case "$1" in [A-Za-z_]*[!A-Za-z0-9_.-]*|[!A-Za-z_]*) return 1 ;; *) return 0 ;; esac
}

# 先校验再写日志：非法输入不进日志（防日志注入假行），也不拼进 ssh 命令
if ! valid_host "$IP"; then echo "服务器地址无效（仅接受 IP 或域名，不得包含空格/特殊符号），已拒绝" >> $LOG; finish LOGIN_FAIL; fi
if ! valid_user "$USER"; then echo "用户名无效（仅接受字母数字和 _ . -，不得以 - 开头），已拒绝" >> $LOG; finish LOGIN_FAIL; fi
case "$PORT" in ''|*[!0-9]*) echo "SSH 端口无效（须为 1-65535 的数字），已拒绝" >> $LOG; finish LOGIN_FAIL ;; esac
while case "$PORT" in 0?*) true ;; *) false ;; esac; do PORT=${PORT#0}; done
if [ ${#PORT} -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then echo "SSH 端口无效（须为 1-65535 的数字），已拒绝" >> $LOG; finish LOGIN_FAIL; fi
echo "$(date '+%F %T') SSH 登录验证 $USER@$IP:$PORT" >> $LOG
MODDIR=/data/adb/modules/muse-phone
. $MODDIR/sshfind.sh
if [ -z "$SSH" ] || [ -z "$SSHPASS" ]; then
  if [ -n "$SSH_BROKEN" ] || [ -n "$SSHPASS_BROKEN" ]; then
    echo "SSH 环境损坏：${SSH_BROKEN:-$SSHPASS_BROKEN} 无法运行（缺库？），请在模块第 1 步重新下载并安装" >> $LOG
  else
    echo "SSH 环境未安装（ssh=$SSH sshpass=$SSHPASS），请在模块第 1 步下载并安装" >> $LOG
  fi
  finish LOGIN_FAIL
fi
chmod 755 $SSH $SSHPASS 2>/dev/null
# 环境自检：ssh 本身跑不启动（缺库等）不要误报密码错
if ! $SSH -V >>$LOG 2>&1; then echo "SSH 环境损坏，ssh 无法运行，请在模块第 1 步重新下载并安装，见上方日志" >> $LOG; finish LOGIN_FAIL; fi
. $MODDIR/hostkey.sh
hostkey_ensure; _hk_rc=$?
if [ "$_hk_rc" = 2 ]; then finish LOGIN_HOSTKEY_CONFIRM; fi
if [ "$_hk_rc" != 0 ]; then finish LOGIN_FAIL; fi
# 全程硬超时 25 秒：ConnectTimeout 只管建连，代理拦截卡在 banner/认证时靠它退出，不再无限转；
# 无 timeout 工具就直接跑（仍有 ConnectTimeout 保障机制建连），无法拼出「25 命令」这种无效命令
TO=$(command -v timeout 2>/dev/null)
# 密码走 sshpass -e 环境变量，不进进程参数（ps 看不到）；注意变量名冲突：
# 本脚本的 $SSHPASS 是 sshpass 路径，先存启动再把密码放入同名环境变量
_SP=$SSHPASS; SSHPASS=$PASS; export SSHPASS
if [ -n "$TO" ]; then
  OUT=$($TO 25 $_SP -e $SSH $SSH_OPTS -p "$PORT" "$USER@$IP" 'echo MUSE_LOGIN_OK; id -u' 2>>$LOG); RC=$?
else
  echo "本设备上无 timeout 工具，直接运行（无全程硬超时）" >> $LOG
  OUT=$($_SP -e $SSH $SSH_OPTS -p "$PORT" "$USER@$IP" 'echo MUSE_LOGIN_OK; id -u' 2>>$LOG); RC=$?
fi
unset SSHPASS; SSHPASS=$_SP
echo "$OUT" >> $LOG
# 成功判定仅接受退出码 + 远程命令的整行输出，不认日志/banner 里的短语：
# 服务器 banner/MOTD 就算打印了 MUSE_LOGIN_OK，认证失败时退出码非 0，照样判失败。
if [ $RC -eq 0 ] && printf '%s\n' "$OUT" | grep -qx MUSE_LOGIN_OK && printf '%s\n' "$OUT" | grep -qE '^[0-9]+$'; then
  echo "登录成功" >> $LOG; finish LOGIN_OK
fi
# 错误分类：指纹变更 / 超时 / 禁用密码认证 / 密码不正确 / 连接丢包，互不混报
if grep -qiE 'remote host identification has changed|host key verification failed' $LOG; then
  echo "登录失败：服务器指纹变了（重装过系统，或连接被中间人拦截）。确认是自己重装后，删除设备 /data/adb/muse-known-hosts 里对应行再登录" >> $LOG; finish LOGIN_HOSTKEY
elif [ $RC -eq 124 ] || grep -qiE 'operation timed out|connection timed out' $LOG; then
  echo "登录超时：连接未能建立，通常是网络丢包或代理节点无法连通（不是密码问题）。见上方「SSH 连接方式」：经代理时确认节点可连通、服务器 IP 未被代理规则设置为 DIRECT；直连时开启飞行模式更换出口后重试" >> $LOG; finish LOGIN_TIMEOUT
fi
_authline=$(grep -i 'authentications that can continue' $LOG | tail -n 1)
_denied=$(grep -i 'permission denied' $LOG | tail -n 1)
case "$_authline $_denied" in
  *password*|*keyboard-interactive*) _pass_offered=1 ;;
  *) _pass_offered="" ;;
esac
case "$_denied" in *publickey*) _denied_pub=1 ;; *) _denied_pub="" ;; esac
if grep -qi 'no supported authentication methods' $LOG \
   || { [ -n "$_authline" ] && [ -z "$_pass_offered" ]; } \
   || { [ -n "$_denied_pub" ] && [ -z "$_pass_offered" ]; }; then
  echo "登录失败：服务器禁用了密码认证（仅接受密钥登录），填写正确密码也无法进入；需在服务器 sshd_config 打开 PasswordAuthentication" >> $LOG; finish LOGIN_NO_PASSAUTH
elif grep -qiE 'permission denied|authentication failed' $LOG; then
  echo "登录失败：密码不正确" >> $LOG; finish LOGIN_BADPASS
elif grep -qiE 'connection closed|connection refused|connection reset|connection dropped|broken pipe|kex_exchange|no route|network is unreachable|could not resolve|name or service not known|temporary failure in name resolution' $LOG; then
  echo "登录失败：连接被中间环节关闭/丢包，未能到达服务器（不是密码问题）" >> $LOG; finish LOGIN_CONN
else echo "登录失败 rc=$RC" >> $LOG; finish LOGIN_FAIL; fi
