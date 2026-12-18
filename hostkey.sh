#!/system/bin/sh
# SSH 主机指纹确认：首次连接不直接 accept-new。
# 1) 先用无密码探查取得服务器主机指纹；
# 2) 未确认时写 pending 并返回 2，界面展示指纹让用户确认；
# 3) 用户确认后写 approved，脚本再次无密码探查并 accept-new 记录；
# 4) 记录后用 ssh-keygen 回读指纹，与用户确认值一致才允许发送密码。
# 已在 known_hosts 中的服务器直接按 StrictHostKeyChecking=yes 校验，指纹变化会被 SSH 拒绝。

MUSE_HOSTKEY_PENDING=/data/adb/muse-hostkey.pending
MUSE_HOSTKEY_APPROVED=/data/adb/muse-hostkey.approved
MUSE_AUDIT_LOG=/data/adb/muse-audit.log

hostkey_audit() {
  echo "$(date '+%F %T') $1" >> "$MUSE_AUDIT_LOG" 2>/dev/null
  chmod 600 "$MUSE_AUDIT_LOG" 2>/dev/null || true
}

hostkey_known() {
  [ -f "$MUSE_KNOWN_HOSTS" ] || return 1
  _keygen="$(dirname "$SSH")/ssh-keygen"
  if [ -x "$_keygen" ]; then
    if [ "$PORT" = 22 ]; then
      "$_keygen" -F "$IP" -f "$MUSE_KNOWN_HOSTS" >/dev/null 2>&1 && return 0
    else
      "$_keygen" -F "[$IP]:$PORT" -f "$MUSE_KNOWN_HOSTS" >/dev/null 2>&1 && return 0
    fi
  fi
  if [ "$PORT" = 22 ]; then
    grep -Eq "^$IP([, ]|$)" "$MUSE_KNOWN_HOSTS" 2>/dev/null
  else
    grep -Fq "[$IP]:$PORT" "$MUSE_KNOWN_HOSTS" 2>/dev/null
  fi
}

hostkey_probe() { # $1=strict|accept-new；输出指纹，失败返回非 0
  _mode=$1
  _probe_log=$(mktemp /data/adb/.muse-hostkey-probe.XXXXXX 2>/dev/null) || return 1
  chmod 600 "$_probe_log" 2>/dev/null || true
  _to=$(command -v timeout 2>/dev/null)
  if [ -n "$_to" ]; then
    $_to 20 $SSH $SSH_OPTS -o StrictHostKeyChecking=$_mode -o BatchMode=yes \
      -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
      -o PreferredAuthentications=none -p "$PORT" "$USER@$IP" exit >>"$_probe_log" 2>&1
  else
    $SSH $SSH_OPTS -o StrictHostKeyChecking=$_mode -o BatchMode=yes \
      -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
      -o PreferredAuthentications=none -p "$PORT" "$USER@$IP" exit >>"$_probe_log" 2>&1
  fi
  _fp=$(grep -Eo 'SHA256:[A-Za-z0-9+/=]+' "$_probe_log" 2>/dev/null | head -n 1)
  if [ -n "${LOG-}" ]; then
    grep -Ei 'server host key|host key verification|remote host identification|warning: permanently added' "$_probe_log" >> "$LOG" 2>/dev/null || true
  fi
  rm -f "$_probe_log"
  [ -n "$_fp" ] || return 1
  printf '%s' "$_fp"
}

hostkey_recorded_fp() {
  _keygen="$(dirname "$SSH")/ssh-keygen"
  [ -x "$_keygen" ] || return 1
  "$_keygen" -lf "$MUSE_KNOWN_HOSTS" 2>/dev/null | grep -Eo 'SHA256:[A-Za-z0-9+/=]+' | tail -n 1
}

# 返回：0 已确认/已记录；2 等待用户确认；1 探查失败或指纹不一致
hostkey_ensure() {
  if hostkey_known; then
    rm -f "$MUSE_HOSTKEY_PENDING" "$MUSE_HOSTKEY_APPROVED"
    return 0
  fi

  _fp=$(hostkey_probe yes) || {
    [ -n "${LOG-}" ] && echo "服务器主机指纹探查失败，未发送密码" >> "$LOG"
    return 1
  }

  _approved=$(cat "$MUSE_HOSTKEY_APPROVED" 2>/dev/null)
  if [ "$_approved" != "$IP|$PORT|$_fp" ]; then
    printf 'host=%s\nport=%s\nfingerprint=%s\n' "$IP" "$PORT" "$_fp" > "$MUSE_HOSTKEY_PENDING"
    chmod 600 "$MUSE_HOSTKEY_PENDING" 2>/dev/null || true
    [ -n "${LOG-}" ] && echo "首次连接服务器 $IP:$PORT，主机指纹 $_fp，等待用户在界面确认；确认前未发送密码" >> "$LOG"
    return 2
  fi

  _fp2=$(hostkey_probe accept-new) || {
    [ -n "${LOG-}" ] && echo "服务器主机指纹记录失败，未发送密码" >> "$LOG"
    return 1
  }
  _recorded=$(hostkey_recorded_fp)
  if [ "$_fp2" != "$_fp" ] || { [ -n "$_recorded" ] && [ "$_recorded" != "$_fp" ]; }; then
    [ -n "${LOG-}" ] && echo "服务器主机指纹在确认后发生变化，已拒绝发送密码" >> "$LOG"
    hostkey_audit "安全拦截：服务器 $IP:$PORT 主机指纹确认后变化"
    return 1
  fi
  chmod 600 "$MUSE_KNOWN_HOSTS" 2>/dev/null || true
  rm -f "$MUSE_HOSTKEY_PENDING" "$MUSE_HOSTKEY_APPROVED"
  hostkey_audit "主机指纹已确认：服务器 $IP:$PORT $_fp"
  [ -n "${LOG-}" ] && echo "服务器主机指纹已确认并记录：$_fp" >> "$LOG"
  return 0
}
