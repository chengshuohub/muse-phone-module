#!/system/bin/sh
# 模块列表点击「执行」：在浏览器打开界面（webui.sh 起本地网页服务后拉起浏览器）
MODDIR=${0%/*}
[ -f "$MODDIR/webui.sh" ] || MODDIR=/data/adb/modules/muse-phone
exec sh "$MODDIR/webui.sh"
