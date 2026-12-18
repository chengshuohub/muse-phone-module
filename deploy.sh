#!/system/bin/sh
# 一键部署：参数为 base64(IP SSH端口 用户 '' 隧道端口)，第 4 参数不放密码（见下）。
# 密钥在服务器端生成/读取，部署成功后自动带回设备保存，不需手动填写；
# 密钥不落日志：远程输出的 MUSE_TOKEN 行只进 600 权限临时文件，用完即删
dec(){ echo "$1" | base64 -d 2>/dev/null; }
IP=$(dec "$1"); PORT=$(dec "$2"); USER=$(dec "$3"); TPORT=$(dec "$5")
[ -z "$PORT" ] && PORT=22; [ -z "$USER" ] && USER=root; [ -z "$TPORT" ] && TPORT=7000
LOG=/data/adb/muse-deploy.log
STATUS=/data/adb/muse-deploy.status
# 后台任务锁：界面超时重试时不并发跑两个部署互相覆盖状态/日志/密钥临时文件。
# 抢不到锁的实例不碰 STATUS/LOG，直接报 DEPLOY_RUNNING，界面继续等待先跑的该；
# 锁进程已死或超过最长时限（部署硬超时 150 秒，200 秒尚未结束算残留）才抢占。
LOCK=/data/adb/.muse-deploy.lock; LOCK_MAX_AGE=200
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
if ! acquire_lock; then drop_pass_file; echo DEPLOY_RUNNING; exit 0; fi
read_pass
finish(){ echo "$1" > $STATUS; echo "$1"; release_lock; exit 0; }
# 启动前清旧状态和上次残留的密钥/标记临时文件，防止读到旧结果/旧密钥
rm -f $STATUS /data/adb/.muse-token.* /data/adb/.muse-deploy-rc.* /data/adb/.muse-deploy-ok.*
echo RUNNING > $STATUS
: > $LOG; chmod 600 $LOG 2>/dev/null
if [ "$PASS_SRC" = argv ]; then echo "密码不得再经参数传递（进程参数中可查看），已拒绝部署；界面须将密码写入 600 文件 /data/adb/.muse-ssh-pass 后再启动" >> $LOG; finish DEPLOY_FAIL; fi
if [ -z "$PASS" ]; then echo "未收到密码（密码文件不存在或为空），已拒绝部署；界面须先将密码写入 600 文件 /data/adb/.muse-ssh-pass" >> $LOG; finish DEPLOY_FAIL; fi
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

# 先校验再写日志/拼命令：非法地址用户名不进日志、不进 ssh 参数
if ! valid_host "$IP"; then echo "服务器地址无效（仅接受 IP 或域名，不得包含空格/特殊符号），已拒绝部署" >> $LOG; finish DEPLOY_FAIL; fi
if ! valid_user "$USER"; then echo "用户名无效（仅接受字母数字和 _ . -，不得以 - 开头），已拒绝部署" >> $LOG; finish DEPLOY_FAIL; fi
echo "$(date '+%F %T') 开始部署 $IP 隧道端口 $TPORT" >> $LOG
prog(){ echo "PROGRESS $1% $2" >> $LOG; }
# 端口校验：必须是 1-65535 纯数字（隧道端口将拼进远程脚本，不校验等于命令注入）；
# 去掉前导零，避免远程 printf/算术把 07000 当八进制
norm_port(){
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  _p=$1
  while case "$_p" in 0?*) true ;; *) false ;; esac; do _p=${_p#0}; done
  if [ "$_p" -ge 1 ] && [ "$_p" -le 65535 ]; then echo "$_p"; else return 1; fi
}
TPORT=$(norm_port "$TPORT") || { echo "隧道端口无效（须为 1-65535 的数字），已拒绝部署" >> $LOG; finish DEPLOY_FAIL; }
PORT=$(norm_port "$PORT") || { echo "SSH 端口无效（须为 1-65535 的数字），已拒绝部署" >> $LOG; finish DEPLOY_FAIL; }
echo RUNNING > $STATUS
prog 5 准备部署
MODDIR=/data/adb/modules/muse-phone
. $MODDIR/sshfind.sh
if [ -z "$SSH" ] || [ -z "$SSHPASS" ]; then
  if [ -n "$SSH_BROKEN" ] || [ -n "$SSHPASS_BROKEN" ]; then
    echo "SSH 环境损坏：${SSH_BROKEN:-$SSHPASS_BROKEN} 无法运行（缺库？），请在模块第 1 步重新下载并安装后再部署" >> $LOG
  else
    echo "SSH 环境未安装，请在模块第 1 步下载并安装后再部署" >> $LOG
  fi
  finish DEPLOY_FAIL
