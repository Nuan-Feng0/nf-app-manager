#!/system/bin/sh
# stop.sh — 收掉网页服务：只杀"确实是本模块起的 httpd"，杀完回读确认，不死才 -9；最后清运行时文件。
# 统一用 Android mksh + 完整 PATH（Magisk 操作环境可能用 busybox ash 且 PATH 精简）
if [ -z "${KSH_VERSION:-}" ] && [ -x /system/bin/sh ] && [ -f "$0" ]; then
  exec /system/bin/sh "$0" "$@"
fi
export PATH="/system/bin:/system/xbin:/system/sbin:/product/bin:/system/vendor/bin:${PATH:-}"

RUN=${APP_RUN:-/data/local/tmp/appmgr}
case "$0" in
  */*) MODDIR=${0%/*} ;;
  *) MODDIR=. ;;
esac
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd)
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/appmgr
pid=$(cat "$RUN/httpd.pid" 2>/dev/null)
if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
  cmd=$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in
    *httpd*appmgr*)
      kill "$pid" 2>/dev/null
      i=0
      while [ "$i" -lt 10 ] && [ -r "/proc/$pid/cmdline" ]; do
        sleep 0.1
        i=$((i + 1))
      done
      [ -r "/proc/$pid/cmdline" ] && kill -9 "$pid" 2>/dev/null
      ;;
  esac
fi
# 顺带清掉本模块 webroot 的残留 httpd（pid 文件丢失/被覆盖时的孤儿进程，避免占着端口）
# 含旧版用相对路径 ./webroot 启动、cmdline 里没有绝对路径的实例，按 cwd 识别
MODWEB="$MODDIR/webroot"
for d in /proc/[0-9]*; do
  c=$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$c" in *httpd*) ;; *) continue ;; esac
  p=${d#/proc/}
  [ "$p" = "$$" ] && continue
  cwd=$(readlink "$d/cwd" 2>/dev/null)
  hit=0
  case "$c" in *"$MODWEB"*) hit=1 ;; esac
  [ "$cwd" = "$MODWEB" ] && hit=1
  if [ "$cwd" = "$MODDIR" ]; then
    case "$c" in *" -h ./webroot"*|*" -h webroot"*) hit=1 ;; esac
  fi
  [ "$hit" = "1" ] && kill "$p" 2>/dev/null
done
rm -f "$RUN/httpd.pid" "$RUN/.bye" "$RUN/.last" "$RUN/web.port" "$RUN/token" 2>/dev/null
wpid=$(cat "$RUN/watchdog.pid" 2>/dev/null)
if [ -n "$wpid" ] && [ "$wpid" != "$$" ]; then
  kill "$wpid" 2>/dev/null
fi
rm -f "$RUN/watchdog.pid" 2>/dev/null
exit 0