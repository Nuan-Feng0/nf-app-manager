#!/system/bin/sh
# appmgr.sh — 应用自启动 / 后台 / 冻结 管理引擎（root）
# 手机端唯一实现，页面都调它；每个写动作都回读真实状态，不靠"命令不报错"判断成功。
#
# 用法：
#   appmgr.sh list [all]                 列出第三方应用状态
#   appmgr.sh list-sys system|risk       列出某个系统分类（critical 旧值按 risk 处理）
#   appmgr.sh state <pkg>                单包状态（含 cat / reason）
#   appmgr.sh boot <pkg> on|off          开机自启（禁用 / 恢复 BOOT_COMPLETED 接收器）
#   appmgr.sh bg <pkg> allow|restrict    后台运行（appops RUN_ANY_IN_BACKGROUND）
#   appmgr.sh bucket <pkg> 5|10|20|30|40|45|50  省电档位（am set-standby-bucket，5=豁免 50=从不）
#   appmgr.sh freeze <pkg> on|off        按当前冻结模式冻结 / 解冻（停用 / 隐藏 / 暂停）
#   appmgr.sh wl <pkg> on|off            加入 / 移除 Doze 用户白名单
#   appmgr.sh getfreezemode              读取当前冻结模式（disable / hide / suspend，默认 hide）
#   appmgr.sh freezemode disable|hide|suspend  切换冻结模式并迁移已冻结应用
#   appmgr.sh reset user|system|risk|all 只还原本模块改过的项（/data/adb/appmgr-changed）
#   appmgr.sh reset-one <pkg>            单包恢复默认 + 清掉它的改动记录
#   appmgr.sh uninstall <pkg>            卸载当前用户（第三方，慎用）
#   appmgr.sh logmsg <文本>              写一条操作日志（带 200 KB 截断）
#
# 分类（1.9 智能分类）：用户应用=第三方；系统应用=其余系统包（可改）；
#   高危应用=系统关键 / 敏感组件（只读；在「其它」页解锁高危控制后可改，解锁永久生效）。
# 环境变量（测试用）：APP_BASE / APP_RUN / APP_DATA / APP_CHANGED。

BASE=${APP_BASE:-/data/adb/modules/appmgr}
RUN=${APP_RUN:-/data/local/tmp/appmgr}
DATA=${APP_DATA:-/data/adb/appmgr}
CHANGED=${APP_CHANGED:-/data/adb/appmgr-changed}
CAT=$BASE/分类.txt
LOG=$DATA/appmgr.log
QUIET=${APP_QUIET:-0}
NOISE='auto_generated_rro|\.overlay|theme\.icon|icon_pack|cutout\.emulation|internal\.systemui|modulemetadata|cts\.priv\.ctsshim'
T=$(printf '\t')

# ---- 智能分类规则（系统包内置规则；人工 分类.txt 优先）----
# 三个正则同时用于 awk（emit_list）和 grep -E（classify_pkg / 单包拦截），只写 ERE 公共子集
RE_CORE='^(android|com\.android\.providers\..*|com\.android\.server\..*|com\.android\.phone|com\.android\.telecom|com\.android\.settings|org\.lineageos\.settings|com\.android\.systemui|com\.android\.permissioncontroller|com\.android\.packageinstaller|com\.android\.intentresolver|com\.android\.sdksandbox|com\.android\.se|.*\.launcher.*|.*launcher3.*|.*\.inputmethod.*|.*systemui.*)$'
RE_NET='^(com\.android\.(bluetooth.*|nfc|wifi.*|networkstack.*|connectivity.*|cellbroadcast.*|stk|mms\.service|messaging|dialer|contacts|imsserviceentitlement|ons|smspush))$'
RE_FUNC='^(com\.android\.(print.*|backup.*|documentsui|wallpaper.*|webview|keychain|devicelockcontroller|emergency|vpn.*|storagemanager|externalstorage.*|mtp|photopicker|soundpicker|statement.*|captiveportallogin|calculator2|cameraextensions|deskclock|gallery3d|simappdialog|dreams\.basic|calllogbackup|bips|sharedstoragebackup))$'
RISK_UNLOCK=$DATA/risk.unlock

# 优先用 busybox awk：实测读 8.8MB dumpsys package，busybox awk 0.62s，系统 toybox awk 2.43s
BB_AWK=""
for _bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
  [ -x "$_bb" ] && { BB_AWK="$_bb awk"; break; }
done
[ -n "$BB_AWK" ] || BB_AWK=awk

umask 077
mkdir -p "$RUN" "$DATA" 2>/dev/null
chmod 700 "$RUN" "$DATA" 2>/dev/null

# 记录本模块改过、还没还原的项（卸载 / 恢复默认时只还原这些）
mark() {
  line=$(printf '%s\t%s' "$1" "$2")
  [ -n "$2" ] || return 0
  grep -qxF "$line" "$CHANGED" 2>/dev/null || printf '%s\n' "$line" >>"$CHANGED" 2>/dev/null
}
unmark() {
  [ -f "$CHANGED" ] || return 0
  line=$(printf '%s\t%s' "$1" "$2")
  # 不能用 grep 的退出码做门控：删的是最后一行时 grep 输出为空、退出码是 1，mv 就不执行了
  grep -vxF "$line" "$CHANGED" >"$CHANGED.tmp" 2>/dev/null
  mv -f "$CHANGED.tmp" "$CHANGED" 2>/dev/null
  [ -s "$CHANGED" ] || rm -f "$CHANGED" 2>/dev/null
}
has_mark() {
  [ -f "$CHANGED" ] || return 1
  grep -qxF "$(printf '%s\t%s' "$1" "$2")" "$CHANGED" 2>/dev/null
}