fi
chmod 755 $SSH $SSHPASS 2>/dev/null
if ! $SSH -V >>$LOG 2>&1; then echo "SSH 环境损坏，ssh 无法运行，请在模块第 1 步重新下载并安装后再部署" >> $LOG; finish DEPLOY_FAIL; fi
. $MODDIR/hostkey.sh
hostkey_ensure; _hk_rc=$?
if [ "$_hk_rc" = 2 ]; then finish DEPLOY_HOSTKEY_CONFIRM; fi
if [ "$_hk_rc" != 0 ]; then finish DEPLOY_FAIL; fi
REMOTE=$(cat <<REMOTE_EOF
set -e
echo "PROGRESS 15% 连接服务器成功，检查隧道服务"
if [ "\$(id -u)" != "0" ]; then echo "PROGRESS 18% ⚠️ 当前账号不是 root（uid=\$(id -u)），写 /etc/frp 和 systemd 可能失败，建议改用 root 账号部署"; fi
mkdir -p /etc/frp 2>/dev/null || { echo "ERROR 无法创建 /etc/frp 目录：需要 root 权限，请换 root 账号重试"; exit 1; }
MARK=/etc/frp/.muse-phone-managed
# 读旧标记：重部署时保留最初的备份指针和程序来源，不把本模块自己的配置当原配置再备份
OLD_BAK_CFG=""; OLD_BAK_SVC=""; OLD_INSTALLED=""; OLD_BAK_SCREEN_CFG=""; OLD_BAK_SCREEN_SVC=""; OLD_USER_CREATED=""
if [ -f "\$MARK" ]; then
  OLD_BAK_CFG=\$(grep '^backup-config=' "\$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  OLD_BAK_SVC=\$(grep '^backup-service=' "\$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  OLD_INSTALLED=\$(grep '^frps-installed-by-module=' "\$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  OLD_BAK_SCREEN_CFG=\$(grep '^backup-screen-config=' "\$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  OLD_BAK_SCREEN_SVC=\$(grep '^backup-screen-service=' "\$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
  OLD_USER_CREATED=\$(grep '^service-user-created-by-module=' "\$MARK" 2>/dev/null | head -n 1 | cut -d= -f2-)
fi
# 最小权限运行账号：部署仍需 root 写系统服务，但 frps 日常运行不使用 root。
SERVICE_USER=muse-frp
SERVICE_USER_CREATED=\${OLD_USER_CREATED:-0}
if ! id "\$SERVICE_USER" >/dev/null 2>&1; then
  if command -v useradd >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "\$SERVICE_USER" 2>/dev/null || useradd --system --no-create-home --shell /sbin/nologin "\$SERVICE_USER" 2>/dev/null || true
  elif command -v adduser >/dev/null 2>&1; then
    adduser --system --no-create-home --shell /usr/sbin/nologin "\$SERVICE_USER" 2>/dev/null || true
  fi
  if id "\$SERVICE_USER" >/dev/null 2>&1; then SERVICE_USER_CREATED=1; fi
fi
if id "\$SERVICE_USER" >/dev/null 2>&1; then
  chown root:"\$SERVICE_USER" /etc/frp 2>/dev/null || true
  chmod 750 /etc/frp 2>/dev/null || true
  echo "PROGRESS 20% 隧道服务将以专用低权限账号 muse-frp 运行"
else
  echo "PROGRESS 20% ⚠️ 无法创建专用低权限账号 muse-frp，将回退原运行方式"
fi
INSTALLED_BY_MODULE=\${OLD_INSTALLED:-0}
FRPS=""
for p in "\$(command -v frps 2>/dev/null)" /usr/local/bin/frps /usr/bin/frps /opt/frp/frps /usr/local/frp/frps "\$HOME/frp/frps"; do
  if [ -n "\$p" ] && [ -x "\$p" ]; then FRPS="\$p"; break; fi
done
if [ -n "\$FRPS" ]; then
  echo "PROGRESS 35% 已检测到隧道服务：\$FRPS，跳过下载"
else
  echo "PROGRESS 35% 服务器未安装隧道服务，正在下载并安装"
  ARCH=\$(uname -m); case \$ARCH in x86_64) FA=amd64;; aarch64|arm64) FA=arm64;; armv7*) FA=arm;; *) echo UNSUPPORTED_ARCH \$ARCH; exit 1;; esac
  # GitHub 偶发 404/断流：多版本轮换重试，下载后验包完整才用
  FV=""
  for _v in 0.61.1 0.60.0 0.59.0; do
    for _try in 1 2; do
      rm -f /tmp/frp.tgz
      _url=https://github.com/fatedier/frp/releases/download/v\$_v/frp_\$_v\_linux_\$FA.tar.gz
      if curl -fsSL --retry 2 --connect-timeout 15 -o /tmp/frp.tgz "\$_url" 2>/dev/null || wget -q -T 30 -O /tmp/frp.tgz "\$_url" 2>/dev/null; then
        if tar tzf /tmp/frp.tgz >/dev/null 2>&1; then FV=\$_v; break 2; fi
      fi
      echo "PROGRESS 40% 下载 v\$_v 第\$_try 次失败，更换版本重试"
      sleep 2
    done
  done
  if [ -z "\$FV" ]; then echo "ERROR 隧道服务下载失败（GitHub 无法连接或返回错误），稍后重试部署"; exit 1; fi
  _xd=\$(mktemp -d /tmp/frp.XXXXXX)
  tar xzf /tmp/frp.tgz -C "\$_xd" || { echo "ERROR 解压失败"; exit 1; }
  _src=\$(find "\$_xd" -type f -name frps | head -n 1)
  if [ -z "\$_src" ]; then echo "ERROR 解压后未找到 frps"; exit 1; fi
  cp "\$_src" /usr/local/bin/frps || { echo "ERROR 无法将 frps 安装至 /usr/local/bin（需要 root 权限）"; exit 1; }
  chmod +x /usr/local/bin/frps
  rm -rf "\$_xd" /tmp/frp.tgz
  FRPS=/usr/local/bin/frps
  INSTALLED_BY_MODULE=1
