#!/system/bin/sh
# Muse 手机助手安装脚本（KernelSU / Magisk）
# ssh 工具不打包进模块：安装时先检测本地有无，
# 有就跳过；无用音量键选择是否下载并安装。
#   音量+ = 下载并安装    音量- = 跳过（30 秒无操作默认跳过）

ui_print "*******************************"
ui_print " Muse 手机助手 v1.3"
ui_print "*******************************"

# 试运行：文件在无效，-V 真能跑方视为可用（缺库/损坏返回失败，$2 为库目录可空）
try_run() {
  [ -e "$1" ] || return 1
  if [ -n "$2" ]; then LD_LIBRARY_PATH="$2" "$1" -V >/dev/null 2>&1
  else "$1" -V >/dev/null 2>&1; fi
}

# 检测本地 ssh + sshpass（Termux / 系统），不计为模块目录里旧的下载件；逐个试运行
find_local() {
  _ssh=""; _pass=""; _broken=""
  for d in /data/data/com.termux/files/usr/bin \
           /data/user/0/com.termux/files/usr/bin \
           /system/bin /system/xbin /vendor/bin /product/bin; do
    case "$d" in *com.termux*) _lib=/data/data/com.termux/files/usr/lib ;; *) _lib="" ;; esac
    if [ -z "$_ssh" ] && [ -e "$d/ssh" ]; then
      if try_run "$d/ssh" "$_lib"; then _ssh="$d/ssh"
      elif [ -z "$_broken" ]; then _broken="$d/ssh"; fi
    fi
    if [ -z "$_pass" ] && [ -e "$d/sshpass" ]; then
      if try_run "$d/sshpass" "$_lib"; then _pass="$d/sshpass"
      elif [ -z "$_broken" ]; then _broken="$d/sshpass"; fi
    fi
  done
  if [ -z "$_ssh" ]; then
    _p=$(command -v ssh 2>/dev/null)
    if [ -n "$_p" ] && try_run "$_p" ""; then _ssh="$_p"
    elif [ -n "$_p" ] && [ -z "$_broken" ]; then _broken="$_p"; fi
  fi
  if [ -z "$_pass" ]; then
    _p=$(command -v sshpass 2>/dev/null)
    if [ -n "$_p" ] && try_run "$_p" ""; then _pass="$_p"
    elif [ -n "$_p" ] && [ -z "$_broken" ]; then _broken="$_p"; fi
  fi
  [ -n "$_broken" ] && ui_print " 检测到损坏的 SSH 工具：$_broken（无法运行，缺库？），不采用它。"
  [ -n "$_ssh" ] && [ -n "$_pass" ]
}

# 音量键选择：返回 0=音量+(安装) 1=音量-(跳过/超时)
# 仅接受音量键，其它按键不计为选择、也不重置计时；30 秒无音量键默认跳过
choose_vol() {
  ui_print " "
  ui_print " 未检测到本地 SSH 工具（ssh + sshpass）"
  ui_print " 登录服务器需要它。是否现在下载并安装？"
  ui_print "   [音量+] 下载并安装"
  ui_print "   [音量-] 跳过（之后可在模块界面中装）"
  ui_print " 30 秒无操作默认跳过…"
  if ! command -v getevent >/dev/null 2>&1; then
    ui_print " 未找到 getevent，无法用音量键选择，默认跳过。"
    return 1
  fi
  _t=0; _spin=0
  if command -v timeout >/dev/null 2>&1; then
    while [ $_t -lt 30 ]; do
      _ev=$(timeout 1 getevent -lqc 1 2>/dev/null)
      case "$_ev" in
        *KEY_VOLUMEUP*DOWN*) return 0 ;;
        *KEY_VOLUMEDOWN*DOWN*) return 1 ;;
        "") _t=$((_t+1)); _spin=0 ;;  # timeout 到期才计 1 秒
        *)  # 非音量键：不计时；但事件重复发送时防空转，攒够了按 1 秒算
          _spin=$((_spin+1))
          if [ $_spin -gt 50 ]; then sleep 1; _t=$((_t+1)); _spin=0; fi ;;
      esac
    done
    return 1
  fi
  # 无 timeout：getevent 后台阻塞等事件，主循环 sleep 1 计数保障机制 30 秒
  _evf=/data/local/tmp/muse-volkey.$$
  rm -f "$_evf"
  getevent -lqc 1 >"$_evf" 2>/dev/null & _pid=$!
  _ret=1
  while :; do
    if kill -0 $_pid 2>/dev/null; then
      [ $_t -ge 30 ] && break
      sleep 1; _t=$((_t+1))
    else
      wait $_pid 2>/dev/null
      _ev=$(cat "$_evf" 2>/dev/null)
      case "$_ev" in
        *KEY_VOLUMEUP*DOWN*) _ret=0; break ;;
        *KEY_VOLUMEDOWN*DOWN*) _ret=1; break ;;
      esac
      # 非音量键/空事件：不重置计时，继续阻塞等下一个
      [ $_t -ge 30 ] && break
      _spin=$((_spin+1))
      if [ $_spin -gt 50 ]; then sleep 1; _t=$((_t+1)); _spin=0; fi  # getevent 立即退出时防空转
      getevent -lqc 1 >"$_evf" 2>/dev/null & _pid=$!
    fi
  done
  kill $_pid 2>/dev/null; wait $_pid 2>/dev/null
  rm -f "$_evf"
  return $_ret
}

