#!/system/bin/sh
# 轮换隧道密钥：参数为 base64(IP SSH端口 用户 '' 已认证地址)，密码经 600 文件传递。
# 服务器端生成新密钥、重启 frps 使旧密钥失效；新密钥只经受保护临时文件带回本设备，
# 不写入日志。服务器确认轮换成功后才更新本设备 muse-server.conf。
dec(){ echo "$1" | base64 -d 2>/dev/null; }
IP=$(dec "$1"); PORT=$(dec "$2"); USER=$(dec "$3"); EXPECTED=$(dec "$5")
[ -z "$PORT" ] && PORT=22; [ -z "$USER" ] && USER=root
LOG=/data/adb/muse-rotate.log
STATUS=/data/adb/muse-rotate.status
LOCK=/data/adb/.muse-rotate.lock; LOCK_MAX_AGE=120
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
if ! acquire_lock; then drop_pass_file; echo ROTATE_RUNNING; exit 0; fi
read_pass
finish(){ echo "$1" > $STATUS; echo "$1"; release_lock; exit 0; }
rm -f $STATUS
echo RUNNING > $STATUS
: > $LOG; chmod 600 $LOG 2>/dev/null
if [ "$PASS_SRC" = argv ]; then echo "密码不得经参数传递，已拒绝轮换" >> $LOG; finish ROTATE_FAIL; fi
if [ -z "$PASS" ]; then echo "未收到密码，已拒绝轮换" >> $LOG; finish ROTATE_FAIL; fi
valid_host() {
  [ ${#1} -ge 1 ] && [ ${#1} -le 253 ] || return 1
  case "$1" in ''|.*|*.|*..*|*[!A-Za-z0-9.:-]*) return 1 ;; esac
  case "$1" in
    *:*) case "$1" in *:::*|*[!0-9A-Fa-f:.]*|:[!:]*|*[!:]:) return 1 ;; esac ;;
    *[!0-9.]*) case "$1" in -*|*-|*.-*|*-.*) return 1 ;; esac ;;
    *)
      _ifs=$IFS; IFS=.; set -- $1; IFS=$_ifs
      [ $# -eq 4 ] || return 1
      for _o in "$@"; do
        case "$_o" in ''|*[!0-9]*) return 1 ;; esac
        [ ${#_o} -le 3 ] && [ "$_o" -le 255 ] || return 1
      done ;;
  esac
}
valid_user() {
  [ ${#1} -ge 1 ] && [ ${#1} -le 64 ] || return 1
  case "$1" in [A-Za-z_]*[!A-Za-z0-9_.-]*|[!A-Za-z_]*) return 1 ;; *) return 0 ;; esac
}
if ! valid_host "$IP"; then echo "服务器地址无效，已拒绝轮换" >> $LOG; finish ROTATE_FAIL; fi
if ! valid_user "$USER"; then echo "用户名无效，已拒绝轮换" >> $LOG; finish ROTATE_FAIL; fi
case "$PORT" in ''|*[!0-9]*) echo "SSH 端口无效，已拒绝轮换" >> $LOG; finish ROTATE_FAIL ;; esac
while case "$PORT" in 0?*) true ;; *) false ;; esac; do PORT=${PORT#0}; done
if [ ${#PORT} -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then echo "SSH 端口无效，已拒绝轮换" >> $LOG; finish ROTATE_FAIL; fi
AUTHED_HOST=$(grep '^server=' /data/adb/muse-server.conf 2>/dev/null | head -n 1 | cut -d= -f2-)
AUTHED_PORT=$(grep '^port=' /data/adb/muse-server.conf 2>/dev/null | head -n 1 | cut -d= -f2-)
if [ -z "$AUTHED_HOST" ] || [ "$AUTHED_HOST" != "$IP" ] || { [ -n "$EXPECTED" ] && [ "$EXPECTED" != "$IP" ]; }; then
  echo "轮换目标与本设备已认证服务器不一致，已拒绝" >> $LOG; finish ROTATE_FAIL
fi
case "$AUTHED_PORT" in ''|*[!0-9]*) echo "本设备隧道端口记录无效，已拒绝轮换" >> $LOG; finish ROTATE_FAIL ;; esac
echo "$(date '+%F %T') 开始轮换隧道密钥 $USER@$IP:$PORT" >> $LOG
MODDIR=/data/adb/modules/muse-phone
. $MODDIR/sshfind.sh
if [ -z "$SSH" ] || [ -z "$SSHPASS" ]; then echo "SSH 环境未安装或损坏，请先在向导第 1 步修复" >> $LOG; finish ROTATE_FAIL; fi
chmod 755 $SSH $SSHPASS 2>/dev/null
if ! $SSH -V >>$LOG 2>&1; then echo "SSH 环境损坏，ssh 无法运行" >> $LOG; finish ROTATE_FAIL; fi
. $MODDIR/hostkey.sh
hostkey_ensure; _hk_rc=$?
if [ "$_hk_rc" = 2 ]; then finish ROTATE_HOSTKEY_CONFIRM; fi
if [ "$_hk_rc" != 0 ]; then finish ROTATE_FAIL; fi
REMOTE=$(cat <<'REMOTE_EOF'
set -u
if [ "$(id -u)" != "0" ]; then echo "ERROR 当前账号不是 root，无法轮换服务器密钥"; exit 1; fi
MARK=/etc/frp/.muse-phone-managed
CFG=/etc/frp/frps.toml
[ -f "$MARK" ] || { echo "ERROR 该服务器无本模块部署标记，已拒绝轮换"; exit 3; }
[ -f "$CFG" ] || { echo "ERROR 服务器隧道配置不存在，已拒绝轮换"; exit 1; }
FRPS=$(grep '^frps-path=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
MODE=$(grep '^service-mode=' "$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
[ -n "$FRPS" ] && [ -x "$FRPS" ] || FRPS=/usr/local/bin/frps
[ -x "$FRPS" ] || { echo "ERROR 服务器隧道程序不存在"; exit 1; }
TOKEN=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
[ ${#TOKEN} -eq 64 ] || { echo "ERROR 新密钥生成失败"; exit 1; }
TS=$(date +%Y%m%d%H%M%S)
BAK=/etc/frp/frps.toml.before-rotate.$TS
cp "$CFG" "$BAK" || { echo "ERROR 备份原配置失败，未轮换"; exit 1; }
chmod 600 "$BAK" 2>/dev/null || true
TMP=$(mktemp /etc/frp/.frps.toml.XXXXXX) || { echo "ERROR 无法创建临时配置"; exit 1; }
if grep -q '^auth\.token=' "$CFG"; then
  sed "s/^auth\\.token=.*/auth.token=\"$TOKEN\"/" "$CFG" > "$TMP" || { rm -f "$TMP"; echo "ERROR 写新配置失败"; exit 1; }
else
  cat "$CFG" > "$TMP" && printf 'auth.method="token"\nauth.token="%s"\n' "$TOKEN" >> "$TMP" || { rm -f "$TMP"; echo "ERROR 写新配置失败"; exit 1; }
fi
# 最小权限：配置只允许 root 与专用运行账号 muse-frp 读取
if id muse-frp >/dev/null 2>&1; then chown root:muse-frp "$TMP" "$BAK" 2>/dev/null || true; chmod 640 "$TMP" "$BAK" 2>/dev/null || true
else chmod 600 "$TMP" "$BAK" 2>/dev/null || true; fi
# 替换前校验新配置；frps 不支持 verify 子命令时，至少核对密钥行唯一且格式完整
if "$FRPS" verify -c "$TMP" >/dev/null 2>&1; then :;
elif [ "$(grep -c '^auth\.token=' "$TMP")" = 1 ] && grep -Eq '^auth\.token="[0-9a-f]{64}"$' "$TMP"; then :;
else rm -f "$TMP"; echo "ERROR 新配置校验失败，未轮换"; exit 1; fi
mv "$TMP" "$CFG" || { rm -f "$TMP"; echo "ERROR 替换服务器配置失败"; exit 1; }
restart_frps(){
  if [ "$MODE" = systemd ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl restart frps 2>/dev/null || return 1
    sleep 1
    [ "$(systemctl is-active frps 2>/dev/null)" = active ]
    return $?
  fi
  for _p in $(pgrep -x frps 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q '/etc/frp/frps.toml'; then kill "$_p" 2>/dev/null || true; fi
  done
  sleep 1
  for _p in $(pgrep -x frps 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q '/etc/frp/frps.toml'; then kill -9 "$_p" 2>/dev/null || true; fi
  done
  touch /var/log/frps.log 2>/dev/null || true
  if id muse-frp >/dev/null 2>&1; then chown muse-frp:muse-frp /var/log/frps.log 2>/dev/null || true; chmod 640 /var/log/frps.log 2>/dev/null || true; fi
  if id muse-frp >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1; then
    nohup runuser -u muse-frp -- "$FRPS" -c "$CFG" >/var/log/frps.log 2>&1 &
  elif id muse-frp >/dev/null 2>&1 && command -v su >/dev/null 2>&1; then
    nohup su -s /bin/sh muse-frp -c "$FRPS -c $CFG" >/var/log/frps.log 2>&1 &
  else
    nohup "$FRPS" -c "$CFG" >/var/log/frps.log 2>&1 &
  fi
  sleep 1
  pgrep -x frps >/dev/null 2>&1
}
BIND_PORT=$(grep '^bindPort=' "$CFG" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r')
verify_running(){
  restart_frps || return 1
  case "$BIND_PORT" in ''|*[!0-9]*) return 0;; esac
  _i=0; while [ $_i -lt 5 ]; do
    if ss -tln 2>/dev/null | grep -Eq "[:.]$BIND_PORT[[:space:]]"; then return 0; fi
    if netstat -tln 2>/dev/null | grep -Eq "[:.]$BIND_PORT[[:space:]]"; then return 0; fi
    sleep 1; _i=$((_i+1))
  done
  return 1
}
if ! verify_running; then
  echo "ERROR 新密钥配置下隧道服务未能启动或未监听，正在恢复原配置"
  cp "$BAK" "$CFG" 2>/dev/null || true
  if verify_running; then echo "ERROR 已恢复原配置并重启隧道服务，旧密钥继续有效";
  else echo "ERROR 原配置恢复后隧道服务仍未确认启动，请登录服务器检查 frps"; fi
  exit 1
fi
# 回读服务器配置，确认生效密钥与本次生成一致（仅比较，不输出密钥）
grep -Fqx "auth.token=\"$TOKEN\"" "$CFG" || { echo "ERROR 服务器配置回读不一致，正在恢复原配置"; cp "$BAK" "$CFG" 2>/dev/null || true; verify_running >/dev/null 2>&1 || true; exit 1; }
echo "MUSE_TOKEN=$TOKEN"
echo "MUSE_ROTATE_OK"
REMOTE_EOF
)
OUT_FILE=$(mktemp /data/adb/.muse-rotate-out.XXXXXX) || finish ROTATE_FAIL
chmod 600 "$OUT_FILE" 2>/dev/null || true
TO=$(command -v timeout 2>/dev/null)
_SP=$SSHPASS; SSHPASS=$PASS; export SSHPASS
if [ -n "$TO" ]; then
  $TO 60 $_SP -e $SSH $SSH_OPTS -p "$PORT" "$USER@$IP" "$REMOTE" > "$OUT_FILE" 2>>$LOG; RC=$?
else
  $_SP -e $SSH $SSH_OPTS -p "$PORT" "$USER@$IP" "$REMOTE" > "$OUT_FILE" 2>>$LOG; RC=$?
fi
unset SSHPASS; SSHPASS=$_SP
# 日志只保留非密钥行
grep -v '^MUSE_TOKEN=' "$OUT_FILE" >> $LOG 2>/dev/null || true
TOKEN=$(grep '^MUSE_TOKEN=' "$OUT_FILE" 2>/dev/null | head -n 1 | cut -d= -f2-)
rm -f "$OUT_FILE"
if [ $RC -ne 0 ] || [ ${#TOKEN} -ne 64 ]; then
  case "$TOKEN" in *[!0-9a-f]*) TOKEN="" ;; esac
  echo "轮换失败，服务器旧密钥是否仍有效以日志为准；本设备配置未更新" >> $LOG
  finish ROTATE_FAIL
fi
CONF_TMP=$(mktemp /data/adb/.muse-server.conf.XXXXXX) || finish ROTATE_FAIL
chmod 600 "$CONF_TMP" 2>/dev/null || true
printf 'server=%s\nport=%s\ntoken=%s\n' "$AUTHED_HOST" "$AUTHED_PORT" "$TOKEN" > "$CONF_TMP" || { rm -f "$CONF_TMP"; finish ROTATE_FAIL; }
mv "$CONF_TMP" /data/adb/muse-server.conf || { rm -f "$CONF_TMP"; finish ROTATE_FAIL; }
chmod 600 /data/adb/muse-server.conf 2>/dev/null || true
_saved_token=$(grep '^token=' /data/adb/muse-server.conf 2>/dev/null | head -n 1 | cut -d= -f2-)
if [ "$_saved_token" != "$TOKEN" ]; then echo "本设备新密钥回读不一致，请勿重启隧道并重新轮换" >> $LOG; finish ROTATE_FAIL; fi
unset _saved_token
_token_tail=$(printf '%s' "$TOKEN" | tail -c 4)
echo "$(date '+%F %T') 隧道密钥已轮换，旧密钥已失效，新密钥后 4 位 $_token_tail" >> /data/adb/muse-audit.log
chmod 600 /data/adb/muse-audit.log 2>/dev/null || true
echo "轮换成功，旧密钥已失效，新密钥已保存至本设备" >> $LOG
finish ROTATE_OK