fi
echo "PROGRESS 60% 写配置，生成密钥"
TOKEN=\$(grep -o 'auth.token *= *"[^"]*"' /etc/frp/frps.toml 2>/dev/null | cut -d'"' -f2)
if [ -z "\$TOKEN" ]; then TOKEN=\$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'); fi
# 备份已有配置/服务：仅在首次接管（无本模块标记）时备份，备份失败就中止、绝不覆盖；
# 已有标记说明现在的是本模块配置，重部署直接覆盖，原始备份指针保留在标记里，
# 卸载时按标记恢复原配置/原服务，只删本模块的内容。
BAK_CFG=\$OLD_BAK_CFG; BAK_SVC=\$OLD_BAK_SVC
TS=\$(date +%Y%m%d%H%M%S)
if [ ! -f "\$MARK" ]; then
  if [ -f /etc/frp/frps.toml ]; then
    BAK_CFG=/etc/frp/frps.toml.bak.\$TS
    cp /etc/frp/frps.toml "\$BAK_CFG" || { echo "ERROR 备份原 frps 配置失败，已中止部署（未覆盖原配置）"; exit 1; }
    if id "\$SERVICE_USER" >/dev/null 2>&1; then chown root:"\$SERVICE_USER" "\$BAK_CFG" 2>/dev/null || true; chmod 640 "\$BAK_CFG" 2>/dev/null || true; else chmod 600 "\$BAK_CFG" 2>/dev/null || true; fi
    echo "PROGRESS 65% 已备份原 frps 配置到 \$BAK_CFG（卸载时恢复）"
  fi
  if [ -f /etc/systemd/system/frps.service ]; then
    BAK_SVC=/etc/systemd/system/frps.service.bak.\$TS
    cp /etc/systemd/system/frps.service "\$BAK_SVC" || { echo "ERROR 备份原 frps 服务文件失败，已中止部署（未覆盖）"; exit 1; }
    echo "PROGRESS 65% 已备份原 frps 服务文件到 \$BAK_SVC（卸载时恢复）"
  fi
