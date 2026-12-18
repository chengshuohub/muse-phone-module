#!/system/bin/sh
# 卸载服务器端：参数为 base64(IP SSH端口 用户 '' 已认证地址)，第 4 参数不放密码（见下），
# 第 5 参数可选：界面已认证的服务器地址，传入后必须与目标地址一致才卸载。
# SSH 登录服务器：只删本模块标记记录的内容、恢复部署前备份的原配置/原服务；
# 服务器确认卸载成功后，才清本设备认证（muse-server.conf 等）并停本地隧道。
# 失败不清本设备认证，免得服务器上仍留着服务、设备却把入口信息删了。
dec(){ echo "$1" | base64 -d 2>/dev/null; }
IP=$(dec "$1"); PORT=$(dec "$2"); USER=$(dec "$3"); EXPECTED=$(dec "$5")
[ -n "${MUSE_EXPECTED_HOST-}" ] && EXPECTED=$MUSE_EXPECTED_HOST
[ -z "$PORT" ] && PORT=22; [ -z "$USER" ] && USER=root
LOG=/data/adb/muse-uninstall.log
STATUS=/data/adb/muse-uninstall.status
# 后台任务锁：界面超时重试时不并发跑两个卸载互相覆盖状态/日志。
# 抢不到锁的实例不碰 STATUS/LOG，直接报 UNINSTALL_RUNNING，界面继续等待先跑的该；
# 锁进程已死或超过最长时限（卸载硬超时 60 秒，120 秒尚未结束算残留）才抢占。
LOCK=/data/adb/.muse-uninstall.lock; LOCK_MAX_AGE=120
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
if ! acquire_lock; then drop_pass_file; echo UNINSTALL_RUNNING; exit 0; fi
read_pass
finish(){ echo "$1" > $STATUS; echo "$1"; release_lock; exit 0; }
rm -f $STATUS
# 先写 RUNNING：界面靠它区分「仍在后台运行」和「未结果」，重试时不会重复启动
echo RUNNING > $STATUS
: > $LOG; chmod 600 $LOG 2>/dev/null
if [ "$PASS_SRC" = argv ]; then echo "密码不得再经参数传递（进程参数中可查看），已拒绝，本设备认证未清除；界面须将密码写入 600 文件 /data/adb/.muse-ssh-pass 后再启动" >> $LOG; finish UNINSTALL_FAIL; fi
if [ -z "$PASS" ]; then echo "未收到密码（密码文件不存在或为空），已拒绝，本设备认证未清除；界面须先将密码写入 600 文件 /data/adb/.muse-ssh-pass" >> $LOG; finish UNINSTALL_FAIL; fi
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

