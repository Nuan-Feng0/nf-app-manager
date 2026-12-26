#!/system/bin/sh
# 模块卡片「操作」按钮：起本地网页并打开浏览器（Magisk / KernelSU / APatch 通用）
# busybox httpd 只监听 127.0.0.1 随机端口，页面带一次性口令 ?t=…；关页面约 60 秒后 watchdog 自动收掉。

# Magisk 点「操作」时用它自带的 busybox ash 执行本脚本，而且 PATH 很精简（不含 /system/bin），
# 导致 tr / cat / rm / sleep / am 等命令找不到，检查 httpd 进程时误判「已退出」并把服务清掉。
# 这里统一切回 Android mksh（/system/bin/sh）并补齐 PATH。
if [ -z "${KSH_VERSION:-}" ] && [ -x /system/bin/sh ] && [ -f "$0" ]; then
  exec /system/bin/sh "$0" "$@"
fi
export PATH="/system/bin:/system/xbin:/system/sbin:/product/bin:/system/vendor/bin:${PATH:-}"

# Magisk 会以 ./action.sh 方式运行（$0 是相对路径）；这里统一转成绝对路径，
# 否则 httpd 命令行里的 -h ./webroot 不含 appmgr，alive 校验会误判进程已退出。
case "$0" in
  */*) MODDIR=${0%/*} ;;
  *) MODDIR=. ;;
esac
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd)
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/appmgr
[ -f "$MODDIR/webroot/cgi-bin/api" ] || MODDIR=/data/adb/modules/appmgr
RUN=${APP_RUN:-/data/local/tmp/appmgr}
DATA=${APP_DATA:-/data/adb/appmgr}
umask 077
PIDF=$RUN/httpd.pid
PORTF=$RUN/web.port
TOKF=$RUN/token
MON_CONF=$DATA/monitor.conf

BB=""
for b in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -x "$b" ] && { BB=$b; break; }
done
[ -n "$BB" ] || BB=$(command -v busybox 2>/dev/null)
[ -n "$BB" ] || { echo "找不到 busybox，无法启动网页服务"; exit 1; }

mkdir -p "$RUN" 2>/dev/null
chmod 700 "$RUN" 2>/dev/null

# 校验 pid 真的还是我们的 httpd（/proc/<pid>/cmdline 纯内建读，不依赖 ps）
alive() {
  pid=$(cat "$PIDF" 2>/dev/null)
  [ -n "$pid" ] || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  cmd=$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *httpd*) ;; *) return 1 ;; esac
  case "$cmd" in *appmgr*) return 0 ;; *) return 1 ;; esac
}

# 确保有一个口令：已有且非空就沿用（同一轮页面刷新口令不变），没有就现生成
new_token() {
  TK=$(cat "$TOKF" 2>/dev/null | tr -d ' \r\n')
  [ -n "$TK" ] && return 0
  TK=$("$BB" od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  [ -n "$TK" ] || TK=$(printf '%s%s%s' "$RANDOM" "$RANDOM" "$$" | "$BB" md5sum 2>/dev/null | cut -c1-16)
  printf '%s' "$TK" > "$TOKF" 2>/dev/null
  chmod 600 "$TOKF" 2>/dev/null
  TK=$(cat "$TOKF" 2>/dev/null | tr -d ' \r\n')
}

# 20000~60000 随机，并用 busybox nc 确认该端口当前没人监听，避免撞上残留的旧 httpd
rand_port() {
  i=0
  while [ "$i" -lt 12 ]; do
    if [ -n "${RANDOM:-}" ]; then
      p=$(( 20000 + (RANDOM * 32768 + RANDOM) % 40001 ))
    else
      p=$(( 20000 + ($$ * (i + 7) * 137 + i) % 40001 ))
    fi
    if ! "$BB" nc -z 127.0.0.1 "$p" >/dev/null 2>&1; then
      echo "$p"
      return 0
    fi
    i=$((i + 1))
  done
  echo ""
}

cleanup_fail() {
  pid=$(cat "$PIDF" 2>/dev/null)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null
  wpid=$(cat "$RUN/watchdog.pid" 2>/dev/null)
  [ -n "$wpid" ] && kill "$wpid" 2>/dev/null
  rm -f "$PIDF" "$PORTF" "$TOKF" "$RUN/watchdog.pid" "$RUN/.last" "$RUN/.bye" 2>/dev/null
}

# 复用已有服务前确认端口确实在监听；端口文件缺失或没在监听就回收后重起，不能拿空端口拼 URL
PORT=""
if alive; then
  PORT=$(cat "$PORTF" 2>/dev/null | tr -d ' \r\n')
  if [ -z "$PORT" ] || ! "$BB" nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1; then
    /system/bin/sh "$MODDIR/stop.sh" >/dev/null 2>&1
    PORT=""
  fi
fi
if [ -z "$PORT" ]; then
  old_wd=$(cat "$RUN/watchdog.pid" 2>/dev/null)
  [ -n "$old_wd" ] && kill "$old_wd" 2>/dev/null
  PORT=$(rand_port)
  [ -n "$PORT" ] || { echo "没找到空闲端口，无法启动本地网页，请稍后重试。"; exit 1; }
  "$BB" httpd -f -p "127.0.0.1:$PORT" -h "$MODDIR/webroot" >/dev/null 2>&1 &
  PID=$!
  echo "$PID" > "$PIDF"
  echo "$PORT" > "$PORTF"
fi

# 老 watchdog 先收掉，重新起一个（页面关闭后的自动回收由它负责）
old_wd=$(cat "$RUN/watchdog.pid" 2>/dev/null)
if [ -n "$old_wd" ] && [ -r "/proc/$old_wd/cmdline" ]; then
  kill "$old_wd" 2>/dev/null
  sleep 0.1
  [ -r "/proc/$old_wd/cmdline" ] && kill -9 "$old_wd" 2>/dev/null
fi
rm -f "$RUN/watchdog.pid" 2>/dev/null
# 看门狗可在「其它 → 运行与轮询回收」里停用（monitor.conf enabled=0）：停用时不起看门狗，页面关闭后不自动回收
WD_EN=1
if [ -r "$MON_CONF" ]; then
  while IFS='=' read -r k v; do
    [ "$k" = "enabled" ] && WD_EN=$v
  done < "$MON_CONF" 2>/dev/null
fi
if [ "$WD_EN" = "0" ]; then
  WD_NOTE="（看门狗已停用：关页后不会自动回收）"
else
  WD_NOTE="（关掉页面约 60 秒后服务自动退出）"
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$MODDIR/watchdog.sh" >/dev/null 2>&1 &
  else
    /system/bin/sh "$MODDIR/watchdog.sh" >/dev/null 2>&1 &
  fi
fi

new_token
rm -f "$RUN/.last" "$RUN/.bye" 2>/dev/null

# 启动校验：最多等 5 秒，确实能连上端口才打开浏览器；起不来如实报错并清理
ok=0
i=0
while [ "$i" -lt 25 ]; do
  if "$BB" nc -z 127.0.0.1 "$PORT" 2>/dev/null; then ok=1; break; fi
  sleep 0.2
  i=$((i + 1))
done
if [ "$ok" != "1" ]; then
  echo "网页服务没起来（端口 $PORT）。请确认 busybox httpd 可用后重试。"
  cleanup_fail
  exit 1
fi
if ! alive; then
  echo "网页服务进程已退出，请重试。"
  cleanup_fail
  exit 1
fi

# 给页面发"有新访问"的信号：watchdog 靠 .last 判"页面还开着"
date +%s > "$RUN/.last"

# 包一层 URL：t=一次性口令（页面读走给 CGI 请求签名），_=防缓存
URL="http://127.0.0.1:$PORT/?t=$TK&_=$(date +%s)"
if [ -n "$IN_TERMUX_TEST" ]; then
  echo "$URL"
  exit 0
fi
/system/bin/am start --user 0 -a android.intent.action.VIEW -d "$URL" \
  --activity-single-top --activity-clear-top --activity-exclude-from-recents >/dev/null 2>&1
echo "已启动：http://127.0.0.1:$PORT/ $WD_NOTE"