# 升级保留：旧模块里下载好的 sshbin 搬过来，无需每次升级重新下载；
# 缺文件也尽量保留有的那部分，并校验拷贝结果、明确提示，不会误报完整
OLDSSH=/data/adb/modules/muse-phone/sshbin
if [ -d "$OLDSSH" ] && [ "$OLDSSH" != "$MODPATH/sshbin" ]; then
  if [ -e "$OLDSSH/ssh" ] || [ -e "$OLDSSH/sshpass" ]; then
    mkdir -p "$MODPATH/sshbin"
    if cp -r "$OLDSSH/." "$MODPATH/sshbin/" 2>/dev/null; then
      chmod -R 755 "$MODPATH/sshbin" 2>/dev/null
      if [ -e "$MODPATH/sshbin/ssh" ] && [ -e "$MODPATH/sshbin/sshpass" ]; then
        ui_print " 已保留旧版下载的 SSH 环境，无需重新下载。"
      else
        ui_print " ⚠️ 旧版 SSH 环境不完整（ssh/sshpass 缺一个），已尽量保留现有文件，缺的在下方补装。"
      fi
    else
      ui_print " ⚠️ 保留旧版 SSH 环境失败（拷贝出错），将走本地检测/重新下载。"
    fi
  else
    ui_print " 旧版模块里无可保留的 SSH 文件，将走本地检测/下载。"
  fi
fi

# 已有 sshbin 先试运行：跑不启动（缺库/损坏）不计为就绪，走本地检测/重装修复
_ready=0
if [ -e "$MODPATH/sshbin/ssh" ] && [ -e "$MODPATH/sshbin/sshpass" ]; then
  if try_run "$MODPATH/sshbin/ssh" "$MODPATH/sshbin/lib" && try_run "$MODPATH/sshbin/sshpass" "$MODPATH/sshbin/lib"; then
    _ready=1
    ui_print " SSH 环境已就绪，跳过下载。"
  else
    ui_print " ⚠️ 已有 SSH 环境损坏（试运行失败，缺库？），将重新下载修复。"
  fi
fi

if [ $_ready -eq 1 ]; then
  :
elif find_local; then
  ui_print " 已检测到本地 SSH 工具：$_ssh"
  ui_print " 跳过安装，直接使用本地工具。"
else
  # 架构守卫：下载的 ssh 是 aarch64，非 aarch64 不问音量键、直接提示跳过
  _arch=$(uname -m 2>/dev/null)
  case "$_arch" in
    aarch64|arm64) _arch_ok=1 ;;
    *) _arch_ok=0 ;;
  esac
  if [ $_arch_ok -eq 0 ]; then
    ui_print " ⚠️ 当前架构 $_arch 不支持下载并安装 SSH 环境（仅 aarch64），已跳过。"
    ui_print " 请装 Termux 并在内部装 openssh/sshpass，模块将自动使用本地工具。"
  elif choose_vol; then
    ui_print " 正在下载并安装 SSH 环境（约几 MB，需联网）…"
    # env.sh 下载到 $MODPATH/sshbin；PROGRESS 行实时打印进度条；日志每次清旧、600 权限
    : > /data/local/tmp/muse-env-install.log
    chmod 600 /data/local/tmp/muse-env-install.log 2>/dev/null
    MUSE_MODDIR="$MODPATH" sh "$MODPATH/env.sh" 2>&1 | while IFS= read -r _line; do
      echo "$_line" >> /data/local/tmp/muse-env-install.log
      case "$_line" in
        PROGRESS*) ui_print " ${_line#PROGRESS }" ;;
      esac
    done
    if [ -e "$MODPATH/sshbin/ssh" ] && [ -e "$MODPATH/sshbin/sshpass" ] \
       && try_run "$MODPATH/sshbin/ssh" "$MODPATH/sshbin/lib"; then
      ui_print " SSH 环境安装完成。"
    else
      ui_print " ⚠️ SSH 环境未能安装，日志：/data/local/tmp/muse-env-install.log"
      ui_print " 不影响模块安装，之后可在模块界面第 1 步重试。"
    fi
  else
    ui_print " 已跳过 SSH 环境安装。"
    ui_print " 之后打开模块，在第 1 步点击「下载并安装 SSH 环境」即可。"
  fi
