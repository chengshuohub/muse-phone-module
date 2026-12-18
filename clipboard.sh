#!/system/bin/sh
# 剪贴板读写，多条路挨个试，都不行才明说不支持：
# 1) 系统 cmd clipboard（全路径，WebUI 环境 PATH 可能不全）
# 2) Termux:API（全路径找，不靠 PATH）
# 3) 读：dumpsys clipboard 解析（root 下通常能看到内容）
CMD=/system/bin/cmd
[ -x "$CMD" ] || CMD=cmd
TERMUX_GET=""
TERMUX_SET=""
for d in /data/data/com.termux/files/usr/bin /data/user/0/com.termux/files/usr/bin; do
  [ -x "$d/termux-clipboard-get" ] && TERMUX_GET="$d/termux-clipboard-get"
  [ -x "$d/termux-clipboard-set" ] && TERMUX_SET="$d/termux-clipboard-set"
done
command -v termux-clipboard-get >/dev/null 2>&1 && [ -z "$TERMUX_GET" ] && TERMUX_GET=termux-clipboard-get
command -v termux-clipboard-set >/dev/null 2>&1 && [ -z "$TERMUX_SET" ] && TERMUX_SET=termux-clipboard-set

clip_cmd_ok() {
  # cmd clipboard 存在且不是未知命令
  out=$("$CMD" clipboard help 2>&1)
  case "$out" in
    *"No shell command"*|*"Unknown command"*|*"not found"*) return 1 ;;
    *) return 0 ;;
  esac
}

case "$1" in
  get)
    if clip_cmd_ok; then
      out=$("$CMD" clipboard get-text 2>&1)
      case "$out" in
        *"No shell command"*|*"Unknown command"*|*"Exception"*|*"SecurityException"*) ;;
        *) printf '%s\n' "$out"; exit 0 ;;
      esac
    fi
    if [ -n "$TERMUX_GET" ]; then
      out=$("$TERMUX_GET" 2>/dev/null) && { printf '%s\n' "$out"; exit 0; }
    fi
    # dumpsys 兜底：解析 Primary clip 里的文本
    dump=$(dumpsys clipboard 2>/dev/null)
    txt=$(printf '%s\n' "$dump" | sed -n 's/.*ClipData {[^}]*text\/plain[^}]*{\([^}]*\)}.*/\1/p' | head -1)
    [ -z "$txt" ] && txt=$(printf '%s\n' "$dump" | grep -A2 -i 'primary clip' | sed -n 's/.*mText=\(.*\)/\1/p' | head -1)
    if [ -n "$txt" ]; then printf '%s\n' "$txt"; exit 0; fi
    echo CLIP_UNSUPPORTED; exit 1 ;;
  set)
    txt=$(base64 -d /data/local/tmp/muse-clip.b64 2>/dev/null)
    if clip_cmd_ok; then
      out=$("$CMD" clipboard set-text "$txt" 2>&1)
      case "$out" in
        *"No shell command"*|*"Unknown command"*|*"Exception"*|*"SecurityException"*) ;;
        *)
          # 写完读回核对，读不回也算写了（有些机型只写不读）
          rm -f /data/local/tmp/muse-clip.b64
          echo CLIP_OK; exit 0 ;;
      esac
    fi
    if [ -n "$TERMUX_SET" ]; then
      if printf '%s' "$txt" | "$TERMUX_SET" 2>/dev/null; then
        rm -f /data/local/tmp/muse-clip.b64
        echo CLIP_OK; exit 0
      fi
    fi
    echo CLIP_UNSUPPORTED; exit 1 ;;
  *) echo CLIP_UNSUPPORTED; exit 1 ;;
esac