fi
BAK_SCREEN_CFG=\$OLD_BAK_SCREEN_CFG; BAK_SCREEN_SVC=\$OLD_BAK_SCREEN_SVC
# 稳定性：心跳超时 30 秒（默认 90，半死连接拖太久）、复用通道心跳 10 秒保 NAT、
# 预建工作连接上限 10（配合设备端 poolCount）。旧服务器重部署一次才生效。
printf 'bindPort=%s\nproxyBindAddr="127.0.0.1"\nauth.method="token"\nauth.token="%s"\ntransport.heartbeatTimeout=30\ntransport.tcpMuxKeepaliveInterval=10\ntransport.maxPoolCount=10\n' $TPORT "\$TOKEN" > /etc/frp/frps.toml
if id "\$SERVICE_USER" >/dev/null 2>&1; then chown root:"\$SERVICE_USER" /etc/frp/frps.toml 2>/dev/null || true; chmod 640 /etc/frp/frps.toml 2>/dev/null || true; else chmod 600 /etc/frp/frps.toml 2>/dev/null || true; fi
echo "PROGRESS 80% 启动隧道服务"
# 有 systemctl 命令不等于 systemd 在运行（容器/WSL/其它 init 都有假 systemctl）：
# 以 /run/systemd/system 存在为准。systemd 路径任何一步失败都回退 nohup，不直接判失败。
MODE=""
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  _user_lines=""
  if id "\$SERVICE_USER" >/dev/null 2>&1; then _user_lines="User=\$SERVICE_USER\nGroup=\$SERVICE_USER\n"; fi
  if mkdir -p /etc/systemd/system 2>/dev/null && printf '[Unit]\nDescription=frp\nAfter=network.target\n[Service]\n%bExecStart=%s -c /etc/frp/frps.toml\nRestart=always\nNoNewPrivileges=true\nPrivateTmp=true\nProtectHome=true\nProtectSystem=strict\nReadWritePaths=/etc/frp\nAmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE\nLockPersonality=true\nRestrictSUIDSGID=true\n[Install]\nWantedBy=multi-user.target\n' "\$_user_lines" "\$FRPS" > /etc/systemd/system/frps.service 2>/dev/null; then
    systemctl daemon-reload 2>/dev/null || true
    systemctl enable frps >/dev/null 2>&1 || true
    if systemctl restart frps 2>/dev/null; then
      sleep 1
      if [ "\$(systemctl is-active frps 2>/dev/null)" = "active" ]; then MODE=systemd; fi
    fi
  fi
  if [ -z "\$MODE" ]; then echo "PROGRESS 82% systemd 启动未成功，回退后台进程方式启动"; fi
fi
if [ -z "\$MODE" ]; then
  # 回退前先让 systemd 请勿再拉起它，避免和 nohup 进程抢端口
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then systemctl stop frps 2>/dev/null || true; fi
  # pkill 未进程时退出码非 0，set -e 下必须 || true，否则非 systemd 首次部署必失败
  pkill -x frps 2>/dev/null || true
  sleep 1
  if pgrep -x frps >/dev/null 2>&1; then pkill -9 -x frps 2>/dev/null || true; sleep 1; fi
  touch /var/log/frps.log 2>/dev/null || true
  if id "\$SERVICE_USER" >/dev/null 2>&1; then chown "\$SERVICE_USER":"\$SERVICE_USER" /var/log/frps.log 2>/dev/null || true; chmod 640 /var/log/frps.log 2>/dev/null || true; fi
  if id "\$SERVICE_USER" >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1; then
    nohup runuser -u "\$SERVICE_USER" -- "\$FRPS" -c /etc/frp/frps.toml >/var/log/frps.log 2>&1 &
  elif id "\$SERVICE_USER" >/dev/null 2>&1 && command -v su >/dev/null 2>&1; then
    nohup su -s /bin/sh "\$SERVICE_USER" -c "\$FRPS -c /etc/frp/frps.toml" >/var/log/frps.log 2>&1 &
  else
    nohup "\$FRPS" -c /etc/frp/frps.toml >/var/log/frps.log 2>&1 &
  fi
  sleep 1
  if pgrep -x frps >/dev/null 2>&1; then MODE=nohup; else echo "ERROR frps 进程未能启动，看服务器上 /var/log/frps.log"; exit 1; fi
