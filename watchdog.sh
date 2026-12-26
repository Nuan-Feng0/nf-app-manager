#!/system/bin/sh
# watchdog.sh — 页面关闭后的服务回收（只负责"看"，不碰网页）
# 判定：
#   - 收到 .bye：先宽限几秒再定。期间 .last 比 .bye 新（有新请求，典型场景是浏览器刷新：
#     旧页面 pagehide 发 bye，新页面加载立刻请求 list/names 等）→ 误报，删掉 .bye 继续跑；
#     宽限期过了还是没人来 → 真关了，退出。
#   - httpd 进程不在 → 退出
#   - 45 秒没有请求（.last 不动）连续 3 次（≈15 秒）→ 退出；然后调 stop.sh 收尾。
# 统一用 Android mksh + 完整 PATH（Magisk 操作环境可能用 busybox ash 且 PATH 精简）
if [ -z "${KSH_VERSION:-}" ] && [ -x /system/bin/sh ] && [ -f "$0" ]; then
  exec /system/bin/sh "$0" "$@"
fi
export PATH="/system/bin:/system/xbin:/system/sbin:/product/bin:/system/vendor/bin:${PATH:-}"

case "$0" in
  */*) MODDIR=${0%/*} ;;
  *) MODDIR=. ;;
esac
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd)
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/appmgr
[ -f "$MODDIR/stop.sh" ] || MODDIR=/data/adb/modules/appmgr
RUN=${APP_RUN:-/data/local/tmp/appmgr}
IDLE=${APP_IDLE:-45}        # APP_IDLE 仅测试用（缩短等待）
BYE_GRACE=${APP_BYE_GRACE:-3}   # .bye 宽限期（秒），给刷新后的新页面留出第一次请求的时间
STALE_MAX=3

echo $$ > "$RUN/watchdog.pid"
stale=0
while :; do
  sleep 5
  pid=$(cat "$RUN/httpd.pid" 2>/dev/null)
  [ -z "$pid" ] && break
  [ -r "/proc/$pid/cmdline" ] || break
  if [ -f "$RUN/.bye" ]; then
    # 新页面的请求已经比 bye 新：误报，撤销
    if [ -f "$RUN/.last" ] && [ "$RUN/.last" -nt "$RUN/.bye" ]; then
      rm -f "$RUN/.bye" 2>/dev/null
      stale=0
      continue
    fi
    # 宽限一会再看一次，给刷新后的新页面留请求时间
    sleep "$BYE_GRACE"
    if [ -f "$RUN/.bye" ]; then
      if [ -f "$RUN/.last" ] && [ "$RUN/.last" -nt "$RUN/.bye" ]; then
        rm -f "$RUN/.bye" 2>/dev/null
        stale=0
        continue
      fi
      break
    fi
    stale=0
    continue
  fi
  last=$(cat "$RUN/.last" 2>/dev/null)
  now=$(date +%s)
  [ -z "$last" ] && break
  if [ $((now - last)) -ge "$IDLE" ]; then
    stale=$((stale + 1))
  else
    stale=0
  fi
  [ "$stale" -ge "$STALE_MAX" ] && break
done
rm -f "$RUN/watchdog.pid" 2>/dev/null
/system/bin/sh "$MODDIR/stop.sh"