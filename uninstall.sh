#!/system/bin/sh
# uninstall.sh — 模块被移除/关闭时执行
# 1) 先立即尝试还原一次（pm / cmd / am 可用时直接生效，成功项立刻从名单里删掉）；
# 2) 把没还原成功的改动 + 没还原的无障碍备份留给 service.d 一次性脚本，在下次开机 late_start 兜底；
# 3) 只还原本模块动过的东西，不再删 /data/system 下的 appops.xml、package-restrictions.xml。
MODDIR=${0%/*}
[ -f "$MODDIR/appmgr.sh" ] || MODDIR=/data/adb/modules/appmgr
CHANGED=/data/adb/appmgr-changed
RESTORE=/data/adb/service.d/zz-appmgr-restore.sh
HOOK_CLEAN=/data/adb/service.d/zz-appmgr-hook-clean.sh
A11Y=/data/adb/appmgr/a11y.bak
A11Y_KEEP=/data/adb/appmgr-a11y.bak
KEEP_TMP=/data/adb/appmgr-restore-keep.tmp
T=$(printf '\t')

# 1. 收起页面服务与看守
sh "$MODDIR/stop.sh" >/dev/null 2>&1

# 1b. 释放模块分配的分身空间虚拟屏（overlay_display_devices 由本模块管理；不动用户/应用数据）
if [ -f /data/adb/appmgr/spaces.disp ]; then
  settings put global overlay_display_devices null >/dev/null 2>&1
fi

# 1c. 清理配套 Hook：卸载 APK「NF分身多开补丁」、清白名单属性与心跳文件
#     卸载模块时系统处于早期启动阶段，pm 往往还没就绪 → 写 service.d 一次性脚本开机后兜底卸载
pm uninstall com.nf.appmgr.hook >/dev/null 2>&1
setprop persist.sys.nf_hook.users "" >/dev/null 2>&1
rm -f /data/system/nf_hook.state 2>/dev/null
mkdir -p /data/adb/service.d 2>/dev/null
cat > "$HOOK_CLEAN" <<'EOS'
#!/system/bin/sh
# 一次性兜底脚本（appmgr 卸载时生成）：卸载配套 Hook APK「NF分身多开补丁」并清理状态，然后自删
if [ -f /data/adb/modules/appmgr/appmgr.sh ]; then rm -f "$0"; exit 0; fi
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$i" -lt 90 ]; do sleep 2; i=$((i+1)); done
pm uninstall com.nf.appmgr.hook >/dev/null 2>&1
setprop persist.sys.nf_hook.users "" >/dev/null 2>&1
rm -f /data/system/nf_hook.state 2>/dev/null
rm -f "$0"
EOS
chown 0:0 "$HOOK_CLEAN" 2>/dev/null
chmod 0755 "$HOOK_CLEAN" 2>/dev/null

# 2. 立即还原本模块改过的项；失败的保留在 CHANGED 里，等下面交给开机兜底脚本
if [ -s "$CHANGED" ]; then
  : > "$KEEP_TMP"
  while read -r line; do
    act=$(printf '%s' "$line" | cut -f1)
    arg=$(printf '%s' "$line" | cut -f2-)
    [ -z "$arg" ] && continue
    ok=0
    case "$act" in
      freeze)
        pm enable --user 0 "$arg" >/dev/null 2>&1; r1=$?
        pm unhide --user 0 "$arg" >/dev/null 2>&1; r2=$?
        pm unsuspend --user 0 "$arg" >/dev/null 2>&1; r3=$?
        [ "$r1" = 0 ] && [ "$r2" = 0 ] && [ "$r3" = 0 ] && ok=1 ;;
      boot)        pm enable --user 0 "$arg" >/dev/null 2>&1 && ok=1 ;;
      bg)          cmd appops set "$arg" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1 && ok=1 ;;
      bucket)      am set-standby-bucket "$arg" active >/dev/null 2>&1 && ok=1 ;;
      wl+)         cmd deviceidle whitelist "-$arg" >/dev/null 2>&1 && ok=1 ;;
      wl-|wl)      cmd deviceidle whitelist "+$arg" >/dev/null 2>&1 && ok=1 ;;
      *)           ok=1 ;;   # 不认识的记录不挡卸载
    esac
    [ "$ok" = 1 ] || printf '%s\n' "$line" >> "$KEEP_TMP"
  done < "$CHANGED"
  if [ -s "$KEEP_TMP" ]; then
    mv -f "$KEEP_TMP" "$CHANGED" 2>/dev/null
  else
    rm -f "$KEEP_TMP" "$CHANGED" 2>/dev/null
  fi
fi

# 3. 立即还原无障碍设置（0→1 重绑）；当前服务串非空且与备份不一致时视为用户后来自己改过，不强行覆盖
rm -f "$A11Y_KEEP" 2>/dev/null
if [ -s "$A11Y" ]; then
  a1=$(sed -n '1p' "$A11Y" 2>/dev/null)
  a2=$(sed -n '2p' "$A11Y" 2>/dev/null)
  [ -n "$a2" ] || a2=1
  cur=$(settings get secure enabled_accessibility_services 2>/dev/null)
  [ "$cur" = "null" ] && cur=""
  aok=0
  if [ -z "$a1" ]; then
    aok=1
  elif [ "$cur" = "$a1" ]; then
    settings put secure accessibility_enabled "$a2" >/dev/null 2>&1 && aok=1
  elif [ -z "$cur" ]; then
    settings put secure accessibility_enabled 0 >/dev/null 2>&1
    settings put secure enabled_accessibility_services "" >/dev/null 2>&1
    sleep 1
    settings put secure enabled_accessibility_services "$a1" >/dev/null 2>&1
    settings put secure accessibility_enabled "$a2" >/dev/null 2>&1
    sleep 1
    c2=$(settings get secure enabled_accessibility_services 2>/dev/null)
    [ "$c2" = "null" ] && c2=""
    [ "$c2" = "$a1" ] && aok=1
  else
    # 冻结期间用户自己改了无障碍设置：不覆盖，也不留备份去开机覆盖
    aok=1
  fi
  if [ "$aok" != 1 ]; then
    cp -f "$A11Y" "$A11Y_KEEP" 2>/dev/null
    chmod 600 "$A11Y_KEEP" 2>/dev/null
  fi
fi

# 4. 清运行时目录与模块数据（改名覆盖层 / 日志 / 无障碍备份）
rm -rf /data/local/tmp/appmgr /data/adb/appmgr 2>/dev/null

# 5. 还有没还原完的（或无执行环境导致立即还原失败）才写 service.d 开机兜底脚本
if [ -s "$CHANGED" ] || [ -s "$A11Y_KEEP" ]; then
  mkdir -p /data/adb/service.d 2>/dev/null
  cat > "$RESTORE" <<'EOS'
#!/system/bin/sh
# 一次性兜底脚本（appmgr 卸载时生成）：还原本模块没来得及还原的改动，然后自删
CHANGED=/data/adb/appmgr-changed
A11Y=/data/adb/appmgr-a11y.bak

# 模块又被装回来了就别动，用户可能只是想重装
if [ -f /data/adb/modules/appmgr/appmgr.sh ]; then
  rm -f "$CHANGED" "$A11Y" "$0"
  exit 0
fi

if [ -s "$CHANGED" ]; then
  while read -r line; do
    act=$(printf '%s' "$line" | cut -f1)
    arg=$(printf '%s' "$line" | cut -f2-)
    [ -z "$arg" ] && continue
    case "$act" in
      freeze)
        pm enable --user 0 "$arg" >/dev/null 2>&1
        pm unhide --user 0 "$arg" >/dev/null 2>&1
        pm unsuspend --user 0 "$arg" >/dev/null 2>&1 ;;
      boot) pm enable --user 0 "$arg" >/dev/null 2>&1 ;;
      bg)   cmd appops set "$arg" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1 ;;
      bucket) am set-standby-bucket "$arg" active >/dev/null 2>&1 ;;
      wl+)  cmd deviceidle whitelist "-$arg" >/dev/null 2>&1 ;;
      wl-|wl) cmd deviceidle whitelist "+$arg" >/dev/null 2>&1 ;;
    esac
  done < "$CHANGED"
  rm -f "$CHANGED"
fi

# 冻结过无障碍应用的话，把备份的无障碍设置 0→1 重绑还原（当前非空且不一致则不覆盖）
if [ -s "$A11Y" ]; then
  a1=$(sed -n '1p' "$A11Y" 2>/dev/null)
  a2=$(sed -n '2p' "$A11Y" 2>/dev/null)
  [ -n "$a2" ] || a2=1
  cur=$(settings get secure enabled_accessibility_services 2>/dev/null)
  [ "$cur" = "null" ] && cur=""
  if [ -n "$a1" ] && [ -z "$cur" ]; then
    settings put secure accessibility_enabled 0 >/dev/null 2>&1
    settings put secure enabled_accessibility_services "" >/dev/null 2>&1
    sleep 1
    settings put secure enabled_accessibility_services "$a1" >/dev/null 2>&1
    settings put secure accessibility_enabled "$a2" >/dev/null 2>&1
  fi
  rm -f "$A11Y"
fi

rm -f "$0"
EOS
  chown 0:0 "$RESTORE" 2>/dev/null
  chmod 0755 "$RESTORE" 2>/dev/null
fi