if ! valid_host "$IP"; then echo "服务器地址无效（仅接受 IP 或域名），已拒绝，本设备认证未清除" >> $LOG; finish UNINSTALL_FAIL; fi
if ! valid_user "$USER"; then echo "用户名无效（仅接受字母数字和 _ . -，不得以 - 开头），已拒绝，本设备认证未清除" >> $LOG; finish UNINSTALL_FAIL; fi
echo "$(date '+%F %T') 开始卸载服务器端 $USER@$IP:$PORT" >> $LOG
# SSH 端口校验：纯数字 1-65535，去前导零
case "$PORT" in ''|*[!0-9]*) echo "SSH 端口无效，已拒绝" >> $LOG; finish UNINSTALL_FAIL ;; esac
while case "$PORT" in 0?*) true ;; *) false ;; esac; do PORT=${PORT#0}; done
if [ ${#PORT} -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then echo "SSH 端口无效，已拒绝" >> $LOG; finish UNINSTALL_FAIL; fi
# 目标校验：卸载对象必须与已认证服务器一致，防填写错误地址删除请勿的机器上的 frps。
# 界面传入的已认证地址（第 5 参数）和设备 muse-server.conf 记录的地址，
# 只要有一方存在且与目标不一致就拒绝；两方都不存在时靠服务器端本模块标记把关（见远程脚本）。
if [ -n "$EXPECTED" ] && [ "$EXPECTED" != "$IP" ]; then
  echo "卸载目标 $IP 与已认证服务器 $EXPECTED 不一致，已拒绝，本设备认证未清除" >> $LOG; finish UNINSTALL_FAIL
fi
AUTHED_HOST=$(grep '^server=' /data/adb/muse-server.conf 2>/dev/null | head -n 1 | cut -d= -f2-)
LEGACY_OK=0
if [ -n "$AUTHED_HOST" ]; then
  if [ "$AUTHED_HOST" != "$IP" ]; then
    echo "卸载目标 $IP 与本设备认证记录的服务器 $AUTHED_HOST 不一致，已拒绝，本设备认证未清除" >> $LOG; finish UNINSTALL_FAIL
  fi
  # 本设备认证记录与目标一致：证明这台是本模块部署的，旧版本未留标记时也允许按旧方式清理
  LEGACY_OK=1
fi
MODDIR=/data/adb/modules/muse-phone
. $MODDIR/sshfind.sh
if [ -z "$SSH" ] || [ -z "$SSHPASS" ]; then
  if [ -n "$SSH_BROKEN" ] || [ -n "$SSHPASS_BROKEN" ]; then
    echo "SSH 环境损坏：${SSH_BROKEN:-$SSHPASS_BROKEN} 无法运行（缺库？），请重新下载并安装 SSH 环境后再卸载" >> $LOG
  else
    echo "SSH 环境未安装，请先下载并安装 SSH 环境后再卸载" >> $LOG
  fi
  finish UNINSTALL_FAIL
fi
chmod 755 $SSH $SSHPASS 2>/dev/null
if ! $SSH -V >>$LOG 2>&1; then echo "SSH 环境损坏，ssh 无法运行，请重新下载并安装后再卸载" >> $LOG; finish UNINSTALL_FAIL; fi
. $MODDIR/hostkey.sh
hostkey_ensure; _hk_rc=$?
if [ "$_hk_rc" = 2 ]; then finish UNINSTALL_HOSTKEY_CONFIRM; fi
if [ "$_hk_rc" != 0 ]; then finish UNINSTALL_FAIL; fi
# 远程脚本固定内容，只拼本地算出的 LEGACY_OK（0/1），不拼任何用户输入，防注入；
# 只删本模块标记记录的内容并恢复部署前备份；无标记且本设备认证不一致就拒绝，不删任何内容。
REMOTE="LEGACY_OK=$LEGACY_OK
$(cat <<'REMOTE_EOF'
if [ "$(id -u)" != "0" ]; then echo "ERROR 当前账号不是 root（uid=$(id -u)），删不了服务和配置，请换 root 账号重试"; exit 1; fi
MARK=/etc/frp/.muse-phone-managed
stop_screen_frps(){
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl stop muse-screen-frps 2>/dev/null || true
    systemctl disable muse-screen-frps >/dev/null 2>&1 || true
  fi
  for _p in $(pgrep -x frps 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'frps-screen.toml'; then kill "$_p" 2>/dev/null || true; fi
  done
  sleep 1
  for _p in $(pgrep -x frps 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'frps-screen.toml'; then kill -9 "$_p" 2>/dev/null || true; fi
  done
}
screen_frps_running(){
  for _p in $(pgrep -x frps 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'frps-screen.toml'; then return 0; fi
  done
  return 1
}
stop_frps(){
  stop_screen_frps
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl stop frps 2>/dev/null || true
    systemctl disable frps >/dev/null 2>&1 || true
  fi
  pkill -x frps 2>/dev/null || true
  sleep 1
  pkill -9 -x frps 2>/dev/null || true
}
if [ -f "$MARK" ]; then
  BAK_CFG=$(grep '^backup-config=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  BAK_SVC=$(grep '^backup-service=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  INSTALLED=$(grep '^frps-installed-by-module=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  MODE=$(grep '^service-mode=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  BAK_SCREEN_CFG=$(grep '^backup-screen-config=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  BAK_SCREEN_SVC=$(grep '^backup-screen-service=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  SCREEN_MODE=$(grep '^screen-service-mode=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  RESTORED_SCREEN_CFG_MARK=$(grep '^legacy-screen-config-restored=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  RESTORED_SCREEN_SVC_MARK=$(grep '^legacy-screen-service-restored=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  SERVICE_USER_CREATED=$(grep '^service-user-created-by-module=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  echo "停止隧道服务 frps…"
  stop_frps
  RESTORED_CFG=""; RESTORED_SVC=""
  if [ -n "$BAK_SVC" ] && [ -f "$BAK_SVC" ]; then
    mv "$BAK_SVC" /etc/systemd/system/frps.service && RESTORED_SVC=1 && echo "已恢复部署前的原 frps 服务文件"
  else
    [ -n "$BAK_SVC" ] && echo "警告：标记里记录的原服务文件备份 $BAK_SVC 不存在，无法恢复"
    rm -f /etc/systemd/system/frps.service
  fi
  if [ -n "$BAK_CFG" ] && [ -f "$BAK_CFG" ]; then
    mv "$BAK_CFG" /etc/frp/frps.toml && RESTORED_CFG=1 && echo "已恢复部署前的原 frps 配置"
  else
    [ -n "$BAK_CFG" ] && echo "警告：标记里记录的原配置备份 $BAK_CFG 不存在，无法恢复"
    rm -f /etc/frp/frps.toml
  fi
  RESTORED_SCREEN_CFG=""; RESTORED_SCREEN_SVC=""
  if [ -n "$BAK_SCREEN_SVC" ] && [ -f "$BAK_SCREEN_SVC" ]; then
    mv "$BAK_SCREEN_SVC" /etc/systemd/system/muse-screen-frps.service && RESTORED_SCREEN_SVC=1 && echo "已恢复部署前的原画面入口服务文件"
  elif [ "$RESTORED_SCREEN_SVC_MARK" = "1" ]; then
    RESTORED_SCREEN_SVC=1
  else
    [ -n "$BAK_SCREEN_SVC" ] && echo "警告：标记里记录的原画面入口服务文件备份 $BAK_SCREEN_SVC 不存在，无法恢复"
    if [ -f /etc/systemd/system/muse-screen-frps.service ] && grep -q 'frps-screen.toml' /etc/systemd/system/muse-screen-frps.service 2>/dev/null; then rm -f /etc/systemd/system/muse-screen-frps.service; fi
  fi
  if [ -n "$BAK_SCREEN_CFG" ] && [ -f "$BAK_SCREEN_CFG" ]; then
    mv "$BAK_SCREEN_CFG" /etc/frp/frps-screen.toml && RESTORED_SCREEN_CFG=1 && echo "已恢复部署前的原画面入口配置"
  elif [ "$RESTORED_SCREEN_CFG_MARK" = "1" ]; then
    RESTORED_SCREEN_CFG=1
  else
    [ -n "$BAK_SCREEN_CFG" ] && echo "警告：标记里记录的原画面入口配置备份 $BAK_SCREEN_CFG 不存在，无法恢复"
    if [ -f /etc/frp/frps-screen.toml ] && grep -q 'allowPorts.*18770' /etc/frp/frps-screen.toml 2>/dev/null; then rm -f /etc/frp/frps-screen.toml; fi
  fi
  if [ "$SCREEN_MODE" = "nohup" ]; then rm -f /var/log/muse-screen-frps.log; fi
  rm -f "$MARK"
  # 程序只删本模块下载并安装的；服务器原有的 frps 程序保留
  if [ "$INSTALLED" = "1" ]; then rm -f /usr/local/bin/frps; fi
  if [ "$MODE" = "nohup" ]; then rm -f /var/log/frps.log; fi
  rmdir /etc/frp 2>/dev/null || true
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed frps 2>/dev/null || true
    systemctl reset-failed muse-screen-frps 2>/dev/null || true
    if [ -n "$RESTORED_SCREEN_SVC" ]; then
      systemctl enable muse-screen-frps >/dev/null 2>&1 || true
      systemctl restart muse-screen-frps 2>/dev/null || echo "警告：原画面入口服务文件已恢复，但未能启动，请在服务器上手动检查"
    fi
    if [ -n "$RESTORED_SVC" ]; then
      systemctl enable frps >/dev/null 2>&1 || true
      systemctl restart frps 2>/dev/null || echo "警告：原 frps 服务文件已恢复，但未能启动，请在服务器上手动检查"
    fi
  fi
  if [ "$SERVICE_USER_CREATED" = "1" ] && [ -z "$RESTORED_SVC" ] && id muse-frp >/dev/null 2>&1; then
    userdel muse-frp 2>/dev/null || deluser muse-frp 2>/dev/null || echo "警告：专用低权限账号 muse-frp 未能删除，可在服务器上手动删除"
  fi
  # 自验后才报成功：标记已删；未恢复原配置时本模块配置已删；未恢复原服务时进程已停
  if [ -e "$MARK" ]; then echo "ERROR 本模块标记未删除"; exit 1; fi
  if [ -z "$RESTORED_CFG" ] && [ -e /etc/frp/frps.toml ]; then echo "ERROR 本模块配置未完全删除"; exit 1; fi
  if [ -z "$RESTORED_SVC" ] && pgrep -x frps >/dev/null 2>&1; then echo "ERROR frps 进程仍在，未停止"; exit 1; fi
  if [ -z "$RESTORED_SCREEN_CFG" ] && [ -e /etc/frp/frps-screen.toml ]; then echo "ERROR 独立画面入口配置未完全删除"; exit 1; fi
  if [ -z "$RESTORED_SCREEN_SVC" ] && screen_frps_running; then echo "ERROR 独立画面入口进程仍在，未停止"; exit 1; fi
  echo MUSE_UNINSTALL_OK
  exit 0
fi
if [ "$LEGACY_OK" != "1" ]; then
  echo "ERROR 该服务器上无本模块部署标记（不是本模块装的，或与本设备认证记录不一致），已拒绝卸载，未删除任何内容"
  exit 3
fi
# 旧版本部署（尚未标记功能）：本设备认证记录与目标一致才走到此处，
# 只删长得像本模块写的内容，格式不一致的文件保留；frps 程序分不清谁装的，保留不删。
echo "检测到旧版本部署，停止隧道服务 frps…"
stop_frps
if [ -f /etc/systemd/system/frps.service ]; then
  if grep -q 'frps -c /etc/frp/frps.toml' /etc/systemd/system/frps.service; then
    rm -f /etc/systemd/system/frps.service
  else
    echo "frps 服务文件不是本模块格式，保留未删"
  fi
fi
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed frps 2>/dev/null || true
fi
if [ -f /etc/frp/frps.toml ]; then
  if grep -q 'proxyBindAddr' /etc/frp/frps.toml && grep -q 'auth.token' /etc/frp/frps.toml; then
    rm -f /etc/frp/frps.toml /etc/frp/frps.toml.bak.*
  else
    echo "frps 配置不是本模块格式，保留未删"
  fi
fi
if [ -f /etc/systemd/system/muse-screen-frps.service ] && grep -q 'frps-screen.toml' /etc/systemd/system/muse-screen-frps.service; then rm -f /etc/systemd/system/muse-screen-frps.service; fi
if [ -f /etc/frp/frps-screen.toml ] && grep -q 'allowPorts.*18770' /etc/frp/frps-screen.toml; then rm -f /etc/frp/frps-screen.toml; fi
rm -f /var/log/muse-screen-frps.log
rmdir /etc/frp 2>/dev/null || true
if pgrep -x frps >/dev/null 2>&1; then echo "ERROR frps 进程仍在，未停止"; exit 1; fi
echo MUSE_UNINSTALL_OK
exit 0
REMOTE_EOF
)"
# 全程硬超时 60 秒；无 timeout 工具就直接跑
TO=$(command -v timeout 2>/dev/null)
if [ -n "$TO" ]; then _run="$TO 60"; else _run=""; echo "本设备上无 timeout 工具，直接运行（无全程硬超时）" >> $LOG; fi
# 密码走 sshpass -e 环境变量，不进进程参数
_SP=$SSHPASS; SSHPASS=$PASS; export SSHPASS
OUT=$($_run $_SP -e $SSH $SSH_OPTS -p "$PORT" "$USER@$IP" "$REMOTE" 2>>$LOG); RC=$?
unset SSHPASS; SSHPASS=$_SP
echo "$OUT" >> $LOG
# 成功判定仅接受退出码 + 远程整行终态标记，不认日志/banner 里的短语
if [ $RC -eq 0 ] && printf '%s\n' "$OUT" | grep -qx MUSE_UNINSTALL_OK; then
  # 服务器已卸干净：清本设备认证、停本地隧道、清相关状态/缓存/日志
  # 先删除认证再杀 frpc：service 循环见无认证就不会再拉起；
  # 不写 tunnel.stop，免得以后重新部署时隧道被旧停止标记挡住
  _local_ok=1
  rm -f /data/adb/muse-server.conf /data/adb/muse-server-info.conf || _local_ok=0
  # frpc.toml 里仍存着服务器地址和密钥明文，必须一并清成占位配置，无法只删除认证文件
  printf 'serverAddr = "127.0.0.1"\nserverPort = 7000\nloginFailExit = false\nauth.method = "token"\nauth.token = ""\n' > "$MODDIR/frpc.toml" 2>/dev/null || _local_ok=0
  rm -f "$MODDIR/screen.sh" "$MODDIR/screen-cgi.sh" "$MODDIR/screen.html" "$MODDIR/frpc-screen.toml" || _local_ok=0
  chmod 600 "$MODDIR/frpc.toml" 2>/dev/null || _local_ok=0
  [ ! -e /data/adb/muse-server.conf ] || _local_ok=0
  grep -Fqx 'auth.token = ""' "$MODDIR/frpc.toml" 2>/dev/null || _local_ok=0
  [ ! -e "$MODDIR/frpc-screen.toml" ] || _local_ok=0
  rm -rf /data/adb/muse-screen || _local_ok=0
  rm -f /data/adb/muse-screen.status /data/adb/muse-screen-frpc.log
  rm -f /data/adb/tunnel.stop \
        /data/adb/muse-deploy.status /data/adb/muse-deploy.log /data/adb/muse-deploy.out \
        /data/adb/muse-login.status /data/adb/muse-login.log \
        /data/adb/.muse-token.* /data/adb/.muse-deploy-rc.* /data/adb/.muse-deploy-ok.*
  pkill frpc 2>/dev/null || true
  if [ $_local_ok -eq 1 ]; then
    echo "$(date '+%F %T') 服务器端已卸载，本设备认证和 frpc.toml 密钥已清除" >> $LOG
    finish UNINSTALL_OK
  else
    echo "$(date '+%F %T') 服务器端已卸载，但本设备本地认证/密钥未完全清除，再次点击一次卸载重试清除" >> $LOG
    finish UNINSTALL_FAIL
  fi
elif [ $RC -eq 3 ]; then
  echo "卸载已拒绝：目标服务器无本模块部署标记，未删除任何内容，本设备认证未清除" >> $LOG
  finish UNINSTALL_NOT_MANAGED
elif grep -qiE 'remote host identification has changed|host key verification failed' $LOG; then
  echo "卸载失败：服务器指纹变了（重装过系统，或连接被中间人拦截）。确认是自己重装后，删除设备 /data/adb/muse-known-hosts 里对应行再卸载。本设备认证未清除" >> $LOG
  finish UNINSTALL_FAIL
elif grep -qiE 'permission denied|authentication failed' $LOG; then
  echo "卸载失败：登录被拒绝（密码不正确，或服务器禁用了密码认证）。本设备认证未清除" >> $LOG
  finish UNINSTALL_FAIL
elif [ $RC -eq 124 ]; then
  echo "卸载超时（60秒）：连接未能建立。登录已自动经本设备本地代理（见上方「SSH 连接方式」），请确认代理已开启、节点可连通，且代理规则未将服务器 IP 设置为 DIRECT。本设备认证未清除" >> $LOG
  finish UNINSTALL_TIMEOUT
else
  echo "卸载失败 rc=$RC，本设备认证未清除，查看日志" >> $LOG
  finish UNINSTALL_FAIL
fi