fi
# 已删除旧版独立画面入口：一键部署不再安装独立画面入口。
# 如旧版曾部署该入口，仅清理本模块托管的服务与配置；部署前已有配置与服务按备份恢复。
stop_legacy_screen_frps() {
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl stop muse-screen-frps 2>/dev/null || true
    systemctl disable muse-screen-frps >/dev/null 2>&1 || true
  fi
  for _p in \$(pgrep -x frps 2>/dev/null); do
    if tr '\\0' ' ' < "/proc/\$_p/cmdline" 2>/dev/null | grep -q 'frps-screen.toml'; then kill "\$_p" 2>/dev/null || true; fi
  done
  sleep 1
  for _p in \$(pgrep -x frps 2>/dev/null); do
    if tr '\\0' ' ' < "/proc/\$_p/cmdline" 2>/dev/null | grep -q 'frps-screen.toml'; then kill -9 "\$_p" 2>/dev/null || true; fi
  done
}
legacy_screen_frps_running() {
  for _p in \$(pgrep -x frps 2>/dev/null); do
    if tr '\\0' ' ' < "/proc/\$_p/cmdline" 2>/dev/null | grep -q 'frps-screen.toml'; then return 0; fi
  done
  return 1
}
RESTORED_SCREEN_CFG=""; RESTORED_SCREEN_SVC=""
cleanup_legacy_screen_gateway() {
  _managed=0
  if [ -f "\$MARK" ] && grep -Eq '^(screen-gateway=1|screen-service-mode=(systemd|nohup)|backup-screen-(config|service)=.+)' "\$MARK" 2>/dev/null; then _managed=1; fi
  if [ -f /etc/systemd/system/muse-screen-frps.service ] && grep -q 'frps-screen.toml' /etc/systemd/system/muse-screen-frps.service 2>/dev/null; then _managed=1; fi
  if [ -f /etc/frp/frps-screen.toml ] && grep -q 'allowPorts.*18770' /etc/frp/frps-screen.toml 2>/dev/null; then _managed=1; fi
  [ "\$_managed" = 1 ] || return 0
  echo "PROGRESS 88% 清理旧版跨设备画面入口"
  stop_legacy_screen_frps
  if [ -n "\$BAK_SCREEN_SVC" ] && [ -f "\$BAK_SCREEN_SVC" ]; then
    mv "\$BAK_SCREEN_SVC" /etc/systemd/system/muse-screen-frps.service && RESTORED_SCREEN_SVC=1 || return 1
  elif [ -f /etc/systemd/system/muse-screen-frps.service ] && grep -q 'frps-screen.toml' /etc/systemd/system/muse-screen-frps.service 2>/dev/null; then
    rm -f /etc/systemd/system/muse-screen-frps.service || return 1
  fi
  if [ -n "\$BAK_SCREEN_CFG" ] && [ -f "\$BAK_SCREEN_CFG" ]; then
    mv "\$BAK_SCREEN_CFG" /etc/frp/frps-screen.toml && RESTORED_SCREEN_CFG=1 || return 1
  elif [ -f /etc/frp/frps-screen.toml ] && grep -q 'allowPorts.*18770' /etc/frp/frps-screen.toml 2>/dev/null; then
    rm -f /etc/frp/frps-screen.toml || return 1
  fi
  rm -f /var/log/muse-screen-frps.log
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed muse-screen-frps 2>/dev/null || true
    if [ -n "\$RESTORED_SCREEN_SVC" ]; then
      systemctl enable muse-screen-frps >/dev/null 2>&1 || true
      systemctl restart muse-screen-frps 2>/dev/null || echo "PROGRESS 89% ⚠️ 部署前原画面入口服务已恢复，但未能启动，请在服务器上手动检查"
    fi
  fi
  if [ -z "\$RESTORED_SCREEN_CFG" ] && [ -f /etc/frp/frps-screen.toml ] && grep -q 'allowPorts.*18770' /etc/frp/frps-screen.toml 2>/dev/null; then return 1; fi
  if [ -z "\$RESTORED_SCREEN_SVC" ] && legacy_screen_frps_running; then return 1; fi
  echo "PROGRESS 89% 旧版跨设备画面入口已清理"
  return 0
}
if ! cleanup_legacy_screen_gateway; then
  echo "ERROR 旧版跨设备画面入口清理失败，部署已中止；请在服务器上检查 muse-screen-frps 服务与 /etc/frp/frps-screen.toml"
  exit 1