fi

# 权限：脚本/frpc 可执行；frpc.toml 里有密钥，600 不给其他应用读
chmod 755 "$MODPATH"/*.sh "$MODPATH/frpc" "$MODPATH/sshproxy" 2>/dev/null
chmod 600 "$MODPATH/frpc.toml" "$MODPATH/frpc-screen.toml" 2>/dev/null
[ -d "$MODPATH/sshbin" ] && chmod -R 755 "$MODPATH/sshbin" 2>/dev/null
# 已保存的服务器配置中有 token，升级时顺手收紧权限（内容不动）
[ -f /data/adb/muse-server.conf ] && chmod 600 /data/adb/muse-server.conf 2>/dev/null
[ -f /data/adb/muse-gen.status ] && chmod 600 /data/adb/muse-gen.status 2>/dev/null

# 关键文件校验：缺了明确提示，不会误报安装完成整
_missing=""
for _f in service.sh gen.sh scan.sh serverinfo.sh action.sh webui.sh webui-cgi.sh screen.sh screen-cgi.sh screen.html hotupdate.sh frpc frpc.toml frpc-screen.toml; do
  [ -e "$MODPATH/$_f" ] || _missing="$_missing $_f"
done
if [ -n "$_missing" ]; then
  ui_print " ⚠️ 模块文件不完整，缺：$_missing"
  ui_print " 隧道可能无法启动，建议重新下载并安装包再装一次。"
fi

# 直接生效：管理器里刷入（正常开机状态）时，不分首次安装仍是升级，
# 都把文件落到运行目录并拉启动服务，安装完成后立刻生效，无需重启设备。
# 防火墙和 ADB 由 service.sh 按「先防火墙校验、后开 ADB」的顺序处理。
# 恢复模式刷入、文件不完整或直接启动失败时如实提示重启后生效，不会误报。
LIVE=/data/adb/modules/muse-phone
if [ "$BOOTMODE" = true ] && [ "$MODPATH" != "$LIVE" ] && [ -z "$_missing" ]; then
  if [ -f "$LIVE/disable" ]; then
    ui_print " "
    ui_print " 模块当前处于禁用状态，无擅自启动服务。"
    ui_print " 在管理器里启用后重启设备，新版按正常流程生效。"
  else
    _first=0; [ -d "$LIVE" ] || _first=1
    ui_print " "
    if [ "$_first" = 1 ]; then
      ui_print " 首次安装直接启动服务，无需重启设备…"
    else
      ui_print " 正在热更新：覆盖新版并重启服务，无需重启设备…"
    fi
    sh "$MODPATH/hotupdate.sh" apply "$MODPATH" > /data/local/tmp/muse-hotupdate-install.log 2>&1
    _hot_rc=$?
    while IFS= read -r _line; do ui_print " $_line"; done < /data/local/tmp/muse-hotupdate-install.log
    if [ "$_hot_rc" = 0 ]; then
      ui_print " ✅ 安装完成，服务已启动，无需重启设备。"
      ui_print " 直接打开模块走向导；已认证过的直接进入主界面，无需重走向导。"
      # 安装器仍将把这次安装记成「待重启生效」；新版其实已经运行中，
      # 等安装器退出后清除待生效标记，下次安装就不会被拦（版本对得上才清）。
      _vc=$(grep '^versionCode=' "$MODPATH/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2-)
      nohup sh -c "sleep 15; _lvc=\$(grep '^versionCode=' $LIVE/module.prop 2>/dev/null | head -n 1 | cut -d= -f2-); if [ \"\$_lvc\" = \"$_vc\" ]; then rm -rf /data/adb/modules_update/muse-phone; rm -f $LIVE/update; echo \"\$(date '+%F %T') 已清待重启标记（安装已直接生效）\" >> /data/adb/muse-hotupdate.log; fi" >/dev/null 2>&1 &
    elif [ "$_first" = 1 ]; then
      ui_print " ⚠️ 首次安装直接启动未成功，未误报成功。"
      ui_print " 重启设备后模块将按正常流程生效，再打开走向导。"
    else
      ui_print " ⚠️ 热更新未成功（已自动回滚旧版，服务正常运行）。"
      ui_print " 重启设备后新版将按正常流程生效。"
    fi
  fi
else
  ui_print " 安装完成，重启后打开模块。已认证过的直接进入主界面，无需重走向导。"
  ui_print " 以后升级无需重启设备：新版安装包放入 Download，打开模块在工具页点击「热更新」即可。"
fi
