#!/system/bin/sh
# watchdog.sh — 页面关闭后的服务回收（只负责"看"，不碰网页）
# 判定：
#   - 收到 .bye：先宽限几秒再定。期间 .last 比 .bye 新（有新请求，典型场景是浏览器刷新：
#     旧页面 pagehide 发 bye，新页面加载立刻请求 list/names 等）→ 误报，删掉 .bye 继续跑；
#     宽限期过了还是没人来 → 真关了，退出。
#   - httpd 进程不在 → 退出
#   - 空闲达到「空闲回收阈值」（默认 45 秒）连续 3 次检查都还没心跳 → 退出；然后调 stop.sh 收尾。
# 参数来自 /data/adb/appmgr/monitor.conf（「其它」页运行与轮询回收设置），每轮重新读取：
#   enabled=1 启用看门狗（0 = 立即退出，不自动回收）
#   watchdog=5 看门狗检查间隔（5–300 秒）
#   idle=45 空闲回收阈值（10–3600 秒）
# 环境变量 APP_IDLE / APP_WD_INTERVAL 仅测试用，会覆盖配置值。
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
DATA=${APP_DATA:-/data/adb/appmgr}
CONF=$DATA/monitor.conf
BYE_GRACE=${APP_BYE_GRACE:-3}   # .bye 宽限期（秒），给刷新后的新页面留出第一次请求的时间
STALE_MAX=3

W_ENABLED=1
W_INTERVAL=5
W_IDLE=${APP_IDLE:-45}

read_conf() {
  W_ENABLED=1; W_INTERVAL=5; W_IDLE=${APP_IDLE:-45}
  if [ -r "$CONF" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        enabled)  case "$v" in 0|1) W_ENABLED=$v ;; esac ;;
        watchdog) case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -ge 5 ] && [ "$v" -le 300 ] && W_INTERVAL=$v ;; esac ;;
        idle)     case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -ge 10 ] && [ "$v" -le 3600 ] && W_IDLE=$v ;; esac ;;
      esac
    done < "$CONF" 2>/dev/null
  fi
  if [ -n "${APP_WD_INTERVAL:-}" ]; then
    case "$APP_WD_INTERVAL" in ''|*[!0-9]*) ;; *) [ "$APP_WD_INTERVAL" -ge 1 ] && W_INTERVAL=$APP_WD_INTERVAL ;; esac
  fi
}

read_conf
if [ "$W_ENABLED" != "1" ]; then
  rm -f "$RUN/watchdog.pid" 2>/dev/null
  exit 0
fi

echo $$ > "$RUN/watchdog.pid"
stale=0
while :; do
  read_conf
  # 看门狗被停用：直接退出，不回收网页（页面还开着就不该动它）
  if [ "$W_ENABLED" != "1" ]; then
    rm -f "$RUN/watchdog.pid" 2>/dev/null
    exit 0
  fi
  sleep "$W_INTERVAL"
  # 睡眠期间配置可能被改成停用或换了间隔
  read_conf
  if [ "$W_ENABLED" != "1" ]; then
    rm -f "$RUN/watchdog.pid" 2>/dev/null
    exit 0
  fi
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
  if [ $((now - last)) -ge "$W_IDLE" ]; then
    stale=$((stale + 1))
  else
    stale=0
  fi
  [ "$stale" -ge "$STALE_MAX" ] && break
done
rm -f "$RUN/watchdog.pid" 2>/dev/null
/system/bin/sh "$MODDIR/stop.sh"