# 日志写满 200 KB 就截断，只留后 100 KB（从整行边界开始），避免越滚越大
rotate_log() {
  [ -f "$LOG" ] || return 0
  sz=$(wc -c < "$LOG" 2>/dev/null | tr -d ' ')
  [ -n "$sz" ] || return 0
  if [ "$sz" -gt 204800 ]; then
    tail -c 102400 "$LOG" 2>/dev/null | sed '1d' > "$LOG.tmp" 2>/dev/null
    cat "$LOG.tmp" > "$LOG" 2>/dev/null
    rm -f "$LOG.tmp" 2>/dev/null
  fi
}
log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null
  rotate_log
}

# ---- 分类与高危只读 ----
# 输出 "<cat>\t<reason>"：user / system / risk + 分类依据
classify_pkg() {
  _p=$1
  pm list packages -3 2>/dev/null | grep -qxF "package:$_p" && { printf 'user%s\n' "$T"; return 0; }
  _m=""
  [ -f "$CAT" ] && _m=$($BB_AWK -F: -v p="$_p" '$1==p { print $2; exit }' "$CAT" 2>/dev/null)
  _m=$(printf '%s' "$_m" | tr -d ' \r\n')
  case "$_m" in
    risk|critical|high) printf 'risk%s人工标注\n' "$T"; return 0 ;;
    system)             printf 'system%s人工标注\n' "$T"; return 0 ;;
  esac
  if printf '%s\n' "$_p" | grep -Eq "$RE_CORE"; then printf 'risk%s规则：核心系统组件\n' "$T"; return 0; fi
  if printf '%s\n' "$_p" | grep -Eq "$RE_NET"; then printf 'risk%s规则：通信连接\n' "$T"; return 0; fi
  if printf '%s\n' "$_p" | grep -Eq "$RE_FUNC"; then printf 'risk%s规则：系统敏感功能\n' "$T"; return 0; fi
  printf 'system%s默认\n' "$T"
}

risk_unlocked() {
  [ "$(cat "$RISK_UNLOCK" 2>/dev/null)" = "1" ]
}

# 高危应用默认只读；只有「限制 / 改动」类动作需要解锁，解开 / 恢复类动作（解冻、允许后台、开自启）始终放行，避免锁死
# $1=pkg $2=动作（boot/bg/bucket/freeze/wl） $3=方向（可选：on/off/allow/restrict）
risk_guard() {
  _p=$1; _act=$2; _dir=${3:-}
  _ci=$(classify_pkg "$_p")
  [ "${_ci%%"$T"*}" = "risk" ] || return 0
  # 永久禁止冻结的两个核心包，解锁了也不行
  if [ "$_act" = "freeze" ] && [ "$_dir" = "on" ]; then
    case "$_p" in
      android|com.android.providers.settings)
        echo "ERR 系统核心禁止冻结（会导致无法开机 / 设置失效）"; return 1 ;;
    esac
  fi
  # 恢复类动作直接放行
  case "$_act" in
    freeze) [ "$_dir" = "off" ] && return 0 ;;
    boot)   [ "$_dir" = "on" ] && return 0 ;;
    bg)     [ "$_dir" = "allow" ] && return 0 ;;
    wl)     [ "$_dir" = "off" ] && return 0 ;;
  esac
  if ! risk_unlocked; then
    echo "ERR 高危应用只读（未解锁）"; return 1
  fi
  return 0
}

# 分类表：确保有一个可读的临时副本（awk NR==FNR 要求第一个文件非空）
catfile() {
  if [ -s "$CAT" ]; then
    CATF=$CAT
  else
    : > "$RUN/cat.t"
    CATF=$RUN/cat.t
  fi
}

# ---- 共享缓存：一次 dumpsys package / dumpsys appops，60 秒内 list / list-sys 共用 ----
PKGC=$RUN/pkg.cache
APPC=$RUN/appops.cache
BUCK=$RUN/bucket.cache
STAMP=$RUN/cache.stamp