fi
[ -n "\$BAK_SCREEN_CFG" ] && [ -f "\$BAK_SCREEN_CFG" ] || BAK_SCREEN_CFG=""
[ -n "\$BAK_SCREEN_SVC" ] && [ -f "\$BAK_SCREEN_SVC" ] || BAK_SCREEN_SVC=""
# 写本模块标记：卸载仅接受该标记，只删/恢复标记里记录的内容，不动他人装的 frps
printf 'managed-by=muse-phone\nfrps-path=%s\nfrps-installed-by-module=%s\nbackup-config=%s\nbackup-service=%s\nservice-mode=%s\nbackup-screen-config=%s\nbackup-screen-service=%s\nlegacy-screen-config-restored=%s\nlegacy-screen-service-restored=%s\nservice-user=%s\nservice-user-created-by-module=%s\n' "\$FRPS" "\$INSTALLED_BY_MODULE" "\$BAK_CFG" "\$BAK_SVC" "\$MODE" "\$BAK_SCREEN_CFG" "\$BAK_SCREEN_SVC" "\$RESTORED_SCREEN_CFG" "\$RESTORED_SCREEN_SVC" "\$SERVICE_USER" "\$SERVICE_USER_CREATED" > "\$MARK"
if id "\$SERVICE_USER" >/dev/null 2>&1; then chown root:"\$SERVICE_USER" "\$MARK" 2>/dev/null || true; chmod 640 "\$MARK" 2>/dev/null || true; else chmod 600 "\$MARK" 2>/dev/null || true; fi
chmod 600 "\$MARK" 2>/dev/null || true
echo "PROGRESS 90% 检查服务状态"
# 报成功前远程自验：进程在、配置端口对；验不过退出码非 0，设备端仅接受退出码+终态
pgrep -x frps >/dev/null 2>&1 || { echo "ERROR frps 进程不在，部署未成功"; exit 1; }
grep -qx 'bindPort=$TPORT' /etc/frp/frps.toml || { echo "ERROR frps 配置端口不正确，部署未成功"; exit 1; }
grep -qx 'proxyBindAddr="127.0.0.1"' /etc/frp/frps.toml || { echo "ERROR 主隧道转发未限定服务器本地地址，部署未成功"; exit 1; }
echo MUSE_TOKEN=\$TOKEN
echo MUSE_DEPLOY_OK
exit 0
REMOTE_EOF
)
# 全程硬超时 150 秒；无 timeout 工具就直接跑，无法拼出「150 命令」这种无效命令
TO=$(command -v timeout 2>/dev/null)
if [ -n "$TO" ]; then _run="$TO 150"; else _run=""; echo "本设备上无 timeout 工具，直接运行（无全程硬超时）" >> $LOG; fi
prog 10 连接服务器
# 远程输出逐行过滤：MUSE_TOKEN 行只进 600 临时文件、绝不写 LOG，其余行照常进日志保进度
TOKENFILE=/data/adb/.muse-token.$$
RCFILE=/data/adb/.muse-deploy-rc.$$
OKFILE=/data/adb/.muse-deploy-ok.$$
: > $TOKENFILE; chmod 600 $TOKENFILE; rm -f $OKFILE
# 密码走 sshpass -e 环境变量，不进进程参数；$SSHPASS 原是 sshpass 路径，先存再换
_SP=$SSHPASS; SSHPASS=$PASS; export SSHPASS
{ $_run $_SP -e $SSH $SSH_OPTS -p "$PORT" "$USER@$IP" "$REMOTE" 2>&1; echo $? > $RCFILE; } | while IFS= read -r _line; do
  case "$_line" in
    MUSE_TOKEN=*) echo "${_line#MUSE_TOKEN=}" > $TOKENFILE ;;
    MUSE_DEPLOY_OK) echo ok > $OKFILE ;;
    *) echo "$_line" >> $LOG ;;
  esac
