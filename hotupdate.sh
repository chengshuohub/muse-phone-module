#!/system/bin/sh
# 热更新：无需重启设备，安装完成后立刻生效。
#   sh hotupdate.sh apply <新版目录>   安装脚本调用：覆盖到正在运行的模块目录并重启服务
#   sh hotupdate.sh zip [zip路径]      界面调用：从 Download 找最新版 zip（或指定路径）热更新
#   sh hotupdate.sh check              界面调用：报当前版本 + Download 中最新的安装包
# 原理：模块无挂载系统文件，真正运行的仅有 service.sh 守护进程和界面网页。
# 把新文件覆盖到 /data/adb/modules/muse-phone，再重启守护进程，即为新版运行中，
# 不需要等开机挂载。认证、端口开关等配置在 /data/adb 下，不受影响；
# frpc.toml（隧道密钥）和 sshbin（下载好的 SSH 环境）保留旧的，不覆盖。
LIVE=/data/adb/modules/muse-phone
LOCKDIR=/data/adb/muse-phone-service.lock
STATUS=/data/adb/muse-hotupdate.status
LOG=/data/adb/muse-hotupdate.log

log_h() { echo "$(date '+%F %T') $1" >> "$LOG"; echo "$1"; }
set_status() { # $1=进度% $2=说明
  { echo "progress=$1"; echo "detail=$2"; echo "updated=$(date +%s 2>/dev/null)"; } > "$STATUS.tmp" 2>/dev/null \
    && mv "$STATUS.tmp" "$STATUS" 2>/dev/null
}
prop_val() { grep "^$2=" "$1/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2-; }

find_unzip() {
  if command -v unzip >/dev/null 2>&1; then echo unzip; return 0; fi
  for _bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$_bb" ] && "$_bb" unzip -h >/dev/null 2>&1; then echo "$_bb unzip"; return 0; fi
  done
  return 1
}

newest_zip() {
  ls -t /sdcard/Download/muse-phone-generic-v*.zip 2>/dev/null | head -n 1
}

stop_service() {
  _g=$(cat "$LOCKDIR/pid" 2>/dev/null)
  _s=$(cat "$LOCKDIR/supervisor" 2>/dev/null)
  case "$_g" in ''|*[!0-9]*) ;; *) kill "$_g" 2>/dev/null;; esac
  _i=0
  while [ $_i -lt 6 ]; do
    _alive=0
    case "$_g" in ''|*[!0-9]*) ;; *) kill -0 "$_g" 2>/dev/null && _alive=1;; esac
    case "$_s" in ''|*[!0-9]*) ;; *) kill -0 "$_s" 2>/dev/null && _alive=1;; esac
    [ "$_alive" = 0 ] && break
    sleep 1; _i=$((_i+1))
  done
  # 尚未退干净就逐个停：supervisor、frpc，最后清陈旧锁
  case "$_s" in ''|*[!0-9]*) ;; *) kill "$_s" 2>/dev/null;; esac
  for _p in $(pidof frpc 2>/dev/null); do kill "$_p" 2>/dev/null; done
  sleep 1
  # 仍赖着不退就强杀，保证覆盖/重启时无旧进程占着文件和锁
  case "$_g" in ''|*[!0-9]*) ;; *) kill -0 "$_g" 2>/dev/null && kill -9 "$_g" 2>/dev/null;; esac
  case "$_s" in ''|*[!0-9]*) ;; *) kill -0 "$_s" 2>/dev/null && kill -9 "$_s" 2>/dev/null;; esac
  for _p in $(pidof frpc 2>/dev/null); do kill -9 "$_p" 2>/dev/null; done
  _g2=$(cat "$LOCKDIR/pid" 2>/dev/null)
  case "$_g2" in ''|*[!0-9]*) rm -rf "$LOCKDIR";;
    *) kill -0 "$_g2" 2>/dev/null || rm -rf "$LOCKDIR";; esac
}