build_cache() {
  dumpsys package 2>/dev/null | $BB_AWK '
    /^  Package \[[^]]+\] /{p=$2; sub(/^\[/,"",p); sub(/\]$/,"",p); inoff=0; next}
    p!="" && /^    versionName=/{v=$0; sub(/^    versionName=/,"",v); print "ver\t"p"\t"v}
    /^Receiver Resolver Table:/{sec="rec"; next}
    /^(Activity|Service|Provider) Resolver Table:/{sec="other"; next}
    sec=="rec" && /^      android\.intent\.action\.(LOCKED_)?BOOT_COMPLETED:/{grab=1; next}
    sec=="rec" && /^      [^ ]/{grab=0}
    sec=="rec" && grab && /^        [0-9a-f]+ /{c=$2; split(c,a,"/"); print "boot\t"a[1]"\t"c}
    /^      disabledComponents:/{inoff=1; next}
    inoff && /^        [A-Za-z0-9_.$]+$/{k=p"/"$1; if (!(k in so)) {so[k]=1; print "off\t"p"\t"$1}; next}
    inoff {inoff=0}
    # 包级冻结状态：disabled-user / hidden / suspended 都算冻结（停用=3、隐藏=hidden、暂停=suspended）
    p!="" && /^    User 0: /{
      d=0; h=0; s=0
      for (i=3; i<=NF; i++) {
        if ($i ~ /^enabled=/) { e=substr($i, 9); if (e != "" && e != "0" && e != "1") d=1 }
        else if ($i == "hidden=true") h=1
        else if ($i == "suspended=true") s=1
      }
      if (d || h || s) print "dis\t"p
    }
  ' >"$PKGC.tmp" 2>/dev/null && mv -f "$PKGC.tmp" "$PKGC"
  dumpsys appops 2>/dev/null | $BB_AWK '
    /^    Package [^ ]+:/{p=$2; sub(/:$/,"",p); next}
    /^      RUN_ANY_IN_BACKGROUND \(/{gsub(/[():]/,"",$2); print p"\t"$2}
  ' >"$APPC.tmp" 2>/dev/null && mv -f "$APPC.tmp" "$APPC"
  # 省电档位批量表：AppStandby 落盘文件（app_idle_stats.xml）做底表，
  # 再用 usagestats 事件日志里最近的 STANDBY_BUCKET_CHANGED 覆盖（系统写盘有延迟，事件是最新回读）
  : >"$RUN/bucket.xml"
  for _f in /data/system/users/0/app_idle_stats.xml /data/system/app_idle_stats.xml; do
    if [ -r "$_f" ]; then
      $BB_AWK '
        /<package / {
          p=""; b="";
          if (match($0, /name="[^"]+"/)) p=substr($0, RSTART+6, RLENGTH-7);
          if (match($0, /appLimitBucket="[0-9]+"/)) b=substr($0, RSTART+16, RLENGTH-17);
          if (p != "" && b != "") print p "\t" b;
        }
      ' "$_f" >"$RUN/bucket.xml" 2>/dev/null
      break
    fi
  done
  dumpsys usagestats 2>/dev/null | $BB_AWK '
    /STANDBY_BUCKET_CHANGED/ {
      p=""; b="";
      for (i=1; i<=NF; i++) {
        if ($i ~ /^package=/) p=substr($i, 9);
        else if ($i ~ /^standbyBucket=/) b=substr($i, 15);
      }
      if (p != "" && b != "") ev[p]=b;
    }
    END { for (p in ev) print p "\t" ev[p] }
  ' >"$RUN/bucket.ev" 2>/dev/null
  W="$RUN/bucket.xml" E="$RUN/bucket.ev" $BB_AWK '
    BEGIN {
      while ((getline l < ENVIRON["W"]) > 0) { i=index(l, "\t"); if (i > 1) b[substr(l, 1, i-1)]=substr(l, i+1) }
      while ((getline l < ENVIRON["E"]) > 0) { i=index(l, "\t"); if (i > 1) b[substr(l, 1, i-1)]=substr(l, i+1) }
      for (p in b) print p "\t" b[p];
    }
  ' >"$BUCK.tmp" 2>/dev/null && mv -f "$BUCK.tmp" "$BUCK"
  rm -f "$RUN/bucket.xml" "$RUN/bucket.ev" 2>/dev/null
  date +%s >"$STAMP"
}

ensure_cache() {
  if [ -s "$PKGC" ] && [ -s "$APPC" ] && [ -f "$BUCK" ]; then
    st=$(cat "$STAMP" 2>/dev/null)
    now=$(date +%s)
    if [ -n "$st" ] && [ $((now - st)) -lt 60 ] && [ $((now - st)) -ge 0 ]; then
      return 0
    fi
  fi
  build_cache
}

# ---- 单包解析（一次 dumpsys package 出 ver/boot/off）----
pkg_fields() {
  dumpsys package "$1" 2>/dev/null | $BB_AWK '
    /^    versionName=/ && ver==""{v=$0; sub(/^    versionName=/,"",v); ver=v}
    /^Receiver Resolver Table:/{sec="rec"; next}
    /^(Activity|Service|Provider) Resolver Table:/{sec="other"; next}
    sec=="rec" && /^      android\.intent\.action\.(LOCKED_)?BOOT_COMPLETED:/{grab=1; next}
    sec=="rec" && /^      [^ ]/{grab=0}
    sec=="rec" && grab && /^        [0-9a-f]+ /{c=$2; if(!(c in seenb)){seenb[c]=1; boot=(boot==""? c : boot" "c)}}
    /^      disabledComponents:/{inoff=1; next}
    inoff && /^        [A-Za-z0-9_.$]+$/{ if (!($1 in seeno)) { seeno[$1]=1; off=(off==""? $1 : off" "$1) }; next }
    inoff {inoff=0}
    END{printf "ver=%s\nboot=%s\noff=%s\n", ver, boot, off}
  '
}

# ---- 开机接收器（动作用）----
boot_receivers() {
  dumpsys package "$1" 2>/dev/null | $BB_AWK '
    /^Receiver Resolver Table:/{inrec=1; next}
    inrec && /^[A-Za-z].*Resolver Table:/{inrec=0}
    inrec && /^      android\.intent\.action\.(LOCKED_)?BOOT_COMPLETED:/{grab=1; next}
    grab && /^      [^ ]/{grab=0}
    grab && / filter /{print $2}
  ' | sort -u
}

# ---- 后台运行模式：cmd appops get 输出形如 "RUN_ANY_IN_BACKGROUND: ignore; time=+56d… ago"，要去掉分号后的时间 ----
bg_mode() {
  out=$(cmd appops get "$1" RUN_ANY_IN_BACKGROUND 2>/dev/null)
  v=$(printf '%s\n' "$out" | $BB_AWK '/^RUN_ANY_IN_BACKGROUND:/{sub(/^RUN_ANY_IN_BACKGROUND:[ \t]*/,""); sub(/;.*/,""); print; exit}')
  if [ -z "$v" ]; then
    v=$(printf '%s\n' "$out" | $BB_AWK '/^Default mode:/{print $3; exit}')
  fi
  printf '%s' "${v:-unknown}"
}

# ---- 无障碍服务检测 / 备份 / 还原 ----
# 冻结正在提供无障碍服务的应用时，系统会把 enabled_accessibility_services 清空；
# 冻结前先把原设置备份到 $DATA/a11y.bak，等所有相关应用都解冻后再 0→1 重绑还原。
A11Y_SVC=""
A11Y_LOADED=0
A11Y_BAK=$DATA/a11y.bak
A11Y_MANUAL=$DATA/a11y.manual
a11y_list() {
  if [ "$A11Y_LOADED" != "1" ]; then
    A11Y_SVC=$(settings get secure enabled_accessibility_services 2>/dev/null)
    [ "$A11Y_SVC" = "null" ] && A11Y_SVC=""
    A11Y_LOADED=1
  fi
  printf '%s' "$A11Y_SVC"
}
pkg_has_a11y() {
  al=$(a11y_list)
  [ -n "$al" ] || return 1
  case ":$al:" in *":$1/"*) return 0 ;; esac
  return 1
}
backup_a11y() {
  [ -s "$A11Y_BAK" ] && return 0
  al=$(a11y_list)
  [ -n "$al" ] || return 0
  en=$(settings get secure accessibility_enabled 2>/dev/null)
  case "$en" in ''|null) en=1 ;; esac
  printf '%s\n%s\n' "$al" "$en" >"$A11Y_BAK" 2>/dev/null
  chmod 600 "$A11Y_BAK" 2>/dev/null
}
# 0→1 重绑：只把字符串写回去系统不会主动拉起服务；写完回读确认成功才删备份
a11y_apply_restore() {
  _al=$1; _en=${2:-1}
  settings put secure accessibility_enabled 0 >/dev/null 2>&1
  settings put secure enabled_accessibility_services "" >/dev/null 2>&1
  sleep 1
  settings put secure enabled_accessibility_services "$_al" >/dev/null 2>&1
  settings put secure accessibility_enabled "$_en" >/dev/null 2>&1
  sleep 1
  _cur=$(settings get secure enabled_accessibility_services 2>/dev/null)
  [ "$_cur" = "null" ] && _cur=""
  _cur_en=$(settings get secure accessibility_enabled 2>/dev/null)
  case "$_cur_en" in null) _cur_en=0 ;; esac
  [ "$_cur" = "$_al" ] && [ "$_cur_en" = "$_en" ]
}
restore_a11y() {
  [ -s "$A11Y_BAK" ] || return 0
  al=$(sed -n '1p' "$A11Y_BAK" 2>/dev/null)
  en=$(sed -n '2p' "$A11Y_BAK" 2>/dev/null)
  [ -n "$en" ] || en=1
  [ -n "$al" ] || { rm -f "$A11Y_BAK" 2>/dev/null; return 0; }
  cur=$(settings get secure enabled_accessibility_services 2>/dev/null)
  [ "$cur" = "null" ] && cur=""
  cur_en=$(settings get secure accessibility_enabled 2>/dev/null)
  case "$cur_en" in ''|null) cur_en=0 ;; esac
  if [ "$cur" = "$al" ]; then
    if [ "$cur_en" != "$en" ]; then
      settings put secure accessibility_enabled "$en" >/dev/null 2>&1
      sleep 1
      cur_en=$(settings get secure accessibility_enabled 2>/dev/null)
      [ "$cur_en" = "null" ] && cur_en=0
      if [ "$cur_en" != "$en" ]; then log "a11y restore: services ok, enable switch write failed"; return 1; fi
    fi
    rm -f "$A11Y_BAK" 2>/dev/null
    A11Y_SVC="$al"; A11Y_LOADED=1
    log "a11y restore: already matches"
    return 0
  fi
  # 冻结期间用户自己改过或新开了别的无障碍服务：别强行覆盖，留提示让人工确认
  if [ -n "$cur" ]; then
    printf '%s\n%s\n' "$al" "$en" > "$A11Y_MANUAL" 2>/dev/null
    chmod 600 "$A11Y_MANUAL" 2>/dev/null
    rm -f "$A11Y_BAK" 2>/dev/null
    A11Y_SVC="$cur"; A11Y_LOADED=1
    log "a11y restore skipped: current settings changed, manual check needed"
    return 0
  fi
  if a11y_apply_restore "$al" "$en"; then
    rm -f "$A11Y_BAK" 2>/dev/null
    A11Y_SVC="$al"; A11Y_LOADED=1
    log "a11y restore ok"
    return 0
  fi
  log "a11y restore failed, backup kept"
  A11Y_LOADED=0
  return 1
}
restore_a11y_if_clear() {
  [ -s "$A11Y_BAK" ] || return 0
  al=$(sed -n '1p' "$A11Y_BAK" 2>/dev/null)
  [ -n "$al" ] || { rm -f "$A11Y_BAK" 2>/dev/null; return 0; }
  for comp in $(printf '%s' "$al" | tr ':' ' '); do
    pkg=${comp%%/*}
    [ -n "$pkg" ] || continue
    # 逐个用 dumpsys 判断是否仍冻结（pm list -d 在 Android 15 上会漏报被禁用的系统应用）
    pkg_is_frozen "$pkg" && return 0
  done
  restore_a11y
}

# 单包冻结状态位（enable / hide / suspend）：输出 3 位 0/1；读不到输出空
pkg_freeze_bits() {
  dumpsys package "$1" 2>/dev/null | $BB_AWK '
    /^    User 0: /{
      d=0; h=0; s=0
      for (i=3; i<=NF; i++) {
        if ($i ~ /^enabled=/) { e=substr($i, 9); if (e != "" && e != "0" && e != "1") d=1 }
        else if ($i == "hidden=true") h=1
        else if ($i == "suspended=true") s=1
      }
      printf "%d%d%d\n", d, h, s; found=1; exit
    }
    END { if (!found) print "" }
  '
}

# 单包是否处于冻结（任意模式）：输出 1 / 0；读不到输出空，由调用方回退 pm list -d
pkg_frozen_state() {
  _b=$(pkg_freeze_bits "$1")
  case "$_b" in
    000) echo 0 ;;
    1??|?1?|??1) echo 1 ;;
  esac
}

pkg_is_frozen() {
  _fz=$(pkg_frozen_state "$1")
  case "$_fz" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  pm list packages -d 2>/dev/null | grep -qxF "package:$1"
}

wl_user_has() {
  cmd deviceidle whitelist 2>/dev/null | grep '^user,' | cut -d, -f2 | grep -qxF "$1"
}

FREEZE_MODE_FILE=$DATA/freeze.mode
freeze_mode_current() {
  _m=$(head -n1 "$FREEZE_MODE_FILE" 2>/dev/null | tr -d ' \r\n')
  case "$_m" in disable|hide|suspend) printf '%s' "$_m" ;; *) printf 'hide' ;; esac
}

# 解除全部冻结模式（停用 / 隐藏 / 暂停），回读确认 000
freeze_release() {
  _p=$1
  pm enable --user 0 "$_p" >/dev/null 2>&1
  pm unhide --user 0 "$_p" >/dev/null 2>&1
  pm unsuspend --user 0 "$_p" >/dev/null 2>&1
  _i=0
  while [ "$_i" -lt 6 ]; do
    _b=$(pkg_freeze_bits "$_p")
    [ "$_b" = "000" ] && return 0
    sleep 0.2
    _i=$((_i + 1))
  done
  _b=$(pkg_freeze_bits "$_p")
  [ "$_b" = "000" ]
}

# 按指定模式冻结，回读确认目标模式位
freeze_apply_mode() {
  _p=$1; _m=$2
  case "$_m" in
    disable) pm disable-user --user 0 "$_p" >/dev/null 2>&1; _want=100 ;;
    hide)    pm hide --user 0 "$_p" >/dev/null 2>&1; _want=010 ;;
    suspend) pm suspend --user 0 "$_p" >/dev/null 2>&1; _want=001 ;;
    *) return 1 ;;
  esac
  _i=0
  while [ "$_i" -lt 6 ]; do
    _b=$(pkg_freeze_bits "$_p")
    [ "$_b" = "$_want" ] && return 0
    sleep 0.2
    _i=$((_i + 1))
  done
  _b=$(pkg_freeze_bits "$_p")
  [ "$_b" = "$_want" ]
}

freeze_display_name() {
  _nm=$(cat "$DATA/labels.tsv" 2>/dev/null | $BB_AWK -F'\t' -v p="$1" '$1==p { n=$2 } END { if (n != "") print n }')
  [ -n "$_nm" ] || _nm="$1"
  printf '%s' "$_nm"
}

state() {
  p=$1
  echo "@@BEGIN $p"
  pkg_fields "$p"
  ci=$(classify_pkg "$p")
  echo "cat=${ci%%"$T"*}"
  echo "reason=${ci#*"$T"}"
  echo "bg=$(bg_mode "$p")"
  echo "bucket=$(am get-standby-bucket "$p" 2>/dev/null | tail -1)"
  pkg_has_a11y "$p" && echo "a11y=1" || echo "a11y=0"
  fz=$(pkg_frozen_state "$p")
  case "$fz" in
    1) echo "frozen=1" ;;
    0) echo "frozen=0" ;;
    *)
      if [ -n "$DIS_SET" ]; then
        printf '%s\n' "$DIS_SET" | grep -qxF "$p" && echo "frozen=1" || echo "frozen=0"
      else
        pm list packages -d 2>/dev/null | grep -qxF "package:$p" && echo "frozen=1" || echo "frozen=0"
      fi ;;
  esac
  if [ -n "$WL_SET" ]; then
    printf '%s\n' "$WL_SET" | grep -qxF "$p" && echo "wl=1" || echo "wl=0"
  else
    wl_user_has "$p" && echo "wl=1" || echo "wl=0"
  fi
  echo "@@END"
}

# ---- 列表：一次 awk 把 包列表 / 分类表 / 包缓存 / appops 缓存 / 冻结表 / 白名单 拼起来 ----
emit_list() {
  mode=$1   # user | sys
  want=$2   # sys 时的分类：system | risk（critical 当 risk）
  [ "$want" = "critical" ] && want=risk
  if [ "$mode" = "user" ]; then
    pm list packages -3 2>/dev/null | sed 's/^package://' | sort >"$RUN/pkgs.t"
  else
    pm list packages -s 2>/dev/null | sed 's/^package://' | sort >"$RUN/pkgs.t"
  fi
  pm list packages -d 2>/dev/null | sed 's/^package://' >"$RUN/dis.t"
  cmd deviceidle whitelist 2>/dev/null | grep '^user,' | cut -d, -f2 >"$RUN/wl.t"
  catfile
  a11y_list >/dev/null
  P="$RUN/pkgs.t" C="$CATF" R="$PKGC" B="$APPC" D="$RUN/dis.t" W="$RUN/wl.t" A="$A11Y_SVC" K="$BUCK" MODE="$mode" WANT="$want" NOISE="$NOISE" \
  RE_CORE="$RE_CORE" RE_NET="$RE_NET" RE_FUNC="$RE_FUNC" $BB_AWK '
    BEGIN{
      while ((getline l < ENVIRON["P"]) > 0) { n++; pk[n]=l }
      while ((getline l < ENVIRON["C"]) > 0) {
        i=index(l, ":"); if (i > 1) {
          p0=substr(l, 1, i-1); v0=substr(l, i+1)
          gsub(/[ \t\r]/, "", v0)
          if (v0=="risk" || v0=="critical" || v0=="high") { man[p0]="risk"; manr[p0]="人工标注" }
          else if (v0=="system") { man[p0]="system"; manr[p0]="人工标注" }
        }
      }
      while ((getline l < ENVIRON["R"]) > 0) {
        split(l, a, "\t")
        if (a[1]=="ver") { if (!(a[2] in ver)) ver[a[2]]=a[3] }
        else if (a[1]=="boot") { boot[a[2]] = (boot[a[2]]=="" ? a[3] : boot[a[2]]" "a[3]) }
        else if (a[1]=="off")  { off[a[2]]  = (off[a[2]]==""  ? a[3] : off[a[2]]" "a[3]) }
        else if (a[1]=="dis")  { cdis[a[2]]=1 }
      }
      while ((getline l < ENVIRON["B"]) > 0) { i=index(l, "\t"); if (i > 1) bg[substr(l, 1, i-1)]=substr(l, i+1) }
      while ((getline l < ENVIRON["K"]) > 0) { i=index(l, "\t"); if (i > 1) bkt[substr(l, 1, i-1)]=substr(l, i+1) }
      while ((getline l < ENVIRON["D"]) > 0) { if (l != "") dis[l]=1 }
      while ((getline l < ENVIRON["W"]) > 0) { if (l != "") wl[l]=1 }
      al=ENVIRON["A"]; na=split(al, ac, ":"); for (i=1; i<=na; i++) { split(ac[i], ap, "/"); if (ap[1] != "") a11y[ap[1]]=1 }
      mode=ENVIRON["MODE"]; want=ENVIRON["WANT"]; noise=ENVIRON["NOISE"]
      rcore=ENVIRON["RE_CORE"]; rnet=ENVIRON["RE_NET"]; rfunc=ENVIRON["RE_FUNC"]
      for (i=1; i<=n; i++) {
        p=pk[i]
        if (mode=="user") { c="user"; r="" }
        else {
          if (p ~ noise) continue
          if (p in man) { c=man[p]; r=manr[p] }
          else if (p ~ rcore) { c="risk"; r="规则：核心系统组件" }
          else if (p ~ rnet) { c="risk"; r="规则：通信连接" }
          else if (p ~ rfunc) { c="risk"; r="规则：系统敏感功能" }
          else { c="system"; r="默认" }
        }
        if (mode=="sys" && want != "" && c != want) continue
        printf "@@BEGIN %s\ncat=%s\nreason=%s\nver=%s\nboot=%s\noff=%s\nbg=%s\nbucket=%s\nfrozen=%d\nwl=%d\na11y=%d\n@@END\n", \
          p, c, r, ver[p], boot[p], off[p], (bg[p]=="" ? "default" : bg[p]), bkt[p], ((p in dis) || (p in cdis)), (p in wl), (p in a11y)
      }
    }
  '
}

case "$1" in
  state)
    state "$2"
    ;;

  list)
    scope=${2:-third}
    ensure_cache
    if [ "$scope" = "all" ]; then
      # 全部包（含系统）：等价于把全部分类都列出来
      emit_list sys ""
    else
      emit_list user ""
    fi
    ;;

  list-sys)
    want=${2:-system}
    ensure_cache
    emit_list sys "$want"
    ;;

  reset)
    scope=${2:-user}
    did=0; fail=0
    if [ -s "$CHANGED" ]; then
      case "$scope" in
        user)
          pm list packages -3 2>/dev/null | sed 's/^package://' | sort >"$RUN/p3.t"
          # boot 记录的 arg 是 pkg/组件，要先剥掉 / 之后的组件名再比包名
          $BB_AWK -F'\t' 'NR==FNR{p3[$1]=1;next} { p=$2; sub(/\/.*/,"",p); if (p in p3) print }' "$RUN/p3.t" "$CHANGED" >"$RUN/todo.t"
          ;;
        all)
          cp -f "$CHANGED" "$RUN/todo.t"
          ;;
        system|risk|critical)
          w=$scope; [ "$w" = "critical" ] && w=risk
          # 按新智能分类挑出该分类的包（含旧 critical/risk 记录，全部动作都还原），再取改动记录
          APP_BASE="$BASE" APP_RUN="$RUN" APP_DATA="$DATA" APP_CHANGED="$CHANGED" sh "$0" list-sys "$w" 2>/dev/null | $BB_AWK '/^@@BEGIN /{print $2}' | sort -u >"$RUN/scope.t"
          $BB_AWK -F'\t' 'NR==FNR{sp[$1]=1;next} { p=$2; sub(/\/.*/,"",p); if (p in sp) print }' "$RUN/scope.t" "$CHANGED" >"$RUN/todo.t"
          ;;
        *) echo "ERR bad scope"; exit 0 ;;
      esac
      : >"$RUN/ok.t"
      while IFS="$T" read -r act arg; do
        [ -n "$arg" ] || continue
        ok=0
        case "$act" in
          freeze) freeze_release "$arg" && ok=1 ;;
          boot)   pm enable --user 0 "$arg" >/dev/null 2>&1 && ok=1 ;;
          bg)     cmd appops set "$arg" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1 && ok=1 ;;
          bucket) am set-standby-bucket "$arg" active >/dev/null 2>&1 && ok=1 ;;
          wl+)    cmd deviceidle whitelist "-$arg" >/dev/null 2>&1 && ok=1 ;;
          wl-|wl) cmd deviceidle whitelist "+$arg" >/dev/null 2>&1 && ok=1 ;;
        esac
        if [ "$ok" = 1 ]; then
          did=$((did+1))
          printf '%s\t%s\n' "$act" "$arg" >>"$RUN/ok.t"
        else
          fail=$((fail+1))
        fi
      done <"$RUN/todo.t"
      # 只删成功还原的行；失败行留在改动记录里，下次还能再还原
      if [ -s "$RUN/ok.t" ]; then
        $BB_AWK -F'\t' 'NR==FNR{t[$0]=1;next} !($0 in t)' "$RUN/ok.t" "$CHANGED" >"$CHANGED.tmp" 2>/dev/null
        mv -f "$CHANGED.tmp" "$CHANGED" 2>/dev/null
        [ -s "$CHANGED" ] || rm -f "$CHANGED" 2>/dev/null
      fi
      rm -f "$RUN/ok.t" "$RUN/todo.t" "$RUN/scope.t" 2>/dev/null
    fi
    restore_a11y_if_clear
    rm -f "$STAMP" 2>/dev/null
    log "reset $scope -> 还原 $did 项，失败 $fail 项"
    echo "done $did"
    [ "$fail" -gt 0 ] && echo "fail $fail"
    ;;

  reset-one)
    p=$2
    did=0; fail=0
    if [ -s "$CHANGED" ]; then
      # 只还原这个包在改动记录里有的项，不再无条件把 appops/bucket/全部接收器一把梭复位
      PKG="$p" $BB_AWK -F'\t' '{ a=$2; sub(/\/.*/,"",a); if (a==ENVIRON["PKG"]) print }' "$CHANGED" >"$RUN/r1.t"
      : >"$RUN/ok.t"
      while IFS="$T" read -r act arg; do
        [ -n "$arg" ] || continue
        ok=0
        case "$act" in
          freeze) freeze_release "$arg" && ok=1 ;;
          boot)   pm enable --user 0 "$arg" >/dev/null 2>&1 && ok=1 ;;
          bg)     cmd appops set "$arg" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1 && ok=1 ;;
          bucket) am set-standby-bucket "$arg" active >/dev/null 2>&1 && ok=1 ;;
          wl+)    cmd deviceidle whitelist "-$arg" >/dev/null 2>&1 && ok=1 ;;
          wl-|wl) cmd deviceidle whitelist "+$arg" >/dev/null 2>&1 && ok=1 ;;
        esac
        if [ "$ok" = 1 ]; then
          did=$((did+1))
          printf '%s\t%s\n' "$act" "$arg" >>"$RUN/ok.t"
        else
          fail=$((fail+1))
        fi
      done <"$RUN/r1.t"
      if [ -s "$RUN/ok.t" ]; then
        $BB_AWK -F'\t' 'NR==FNR{t[$0]=1;next} !($0 in t)' "$RUN/ok.t" "$CHANGED" >"$CHANGED.tmp" 2>/dev/null
        mv -f "$CHANGED.tmp" "$CHANGED" 2>/dev/null
        [ -s "$CHANGED" ] || rm -f "$CHANGED" 2>/dev/null
      fi
      rm -f "$RUN/r1.t" "$RUN/ok.t" 2>/dev/null
    fi
    restore_a11y_if_clear
    rm -f "$STAMP" 2>/dev/null
    log "reset-one $p -> 还原 $did 项，失败 $fail 项"
    [ "$QUIET" = 1 ] || state "$p"
    ;;

  logmsg)
    shift
    log "$*"
    ;;

  boot)
    p=$2; want=$3
    risk_guard "$p" boot "$want" || exit 0
    n=0; fail=0
    for c in $(boot_receivers "$p"); do
      if [ "$want" = "off" ]; then
        if pm disable --user 0 "$c" >/dev/null 2>&1; then mark boot "$c"; else fail=$((fail+1)); fi
      else
        if pm enable --user 0 "$c" >/dev/null 2>&1; then unmark boot "$c"; else fail=$((fail+1)); fi
      fi
      n=$((n+1))
    done
    rm -f "$STAMP" 2>/dev/null
    log "boot $p $want -> 组件 $n 个，失败 $fail"
    [ "$QUIET" = 1 ] || state "$p"
    ;;

  bg)
    p=$2; want=$3
    risk_guard "$p" bg "$want" || exit 0
    [ "$want" = "restrict" ] && val=ignore || val=default
    cmd appops set "$p" RUN_ANY_IN_BACKGROUND "$val" >/dev/null 2>&1
    nowbg=$(bg_mode "$p")
    if [ "$val" = "ignore" ]; then
      if [ "$nowbg" != "ignore" ]; then
        rm -f "$STAMP" 2>/dev/null
        log "bg $p restrict -> 未生效（当前 $nowbg）"
        echo "ERR 后台限制未生效（系统可能强制了别的策略）"
        exit 0
      fi
    else
      if [ "$nowbg" = "ignore" ]; then
        rm -f "$STAMP" 2>/dev/null
        log "bg $p allow -> 未生效"
        echo "ERR 恢复后台未生效（系统可能强制了别的策略）"
        exit 0
      fi
    fi
    if [ "$val" = "ignore" ]; then mark bg "$p"; else unmark bg "$p"; fi
    rm -f "$STAMP" 2>/dev/null
    log "bg $p $val"
    [ "$QUIET" = 1 ] || state "$p"
    ;;

  bucket)
    p=$2; want=$3
    risk_guard "$p" bucket "$want" || exit 0
    case "$want" in
      exempt|5) expb=5 ;;
      never|50) expb=50 ;;
      active|10) expb=10 ;;
      working_set|20) expb=20 ;;
      frequent|30) expb=30 ;;
      rare|40) expb=40 ;;
      restricted|45) expb=45 ;;
      *) echo "ERR bad bucket"; exit 0 ;;
    esac
    am set-standby-bucket "$p" "$expb" >/dev/null 2>&1
    nowb=$(am get-standby-bucket "$p" 2>/dev/null | tail -1 | tr -dc '0-9')
    if [ "$nowb" != "$expb" ]; then
      rm -f "$STAMP" 2>/dev/null
      log "bucket $p $want -> 未生效（当前 ${nowb:-未知}）"
      echo "ERR 省电档位未生效（当前为 ${nowb:-未知}）"
      exit 0
    fi
    mark bucket "$p"
    rm -f "$STAMP" 2>/dev/null
    log "bucket $p $want"
    [ "$QUIET" = 1 ] || state "$p"
    ;;

  freeze)
    p=$2; want=$3
    risk_guard "$p" freeze "$want" || exit 0
    mode=$(freeze_mode_current)
    if [ "$want" = "on" ]; then
      # 正在提供无障碍服务的应用：冻结前先备份无障碍设置，解冻后自动还原
      had_bak=0; [ -s "$A11Y_BAK" ] && had_bak=1
      pkg_has_a11y "$p" && backup_a11y
      if ! freeze_release "$p"; then
        [ "$had_bak" = 1 ] || rm -f "$A11Y_BAK" 2>/dev/null
        rm -f "$STAMP" 2>/dev/null
        log "freeze $p $mode -> 无法解除原有模式"
        echo "ERR 冻结未生效（无法解除原有模式）"
        exit 0
      fi
      freeze_apply_mode "$p" "$mode"
      A11Y_LOADED=0   # 系统可能已清空无障碍设置，回落 state 时重新读
      if pkg_is_frozen "$p"; then
        mark freeze "$p"
      else
        freeze_release "$p" >/dev/null 2>&1
        [ "$had_bak" = 1 ] || rm -f "$A11Y_BAK" 2>/dev/null
        rm -f "$STAMP" 2>/dev/null
        log "freeze $p $mode -> 未生效"
        echo "ERR 冻结未生效（可能被系统 / 设备策略拒绝）"
        exit 0
      fi
    else
      if ! freeze_release "$p"; then
        rm -f "$STAMP" 2>/dev/null
        log "freeze $p off -> 未生效"
        echo "ERR 解冻未生效（可能被系统拒绝）"
        exit 0
      fi
      unmark freeze "$p"
      restore_a11y_if_clear
    fi
    rm -f "$STAMP" 2>/dev/null
    log "freeze $p $mode $want"
    [ "$QUIET" = 1 ] || state "$p"
    ;;

  wl)
    p=$2; want=${3:-off}
    risk_guard "$p" wl "$want" || exit 0
    case "$want" in on|off) ;; *) echo "ERR bad wl value"; exit 0 ;; esac
    if [ "$want" = "on" ]; then
      cmd deviceidle whitelist "+$p" >/dev/null 2>&1
      if ! wl_user_has "$p"; then
        sleep 1
        if ! wl_user_has "$p"; then
          rm -f "$STAMP" 2>/dev/null
          log "whitelist+ $p -> 未生效"
          echo "ERR 设为不受电池优化控制未生效（系统可能拒绝）"
          exit 0
        fi
      fi
      if has_mark wl- "$p" || has_mark wl "$p"; then
        unmark wl- "$p"; unmark wl "$p"
      else
        unmark wl+ "$p"; mark wl+ "$p"
      fi
      log "whitelist+ $p"
    else
      cmd deviceidle whitelist "-$p" >/dev/null 2>&1
      if wl_user_has "$p"; then
        sleep 1
        if wl_user_has "$p"; then
          rm -f "$STAMP" 2>/dev/null
          log "whitelist- $p -> 未生效"
          echo "ERR 恢复电池优化限制未生效（系统可能又把它加回去了）"
          exit 0
        fi
      fi
      if has_mark wl+ "$p"; then
        unmark wl+ "$p"
      else
        unmark wl- "$p"; unmark wl "$p"; mark wl- "$p"
      fi
      log "whitelist- $p"
    fi
    rm -f "$STAMP" 2>/dev/null
    [ "$QUIET" = 1 ] || state "$p"
    ;;

  getfreezemode)
    freeze_mode_current
    echo
    ;;

  freezemode)
    new=$2
    case "$new" in disable|hide|suspend) ;; *) echo "ERR bad freeze mode"; exit 0 ;; esac
    old=$(freeze_mode_current)
    mkdir -p "$DATA" 2>/dev/null
    printf '%s\n' "$new" > "$FREEZE_MODE_FILE" 2>/dev/null
    chmod 600 "$FREEZE_MODE_FILE" 2>/dev/null
    migrated=0
    : > "$RUN/fz.fail"
    if [ -s "$CHANGED" ]; then
      $BB_AWK -F'\t' '$1=="freeze" && $2!="" {print $2}' "$CHANGED" | sort -u > "$RUN/fz.list"
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        bits=$(pkg_freeze_bits "$p")
        if [ "$bits" = "000" ]; then
          if ! pm list packages -d 2>/dev/null | grep -qxF "package:$p"; then
            unmark freeze "$p"
            continue
          fi
        fi
        if ! freeze_release "$p"; then
          printf 'FAIL\t%s\t%s\n' "$p" "$(freeze_display_name "$p")" >> "$RUN/fz.fail"
          log "fail migrate freeze $p $old -> $new（解除原模式失败）"
          continue
        fi
        if freeze_apply_mode "$p" "$new"; then
          migrated=$((migrated + 1))
          log "migrate freeze $p $old -> $new"
        else
          freeze_release "$p" >/dev/null 2>&1
          unmark freeze "$p"
          printf 'FAIL\t%s\t%s\n' "$p" "$(freeze_display_name "$p")" >> "$RUN/fz.fail"
          log "fail migrate freeze $p $old -> $new（已解除原模式）"
        fi
      done < "$RUN/fz.list"
      rm -f "$RUN/fz.list" 2>/dev/null
    fi
    restore_a11y_if_clear
    rm -f "$STAMP" 2>/dev/null
    failn=$(wc -l < "$RUN/fz.fail" 2>/dev/null | tr -d ' ')
    [ -n "$failn" ] || failn=0
    log "freeze mode $old -> $new（迁移 $migrated，失败 $failn）"
    printf 'ok\t%s\t%s\n' "$new" "$migrated"
    cat "$RUN/fz.fail" 2>/dev/null
    rm -f "$RUN/fz.fail" 2>/dev/null
    ;;

  uninstall)
    p=$2
    out=$(pm uninstall --user 0 "$p" 2>&1)
    log "uninstall $p -> $out"
    echo "$out"
    ;;

  *)
    echo "用法: $0 {list [all]|list-sys <分类>|state <pkg>|boot <pkg> on|off|bg <pkg> allow|restrict|bucket <pkg> 5|10|20|30|40|45|50|freeze <pkg> on|off|wl <pkg> on|off|getfreezemode|freezemode disable|hide|suspend|reset <范围>|reset-one <pkg>|uninstall <pkg>|logmsg <文本>}"
    ;;
esac