done
unset SSHPASS; SSHPASS=$_SP
RC=$(cat $RCFILE 2>/dev/null); TOKEN=$(cat $TOKENFILE 2>/dev/null)
DEPLOY_MARKER=""; [ -s "$OKFILE" ] && DEPLOY_MARKER=1
rm -f $TOKENFILE $RCFILE $OKFILE
[ "$RC" = "124" ] && echo "部署超时（150秒）：连接未能建立。登录已自动经本设备本地代理（见上方「SSH 连接方式」），请确认代理已开启、节点可连通，且代理规则未将服务器 IP 设置为 DIRECT；未经代理时开启飞行模式更换出口后重试" >> $LOG
# 密钥格式校验：仅接受字母数字和 . _ -，长度至少 8（服务器上已有配置中的怪密钥不带回设备）
case "$TOKEN" in ''|*[!A-Za-z0-9._-]*) TOKEN="" ;; esac
[ ${#TOKEN} -lt 8 ] && TOKEN=""
# 成功判定仅接受状态终态+退出码：远程退出码 0 + 终态标记文件 + 有效密钥，缺一不可。
# 不认日志中的 active 等短语（banner/MOTD 能伪造）；远程脚本自验进程/配置后才
# 输出终态标记并 exit 0，认证失败/中途断掉时退出码非 0，伪造短语也判失败。
if [ "$RC" = "0" ] && [ -n "$DEPLOY_MARKER" ] && [ -n "$TOKEN" ]; then
  # 写 muse-server.conf 走同目录临时文件（600）校验后原子 mv，读方看不到半成品，
  # 写失败也不 clobber 旧认证配置
  _conftmp=/data/adb/.muse-server.conf.tmp.$$
  if (umask 077; { printf 'server=%s\nport=%s\nssh_port=%s\ntoken=%s\n' "$IP" "$TPORT" "$PORT" "$TOKEN"; } > "$_conftmp") \
     && chmod 600 "$_conftmp" \
     && grep -Fqx "server=$IP" "$_conftmp" \
     && grep -Fqx "port=$TPORT" "$_conftmp" \
     && mv "$_conftmp" /data/adb/muse-server.conf \
     && chmod 600 /data/adb/muse-server.conf \
     && grep -Fqx "server=$IP" /data/adb/muse-server.conf \
     && grep -Fqx "port=$TPORT" /data/adb/muse-server.conf; then
    prog 100 部署完成
    echo "$(date '+%F %T') 部署成功，密钥已自动获取" >> $LOG; finish DEPLOY_OK
  else
    rm -f "$_conftmp"
    echo "$(date '+%F %T') 服务器部署已完成，但设备保存配置失败（写 muse-server.conf 出错），重试部署" >> $LOG; finish DEPLOY_FAIL
  fi
else
  if [ "$RC" = "0" ] && [ -n "$DEPLOY_MARKER" ] && [ -z "$TOKEN" ]; then
    echo "$(date '+%F %T') 部署失败：服务器上已有密钥格式不合规（仅接受字母数字和 . _ -，至少 8 位），未带回设备。删除服务器 /etc/frp/frps.toml 里的旧密钥行后重试" >> $LOG
  elif grep -qiE 'remote host identification has changed|host key verification failed' $LOG; then
    echo "$(date '+%F %T') 部署失败：服务器指纹变了（重装过系统，或连接被中间人拦截）。确认是自己重装后，删除设备 /data/adb/muse-known-hosts 里对应行再部署" >> $LOG
  elif grep -qiE 'permission denied|authentication failed' $LOG; then
    echo "$(date '+%F %T') 部署失败：登录被拒绝（密码不正确，或服务器禁用了密码认证），返回上一步重新登录验证" >> $LOG
  else
    echo "$(date '+%F %T') 部署失败 rc=${RC:-?} 标记=${DEPLOY_MARKER:-无}，查看日志" >> $LOG
  fi
  finish DEPLOY_FAIL
fi