start_service() {
  nohup sh "$LIVE/service.sh" >/dev/null 2>&1 &
  _i=0
  while [ $_i -lt 20 ]; do
    sleep 1; _i=$((_i+1))
    _g=$(cat "$LOCKDIR/pid" 2>/dev/null)
    case "$_g" in ''|*[!0-9]*) continue;; esac
    if kill -0 "$_g" 2>/dev/null && [ -f /data/adb/muse-tunnel.status ]; then
      _upd=$(grep '^updated=' /data/adb/muse-tunnel.status 2>/dev/null | head -n 1 | cut -d= -f2-)
      case "$_upd" in ''|*[!0-9]*) ;;
        *) [ "$_upd" -ge "$1" ] && return 0;; esac
    fi
  done
  return 1
}

# ---- 逐文件原子替换 ----
# 用 cp -r 直接覆盖正在运行的 frpc 二进制：cp 原地截断写入，
# 运行中的可执行文件不许写（Text file busy），整批覆盖判失败回滚。
# 现在：先停止服务，再逐个文件 cp 到同目录临时文件 + mv 改名替换
# （换 inode，运行中/刚停的程序都不受影响）；失败原因写进日志，不再吞掉。
ERRLOG=/data/adb/muse-hotupdate.err

copy_one() { # $1=源文件 $2=目标文件
  _tmp="$2.muse-new.$$"
  rm -f "$_tmp"
  cp "$1" "$_tmp" 2>>"$ERRLOG" || { rm -f "$_tmp"; return 1; }
  if [ -x "$1" ]; then chmod 755 "$_tmp" 2>/dev/null; else chmod 644 "$_tmp" 2>/dev/null; fi
  case "$2" in */frpc.toml) chmod 600 "$_tmp" 2>/dev/null;; esac
  mv -f "$_tmp" "$2" 2>>"$ERRLOG" || { rm -f "$_tmp"; return 1; }
}

# copy_tree <源目录> <目标目录> <1=保留目标已有隧道配置>
copy_tree() {
  _cs=$1; _cd=$2; _keep_toml=$3
  mkdir -p "$_cd" 2>>"$ERRLOG" || return 1
  _list=/data/adb/.muse-hotupdate-list.$$
  ( cd "$_cs" && find . -type d | sed 's|^\./||' ) > "$_list.dirs" 2>>"$ERRLOG"
  while IFS= read -r _d; do
    [ -n "$_d" ] && [ "$_d" != "." ] && mkdir -p "$_cd/$_d" 2>>"$ERRLOG"
  done < "$_list.dirs"
  ( cd "$_cs" && find . \( -type f -o -type l \) | sed 's|^\./||' ) > "$_list" 2>>"$ERRLOG"
  _fail=0
  while IFS= read -r _rel; do
    [ -n "$_rel" ] || continue
    case "$_rel" in
      update|remove|disable) continue;;  # 安装器标记不进运行目录
      frpc.toml)
        if [ "$_keep_toml" = 1 ] && [ -f "$_cd/$_rel" ]; then continue; fi;;
    esac
    _dir=${_rel%/*}
    [ "$_dir" != "$_rel" ] && mkdir -p "$_cd/$_dir" 2>>"$ERRLOG"
    if [ -L "$_cs/$_rel" ]; then
      _target=$(readlink "$_cs/$_rel" 2>/dev/null)
      rm -f "$_cd/$_rel"
      ln -s "$_target" "$_cd/$_rel" 2>>"$ERRLOG" || _fail=1
    else
      copy_one "$_cs/$_rel" "$_cd/$_rel" || { echo "copy failed: $_rel" >> "$ERRLOG"; _fail=1; }
    fi
  done < "$_list"
  rm -f "$_list" "$_list.dirs"
  [ "$_fail" = 0 ]
}

list_files() { # $1=目录 $2=输出文件
  ( cd "$1" 2>/dev/null && find . \( -type f -o -type l \) | sed 's|^\./||' | sort ) > "$2"
}

# 回滚：停止服务后把备份逐文件原子替换返回，并删除新版新增、旧版无的文件
rollback_live() { # $1=备份目录 $2=旧版文件清单
  stop_service
  copy_tree "$1" "$LIVE" 0
  _cur=/data/adb/.muse-hotupdate-cur.$$
  list_files "$LIVE" "$_cur"
  while IFS= read -r _rel; do
    [ -n "$_rel" ] || continue
    grep -qxF "$_rel" "$2" 2>/dev/null || rm -f "$LIVE/$_rel"
  done < "$_cur"
  rm -f "$_cur"
  chmod 755 "$LIVE"/*.sh "$LIVE/frpc" "$LIVE/sshproxy" 2>/dev/null
  chmod 600 "$LIVE/frpc.toml" 2>/dev/null
}

# apply_dir <新版目录>：备份旧版 → 停止服务 → 原子覆盖 → 重启服务 → 验证；失败自动回滚旧版
apply_dir() {
  _src=$1
  [ -f "$_src/module.prop" ] && [ -f "$_src/service.sh" ] || { log_h "❌ 新版文件不完整，未动现有模块"; return 1; }
  [ "$(prop_val "$_src" id)" = "muse-phone" ] || { log_h "❌ 这不是 Muse 手机助手的安装包，未动现有模块"; return 1; }
  for _f in "$_src"/*.sh; do
    sh -n "$_f" 2>/dev/null || { log_h "❌ 新版脚本 $_f 语法有问题，未动现有模块"; return 1; }
  done
  _newver=$(prop_val "$_src" version)
  _newcode=$(prop_val "$_src" versionCode)
  : > "$ERRLOG"
  set_status 20 "备份当前版本"
  _bak=/data/adb/muse-phone-backup
  _manifest=/data/adb/.muse-hotupdate-manifest.$$
  _had_live=0
  if [ -d "$LIVE" ]; then
    _had_live=1
    list_files "$LIVE" "$_manifest"
    rm -rf "$_bak"
    if ! copy_tree "$LIVE" "$_bak" 0; then
      log_h "❌ 备份旧版失败，未动现有模块（原因：$(tail -n 1 "$ERRLOG" 2>/dev/null)）"
      rm -f "$_manifest"; return 1
    fi
  else
    : > "$_manifest"; rm -rf "$_bak"; mkdir -p "$_bak"
  fi
  set_status 40 "覆盖新版文件"
  # 先停止服务再覆盖：frpc 正在运行时覆盖它的二进制必失败（即为栽在这）
  stop_service
  if ! copy_tree "$_src" "$LIVE" 1; then
    if [ "$_had_live" = 1 ]; then
      log_h "❌ 覆盖新版文件失败，正在回滚旧版（原因：$(tail -n 1 "$ERRLOG" 2>/dev/null)）"
      rollback_live "$_bak" "$_manifest"
      _t0=$(date +%s 2>/dev/null); start_service "$_t0"
    else
      log_h "❌ 首次安装落文件失败，清理未完成的运行目录（原因：$(tail -n 1 "$ERRLOG" 2>/dev/null)）"
      stop_service; rm -rf "$LIVE"
    fi
    rm -f "$_manifest"; return 1
  fi
  # 禁用标记保留：新版包里无，无法因为覆盖被清除
  [ -f "$_bak/disable" ] && cp "$_bak/disable" "$LIVE/disable" 2>/dev/null
  chmod 755 "$LIVE"/*.sh "$LIVE/frpc" "$LIVE/sshproxy" 2>/dev/null
  # v1.3 同版修复已删除跨设备实时画面：清理旧版残留文件与本地数据，避免公开入口继续运行
  rm -f "$LIVE/screen.sh" "$LIVE/screen-cgi.sh" "$LIVE/screen.html" "$LIVE/frpc-screen.toml"
  rm -rf /data/adb/muse-screen
  rm -f /data/adb/muse-screen.status /data/adb/muse-screen-frpc.log
  chmod 600 "$LIVE/frpc.toml" 2>/dev/null
  [ -d "$LIVE/sshbin" ] && chmod -R 755 "$LIVE/sshbin" 2>/dev/null
  # 覆盖后核对版本确实换了，不正确就回滚，不会误报成功
  if [ "$(prop_val "$LIVE" versionCode)" != "$_newcode" ]; then
    if [ "$_had_live" = 1 ]; then
      log_h "❌ 覆盖后版本未对上（期望 $_newver），正在回滚旧版"
      rollback_live "$_bak" "$_manifest"
      _t0=$(date +%s 2>/dev/null); start_service "$_t0"
    else
      log_h "❌ 首次安装后版本未对上（期望 $_newver），清理未完成的运行目录"
      stop_service; rm -rf "$LIVE"
    fi
    rm -f "$_manifest"; return 1
  fi
  set_status 60 "重启服务（无需重启设备）"
  _t0=$(date +%s 2>/dev/null)
  if start_service "$_t0"; then
    _state=$(grep '^label=' /data/adb/muse-tunnel.status 2>/dev/null | head -n 1 | cut -d= -f2-)
    set_status 100 "安装完成 $_newver，隧道状态：$_state"
    log_h "✅ 安装完成：$_newver 已生效，无需重启设备（隧道状态：$_state）"
    rm -f "$_manifest"; return 0
  fi
  if [ "$_had_live" != 1 ]; then
    log_h "❌ 首次安装服务未能启动，清理未完成的运行目录；重启设备后按正常流程生效"
    set_status 100 "首次安装直接启动失败，重启后生效"
    stop_service; rm -rf "$LIVE"
    rm -f "$_manifest"; return 1
  fi
  log_h "❌ 新版服务未能启动，正在回滚旧版"
  set_status 80 "新版未能启动，回滚旧版"
  rollback_live "$_bak" "$_manifest"
  _t0=$(date +%s 2>/dev/null)
  if start_service "$_t0"; then
    set_status 100 "已回滚旧版，服务恢复"
    log_h "⚠️ 已回滚到旧版，服务恢复；新版未生效，查看日志"
  else
    set_status 100 "回滚后服务也未能启动"
    log_h "❌ 回滚后服务也未能启动，重启设备可恢复（模块文件已是旧版）"
  fi
  rm -f "$_manifest"; return 1
}

case "$1" in
  check)
    echo "current=$(prop_val "$LIVE" version)"
    _z=$(newest_zip)
    echo "zip=$_z"
    [ -n "$_z" ] && echo "zipname=${_z##*/}"
    ;;
  apply)
    [ -n "$2" ] || { echo "用法：hotupdate.sh apply <新版目录>"; exit 1; }
    apply_dir "$2"
    ;;
  zip)
    _zip=$2
    [ -n "$_zip" ] || _zip=$(newest_zip)
    if [ -z "$_zip" ] || [ ! -f "$_zip" ]; then
      log_h "❌ Download 中未找到 muse-phone-generic-v*.zip 安装包"
      set_status 100 "未找到安装包"
      exit 1
    fi
    _unzip=$(find_unzip) || { log_h "❌ 找不到解压工具（unzip），无法热更新"; set_status 100 "找不到解压工具"; exit 1; }
    set_status 10 "解压 ${_zip##*/}"
    _tmp=/data/adb/.muse-hotupdate-tmp.$$
    rm -rf "$_tmp"; mkdir -p "$_tmp"
    if ! $_unzip -o "$_zip" -d "$_tmp" >/dev/null 2>&1; then
      log_h "❌ 安装包解压失败：${_zip##*/}（文件损坏？重新下载）"
      set_status 100 "安装包解压失败"
      rm -rf "$_tmp"; exit 1
    fi
    # 保留旧版 SSH 环境：新版包不带 sshbin，覆盖时旧的仍在 LIVE 里，不会被删
    apply_dir "$_tmp"
    _rc=$?
    rm -rf "$_tmp"
    exit $_rc
    ;;
  *)
    echo "用法：hotupdate.sh apply <目录> | zip [路径] | check"
    exit 1
    ;;
esac
