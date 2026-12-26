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
[ -d "$RUN" ] || { mkdir -p "$RUN" 2>/dev/null; chmod 700 "$RUN" 2>/dev/null; }
[ -d "$DATA" ] || { mkdir -p "$DATA" 2>/dev/null; chmod 700 "$DATA" 2>/dev/null; }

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
  # v1.19：-u 一并匹配被冻结(隐藏/暂停/停用)而暂时从 pm list packages 消失的第三方应用
  pm list packages -3 -u 2>/dev/null | grep -qxF "package:$_p" && { printf 'user%s\n' "$T"; return 0; }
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

# ---- 共享缓存：一次 dumpsys package / dumpsys appops，长 TTL（600 秒）+ 包列表签名变化才重建 ----
PKGC=$RUN/pkg.cache
APPC=$RUN/appops.cache
BUCK=$RUN/bucket.cache
STAMP=$RUN/cache.stamp
CACHE_TTL=600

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
  # 调用参数 quick：只查 TTL（给 spaces 用，不再重复跑 pm list packages）；默认还要比对包列表签名
  if [ -s "$PKGC" ] && [ -s "$APPC" ] && [ -f "$BUCK" ]; then
    st=$(cat "$STAMP" 2>/dev/null)
    now=$(date +%s)
    if [ -n "$st" ] && [ $((now - st)) -lt "$CACHE_TTL" ] && [ $((now - st)) -ge 0 ]; then
      if [ "$1" = "quick" ]; then return 0; fi
      # 包列表签名用 -u：包含被冻结(隐藏)的应用，冻结/解冻不会让签名变化触发整份重建；安装/卸载会变化
      _sig=$(pm list packages -u 2>/dev/null | md5sum 2>/dev/null | cut -d' ' -f1)
      _oldsig=$(cat "$RUN/pkg.sig" 2>/dev/null)
      if [ -n "$_sig" ] && [ "$_sig" = "$_oldsig" ]; then
        return 0
      fi
    fi
  fi
  build_cache
  pm list packages -u 2>/dev/null | md5sum 2>/dev/null | cut -d' ' -f1 > "$RUN/pkg.sig" 2>/dev/null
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

# ---- v1.19：单包增量更新缓存（操作后不再整份作废缓存，下次 list 不必冷重建）----
cache_touch() {
  date +%s > "$STAMP" 2>/dev/null
}
# cache_patch_pkg <pkg> [1|0|auto]：重算该包的 ver/boot/off 行，dis 行按参数写入（auto=保留原值）
# 注意：不改 $STAMP 的时间，避免每次操作都把整份缓存的 TTL 续期
cache_patch_pkg() {
  _cp=$1; _cd=${2:-auto}
  [ -s "$PKGC" ] || return 0
  _pf=$(pkg_fields "$_cp")
  _pv=$(printf '%s\n' "$_pf" | sed -n 's/^ver=//p' | head -1)
  _pb=$(printf '%s\n' "$_pf" | sed -n 's/^boot=//p' | head -1)
  _po=$(printf '%s\n' "$_pf" | sed -n 's/^off=//p' | head -1)
  _keep=$($BB_AWK -F'\t' -v p="$_cp" '$1=="dis" && $2==p { print 1; exit }' "$PKGC" 2>/dev/null)
  $BB_AWK -F'\t' -v p="$_cp" '$2 != p' "$PKGC" > "$PKGC.tmp" 2>/dev/null || return 0
  [ -n "$_pv" ] && printf 'ver\t%s\t%s\n' "$_cp" "$_pv" >> "$PKGC.tmp"
  if [ -n "$_pb" ]; then
    for _c in $_pb; do printf 'boot\t%s\t%s\n' "$_cp" "$_c" >> "$PKGC.tmp"; done
  fi
  if [ -n "$_po" ]; then
    for _c in $_po; do printf 'off\t%s\t%s\n' "$_cp" "$_c" >> "$PKGC.tmp"; done
  fi
  case "$_cd" in
    1) _add=1 ;;
    0) _add=0 ;;
    *) _add="${_keep:-0}" ;;
  esac
  [ "$_add" = "1" ] && printf 'dis\t%s\n' "$_cp" >> "$PKGC.tmp"
  mv -f "$PKGC.tmp" "$PKGC" 2>/dev/null
}
# cache_patch_appops <pkg> <ignore|default|allow>
cache_patch_appops() {
  [ -s "$APPC" ] || return 0
  $BB_AWK -F'\t' -v p="$1" '$1 != p' "$APPC" > "$APPC.tmp" 2>/dev/null || return 0
  printf '%s\t%s\n' "$1" "$2" >> "$APPC.tmp"
  mv -f "$APPC.tmp" "$APPC" 2>/dev/null
}
# cache_patch_bucket <pkg> <bucket>
cache_patch_bucket() {
  [ -s "$BUCK" ] || return 0
  $BB_AWK -F'\t' -v p="$1" '$1 != p' "$BUCK" > "$BUCK.tmp" 2>/dev/null || return 0
  printf '%s\t%s\n' "$1" "$2" >> "$BUCK.tmp"
  mv -f "$BUCK.tmp" "$BUCK" 2>/dev/null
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
    pm list packages -3 2>/dev/null | sed 's/^package://' | sort -u >"$RUN/pkgs.t"
    _ulist=$(pm list packages -3 -u 2>/dev/null | sed 's/^package://' | sort -u)
  else
    pm list packages -s 2>/dev/null | sed 's/^package://' | sort -u >"$RUN/pkgs.t"
    _ulist=$(pm list packages -s -u 2>/dev/null | sed 's/^package://' | sort -u)
  fi
  # v1.19 修复：被冻结（隐藏/暂停/停用）的应用会从 pm list packages 消失；用缓存里的 dis 表 + -u 列表把已安装但被隐藏的补回列表
  if [ -s "$PKGC" ] && [ -n "$_ulist" ]; then
    printf '%s\n' "$_ulist" > "$RUN/pkgs.u"
    $BB_AWK -F'\t' 'NR==FNR { if ($1=="dis") D[$2]=1; next } ($0 in D) { print }' "$PKGC" "$RUN/pkgs.u" >> "$RUN/pkgs.t" 2>/dev/null
    sort -u "$RUN/pkgs.t" > "$RUN/pkgs.t2" 2>/dev/null && mv -f "$RUN/pkgs.t2" "$RUN/pkgs.t"
    rm -f "$RUN/pkgs.u" 2>/dev/null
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

# ================= v1.15 新增：监控/轮询回收配置、XP/LS 检测、分身空间 =================
MON_CONF=$DATA/monitor.conf
SPACES_NAME=$DATA/spaces.tsv
SPACES_DISP=$DATA/spaces.disp
LAUNCHER_TSV=$DATA/launcher.tsv
OV_SIZE=640x360/160

# ---- 监控 / 轮询回收参数（看门狗、服务轮询心跳、空闲回收）----
# 默认值 = 1.14 的既有行为：看门狗开启、页面每 10 秒心跳、看门狗每 5 秒检查、空闲 45 秒起算（连续 3 次，约 55~60 秒回收）
MON_EN=1; MON_POLL=10; MON_WD=5; MON_IDLE=45
mon_load() {
  MON_EN=1; MON_POLL=10; MON_WD=5; MON_IDLE=45
  [ -r "$MON_CONF" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      enabled)  case "$v" in 0|1) MON_EN=$v ;; esac ;;
      poll)     case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -ge 5 ] && [ "$v" -le 120 ] && MON_POLL=$v ;; esac ;;
      watchdog) case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -ge 5 ] && [ "$v" -le 300 ] && MON_WD=$v ;; esac ;;
      idle)     case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -ge 10 ] && [ "$v" -le 3600 ] && MON_IDLE=$v ;; esac ;;
    esac
  done < "$MON_CONF" 2>/dev/null
}
mon_save() {
  mkdir -p "$DATA" 2>/dev/null
  printf 'enabled=%s\npoll=%s\nwatchdog=%s\nidle=%s\n' "$1" "$2" "$3" "$4" > "$MON_CONF.tmp" 2>/dev/null
  mv -f "$MON_CONF.tmp" "$MON_CONF" 2>/dev/null
  chmod 600 "$MON_CONF" 2>/dev/null
}
num_strip() { # 去前导 0，空当 0
  _ns=$(printf '%s' "$1" | sed 's/^0*//')
  [ -n "$_ns" ] || _ns=0
  printf '%s' "$_ns"
}
cmd_setmonitor() {
  _en=$1; _poll=$(num_strip "$2"); _wd=$(num_strip "$3"); _idle=$(num_strip "$4")
  case "$_en" in 0|1) ;; *) echo "ERR 启用看门狗参数无效"; return 0 ;; esac
  case "$2" in ''|*[!0-9]*) echo "ERR 服务轮询间隔需为数字"; return 0 ;; esac
  case "$3" in ''|*[!0-9]*) echo "ERR 看门狗检查间隔需为数字"; return 0 ;; esac
  case "$4" in ''|*[!0-9]*) echo "ERR 空闲回收阈值需为数字"; return 0 ;; esac
  [ "$_poll" -ge 5 ] && [ "$_poll" -le 120 ] || { echo "ERR 服务轮询间隔需在 5–120 秒"; return 0; }
  [ "$_wd" -ge 5 ] && [ "$_wd" -le 300 ] || { echo "ERR 看门狗检查间隔需在 5–300 秒"; return 0; }
  [ "$_idle" -ge 10 ] && [ "$_idle" -le 3600 ] || { echo "ERR 空闲回收阈值需在 10–3600 秒"; return 0; }
  mon_save "$_en" "$_poll" "$_wd" "$_idle"
  log "monitor enabled=$_en poll=$_poll watchdog=$_wd idle=$_idle"
  printf 'ok\t%s\t%s\t%s\t%s\n' "$_en" "$_poll" "$_wd" "$_idle"
}

# ---- XP / LSPosed 模块连接状态（真实检测：扫 /proc 命令行里是否有运行中的框架/守护进程）----
# ---- 配套 Hook（NF分身多开补丁）：/data/system/nf_hook.state 心跳 + persist.sys.nf_hook.users 白名单 ----
HOOK_USERS_PROP=persist.sys.nf_hook.users
HOOK_STATE_FILE=/data/system/nf_hook.state
hook_users_add() { # uid：把非当前用户加入 Hook 可见白名单（isUserVisible 返回 true）
  case "$1" in ''|*[!0-9]*) return 0 ;; esac
  _cur=$(getprop "$HOOK_USERS_PROP" 2>/dev/null | tr -d ' ')
  case ",$_cur," in
    *",$1,"*) return 0 ;;
  esac
  if [ -n "$_cur" ]; then setprop "$HOOK_USERS_PROP" "$_cur,$1" 2>/dev/null
  else setprop "$HOOK_USERS_PROP" "$1" 2>/dev/null; fi
}
hook_users_del() { # uid：从白名单移除
  case "$1" in ''|*[!0-9]*) return 0 ;; esac
  _cur=$(getprop "$HOOK_USERS_PROP" 2>/dev/null | tr -d ' ')
  [ -n "$_cur" ] || return 0
  _new=$(printf '%s' "$_cur" | $BB_AWK -v d="$1" 'BEGIN{RS=","; n=0} { if ($0 != "" && $0 != d) { printf "%s%s", (n++ ? "," : ""), $0 } }')
  if [ -n "$_new" ]; then setprop "$HOOK_USERS_PROP" "$_new" 2>/dev/null
  else setprop "$HOOK_USERS_PROP" "" 2>/dev/null; fi
}
hook_state() { # 输出 hook=1;ver=..;pid=..;clone=..;visible=.. 或 hook=0（心跳须为本次开机后、PID 仍是 system_server）
  [ -f "$HOOK_STATE_FILE" ] || { printf 'hook=0'; return 0; }
  _s=$(tr -d '\r\n' < "$HOOK_STATE_FILE" 2>/dev/null)
  _pid=$(printf '%s' "$_s" | tr ';' '\n' | sed -n 's/^pid=//p' | head -1)
  _ts=$(printf '%s' "$_s" | tr ';' '\n' | sed -n 's/^ts=//p' | head -1)
  _ver=$(printf '%s' "$_s" | tr ';' '\n' | sed -n 's/^ver=//p' | head -1)
  _clone=$(printf '%s' "$_s" | tr ';' '\n' | sed -n 's/^clone=//p' | head -1)
  _vis=$(printf '%s' "$_s" | tr ';' '\n' | sed -n 's/^visible=//p' | head -1)
  case "$_pid" in ''|*[!0-9]*) printf 'hook=0'; return 0 ;; esac
  [ -d "/proc/$_pid" ] || { printf 'hook=0'; return 0; }
  _nm=$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)
  case "$_nm" in *system_server*) : ;; *) printf 'hook=0'; return 0 ;; esac
  _now=$(date +%s 2>/dev/null | tr -dc '0-9'); _up=$($BB_AWK '{print int($1)}' /proc/uptime 2>/dev/null)
  if [ -n "$_now" ] && [ -n "$_up" ] && [ -n "$_ts" ]; then
    _boot=$((_now - _up))
    [ "$_ts" -ge "$((_boot - 10))" ] || { printf 'hook=0'; return 0; }
  fi
  printf 'hook=1;ver=%s;pid=%s;clone=%s;visible=%s' "${_ver:-?}" "$_pid" "${_clone:-0}" "${_vis:-0}"
}

module_state() {
  _lsp=0; _xp=0; _xplabel=""
  for _d in /proc/[0-9]*; do
    _p=${_d#/proc/}
    [ "$_p" = "$$" ] && continue
    [ "$_p" = "$PPID" ] && continue
    _c=""
    read -r _c 2>/dev/null < "$_d/cmdline"
    [ -n "$_c" ] || continue
    case "$_c" in *appmgr*) continue ;; esac
    case "$_c" in
      lspd|lspd\ *|*/lspd|*/lspd\ *|*zygisk_lsposed*|*org.lsposed.lspd*) _lsp=1 ;;
      *zygisk_vector*|*org.matrix.vector*) _xp=1; [ -n "$_xplabel" ] || _xplabel=Vector ;;
      *de.robv.android.xposed*|*XposedBridge*) _xp=1; [ -n "$_xplabel" ] || _xplabel=Xposed ;;
    esac
  done
  _hk=$(hook_state)
  if [ "$_lsp" = 1 ]; then printf 'lsp\t1\tLSPosed\t%s\n' "$_hk"; return 0; fi
  if [ "$_xp" = 1 ]; then printf 'xp\t1\t%s\t%s\n' "${_xplabel:-Xposed}" "$_hk"; return 0; fi
  if [ -r /system/framework/XposedBridge.jar ]; then printf 'xp\t1\tXposed\t%s\n' "$_hk"; return 0; fi
  printf 'none\t0\t\t%s\n' "$_hk"
}

# ---- 分身空间：主空间/桌面入口目录 ----
launcher_ensure() { # 维护 $LAUNCHER_TSV（包名<TAB>pkg/cls）；包集合变化或缺失时重建（v1.19：60 秒内复用上次结果，不重复 pm list packages）
  _lts="$RUN/launcher.chk"
  if [ -s "$LAUNCHER_TSV" ] && sp_cache_fresh "$_lts" 60; then return 0; fi
  _snap=$DATA/launcher.pkgs
  pm list packages 2>/dev/null | sed 's/^package://' | sort -u > "$RUN/launcher.pkgs" 2>/dev/null
  _need=0
  [ -s "$LAUNCHER_TSV" ] || _need=1
  if [ "$_need" = 0 ]; then
    cmp -s "$RUN/launcher.pkgs" "$_snap" 2>/dev/null || _need=1
  fi
  if [ "$_need" = 1 ] && [ -f "$BASE/bin/AppLauncher.dex" ]; then
    _app=$(command -v app_process 2>/dev/null); [ -n "$_app" ] || _app=/system/bin/app_process
    "$_app" -Djava.class.path="$BASE/bin/AppLauncher.dex" /system/bin com.nf.appmgr.AppLauncher "$RUN/launcher.new" >/dev/null 2>&1
    if [ -s "$RUN/launcher.new" ]; then
      mv -f "$RUN/launcher.new" "$LAUNCHER_TSV" 2>/dev/null
      chmod 600 "$LAUNCHER_TSV" 2>/dev/null
      cp -f "$RUN/launcher.pkgs" "$_snap" 2>/dev/null
    fi
    rm -f "$RUN/launcher.new" 2>/dev/null
  fi
  rm -f "$RUN/launcher.pkgs" 2>/dev/null
  [ -s "$LAUNCHER_TSV" ] && date +%s > "$_lts" 2>/dev/null
}

sp_uid_valid() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  dumpsys user 2>/dev/null | grep -qF "UserInfo{$1:"
}
sp_user_state() { # uid -> RUNNING_UNLOCKED / RUNNING_LOCKED / STOPPED / ""
  dumpsys user 2>/dev/null | $BB_AWK -v u="$1" '
    index($0, "UserInfo{" u ":") == 3 { on=1; next }
    on && /^    State: / { sub(/^    State: /, ""); print; exit }
    on && index($0, "UserInfo{") == 3 { exit }
  '
}
sp_user_running() {
  case "$(sp_user_state "$1")" in RUNNING*) return 0 ;; *) return 1 ;; esac
}
sp_pkg_installed() {
  pm list packages --user "$1" 2>/dev/null | grep -qxF "package:$2"
}
# v1.19：按用户缓存已安装包列表（120 秒），spaces 不再每次对每个分身用户跑 pm list packages
sp_cache_fresh() { # <时间戳文件> <秒> -> 0 新鲜
  _cf_ts=$(cat "$1" 2>/dev/null)
  case "$_cf_ts" in ''|*[!0-9]*) return 1 ;; esac
  _cf_now=$(date +%s)
  [ $((_cf_now - _cf_ts)) -lt "$2" ] && [ $((_cf_now - _cf_ts)) -ge 0 ]
}
sp_main_cache_drop() { # 主空间包列表 / 桌面入口检查缓存失效（主空间安装或卸载应用后调用）
  rm -f "$RUN/sp.u0.list" "$RUN/sp.u0.ts" "$RUN/sp.u3.list" "$RUN/sp.u3.ts" "$RUN/launcher.chk" 2>/dev/null
}
sp_user_pkgs_cached() { # uid -> 每行一个包名
  _cpf="$RUN/usp.$1"; _tsf="$RUN/usp.$1.ts"
  if [ -f "$_cpf" ] && sp_cache_fresh "$_tsf" 120; then
    cat "$_cpf"; return 0
  fi
  pm list packages --user "$1" 2>/dev/null | sed -n 's/^package://p' > "$_cpf.tmp" 2>/dev/null
  mv -f "$_cpf.tmp" "$_cpf" 2>/dev/null
  date +%s > "$_tsf" 2>/dev/null
  cat "$_cpf" 2>/dev/null
}
sp_user_pkgs_drop() {
  rm -f "$RUN/usp.$1" "$RUN/usp.$1.ts" 2>/dev/null
}
# 创建分身空间时自动清理：把该新用户下所有「带桌面入口的系统应用」全部 pm uninstall --user（只影响新用户，可 install-existing 装回）
# 候选 = launcher.tsv（主空间有桌面入口的包）∪ 该用户实时桌面入口（cmd package query-activities --user），只取系统包
# 新建用户后系统默认包可能稍晚才就位，所以多轮扫到没有新可删为止（最多 6 轮）
# 无桌面入口的核心组件（SystemUI / PermissionController / WebView / providers 等）不在候选内，不会被动
space_purge_sys_apps() { # uid -> 输出已卸载包名（空格分隔）并写日志
  _u=$1; _rm=""
  _sys=$(pm list packages -s 2>/dev/null | sed -n 's/^package://p')
  launcher_ensure
  _round=0
  while [ "$_round" -lt 6 ]; do
    _round=$((_round + 1))
    _inst=$(pm list packages --user "$_u" 2>/dev/null | sed -n 's/^package://p')
    _c1=$(printf '%s\n' "$_inst" | $BB_AWK -v la="$LAUNCHER_TSV" '
      BEGIN { while ((getline l < la) > 0) { i = index(l, "\t"); if (i > 1) L[substr(l, 1, i - 1)] = 1 } }
      ($0 in L) { print }' 2>/dev/null)
    _c2=$(cmd package query-activities --user "$_u" --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null \
      | sed -n 's/^[[:space:]]*\([A-Za-z0-9._]*\)\/.*/\1/p')
    _cand=$(printf '%s\n%s\n' "$_c1" "$_c2" | sort -u)
    _got=0
    for _p in $_cand; do
      printf '%s\n' "$_sys" | grep -qxF "$_p" || continue
      sp_pkg_installed "$_u" "$_p" || continue
      pm uninstall --user "$_u" "$_p" >/dev/null 2>&1
      if ! sp_pkg_installed "$_u" "$_p"; then _rm="$_rm $_p"; _got=1; fi
    done
    [ "$_got" = 1 ] || break
    sleep 0.5
  done
  [ -n "$_rm" ] && log "space purge user $_u removed:$_rm"
  printf '%s' "$_rm"
}
sp_app_running() { # uid pkg -> 该用户下有该包进程在跑
  ps -A -o USER,NAME 2>/dev/null | $BB_AWK -v up="u$1_" -v p="$2" 'index($1, up) == 1 && ($2 == p || index($2, p ":") == 1) { f=1; exit } END { exit !f }'
}

# ---- 分身空间：模块管理的虚拟屏（overlay_display_devices，固定 4 块 640x360/160 的槽位池）----
# 重要：修改 overlay_display_devices 会让系统销毁并重建全部叠加屏（displayId 全变、上面的应用被移回主屏），
# 所以槽位池只在「从无到有」时一次性创建 4 块（spaces.disp 行：<slot>\t<uid>），后续增减空间只改映射文件，
# 不动系统设置；所有槽位释放后才置 null 收掉。槽位 k 对应系统里的 叠加视图 overlay:k。
OV_POOL=4
sp_disp_write() {
  _n=0
  [ -f "$SPACES_DISP" ] && _n=$(grep -c . "$SPACES_DISP" 2>/dev/null | tr -dc '0-9')
  [ -n "$_n" ] || _n=0
  if [ "$_n" -gt 0 ]; then
    _s=""
    _i=0
    while [ "$_i" -lt "$OV_POOL" ]; do
      [ -n "$_s" ] && _s="$_s;"
      _s="${_s}${OV_SIZE}"
      _i=$((_i + 1))
    done
    settings put global overlay_display_devices "$_s" >/dev/null 2>&1
  else
    settings put global overlay_display_devices null >/dev/null 2>&1
  fi
}
sp_disp_slot() { # uid -> 槽位号 或空
  [ -f "$SPACES_DISP" ] && $BB_AWK -F'\t' -v u="$1" '$2 == u { print $1; exit }' "$SPACES_DISP" 2>/dev/null
}
sp_disp_id() { # slot -> 当前 displayId（叠加视图 overlay:<slot>），未创建输出空
  dumpsys display 2>/dev/null | $BB_AWK -v s="(overlay:$1)" '
    /^  Display [0-9]+:/ { id=$2; sub(/:$/, "", id); next }
    index($0, "mPrimaryDisplayDevice=") && index($0, s) { print id; exit }
  '
}
sp_disp_remove() { # uid：只释放它的槽位；还有其它空间在用就把已分配的槽位文件重写，全部释放才置 null
  [ -f "$SPACES_DISP" ] || return 0
  $BB_AWK -F'\t' -v u="$1" '$2 != u' "$SPACES_DISP" > "$SPACES_DISP.tmp" 2>/dev/null
  if [ -s "$SPACES_DISP.tmp" ]; then
    mv -f "$SPACES_DISP.tmp" "$SPACES_DISP" 2>/dev/null
  else
    rm -f "$SPACES_DISP.tmp" "$SPACES_DISP" 2>/dev/null
    sp_disp_write
  fi
}
sp_ensure_display() { # uid -> 确保有一块分配给它的虚拟屏，输出 displayId；失败返回 1
  mkdir -p "$DATA" 2>/dev/null
  [ -f "$SPACES_DISP" ] || : > "$SPACES_DISP"
  _slot=$(sp_disp_slot "$1")
  if [ -z "$_slot" ]; then
    _slot=$($BB_AWK -F'\t' -v n="$OV_POOL" '
      BEGIN { for (i = 1; i <= n; i++) used[i] = 0 }
      $1 >= 1 && $1 <= n { used[$1 + 0] = 1 }
      END { for (i = 1; i <= n; i++) if (!used[i]) { print i; exit } }
    ' "$SPACES_DISP" 2>/dev/null)
    [ -n "$_slot" ] || return 2   # 槽位池已满
    _was=$(grep -c . "$SPACES_DISP" 2>/dev/null | tr -dc '0-9'); [ -n "$_was" ] || _was=0
    printf '%s\t%s\n' "$_slot" "$1" >> "$SPACES_DISP"
    chmod 600 "$SPACES_DISP" 2>/dev/null
    # 从无到有：一次性建满槽位池；池子已在则不碰系统设置（避免重建已有虚拟屏）
    if [ "$_was" = "0" ] || [ -z "$(sp_disp_id "$_slot")" ]; then
      sp_disp_write
    fi
  else
    [ -n "$(sp_disp_id "$_slot")" ] || sp_disp_write
  fi
  _i=0
  while [ "$_i" -lt 20 ]; do
    _did=$(sp_disp_id "$_slot")
    [ -n "$_did" ] && { printf '%s' "$_did"; return 0; }
    sleep 0.3
    _i=$((_i + 1))
  done
  return 1
}

sp_name_get() { # uid -> 输出 spaces.tsv 里记录的名称
  [ -f "$SPACES_NAME" ] && $BB_AWK -F'\t' -v u="$1" '$1 == u { print $2; exit }' "$SPACES_NAME" 2>/dev/null
}
sp_name_set() { # uid name
  mkdir -p "$DATA" 2>/dev/null
  if [ -f "$SPACES_NAME" ]; then
    $BB_AWK -F'\t' -v u="$1" '$1 != u' "$SPACES_NAME" > "$SPACES_NAME.tmp" 2>/dev/null
  else
    : > "$SPACES_NAME.tmp"
  fi
  printf '%s\t%s\n' "$1" "$2" >> "$SPACES_NAME.tmp"
  mv -f "$SPACES_NAME.tmp" "$SPACES_NAME" 2>/dev/null
  chmod 600 "$SPACES_NAME" 2>/dev/null
}

user_max() {
  _um=$(pm get-max-users 2>/dev/null | $BB_AWK -F': *' '/Maximum/{print $NF; exit}')
  case "$_um" in ''|*[!0-9]*) _um=0 ;; esac
  _up=$(getprop fw.max_users 2>/dev/null | tr -dc '0-9')
  [ -n "$_up" ] || _up=0
  [ "$_up" -gt "$_um" ] && _um=$_up
  [ "$_um" -ge 1 ] || _um=4
  printf '%s' "$_um"
}

sp_clean_name() {
  printf '%s' "$1" | tr -d '\t\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# ---- 分身空间：枚举（主空间 / Clone / 完整用户 + 应用 + 虚拟屏 + 运行实例）----
cmd_spaces() {
  # v1.19：主空间 / 分身用户的已安装包列表都做短缓存（120 秒），spaces 只查运行状态；recheck 强制刷新
  [ "$1" = "recheck" ] && sp_main_cache_drop
  launcher_ensure
  ensure_cache quick
  dumpsys user > "$RUN/sp.user" 2>/dev/null
  dumpsys activity activities > "$RUN/sp.act" 2>/dev/null
  _u0f="$RUN/sp.u0.list"; _u0ts="$RUN/sp.u0.ts"
  _u3f="$RUN/sp.u3.list"; _u3ts="$RUN/sp.u3.ts"
  if [ ! -s "$_u0f" ] || ! sp_cache_fresh "$_u0ts" 120; then
    pm list packages --user 0 2>/dev/null | sed -n 's/^package://p' | sort -u > "$_u0f.tmp" 2>/dev/null
    mv -f "$_u0f.tmp" "$_u0f" 2>/dev/null; date +%s > "$_u0ts" 2>/dev/null
  fi
  if [ ! -s "$_u3f" ] || ! sp_cache_fresh "$_u3ts" 120; then
    pm list packages -3 --user 0 2>/dev/null | sed -n 's/^package://p' > "$_u3f.tmp" 2>/dev/null
    mv -f "$_u3f.tmp" "$_u3f" 2>/dev/null; date +%s > "$_u3ts" 2>/dev/null
  fi
  : > "$RUN/sp.upkgs"
  _uids=$(grep -v '<removing>' "$RUN/sp.user" 2>/dev/null | sed -n 's/^  UserInfo{\([0-9][0-9]*\):.*/\1/p')
  for _u in $_uids; do
    [ "$_u" = "0" ] && continue
    sp_user_pkgs_cached "$_u" | $BB_AWK -v u="$_u" '{ print u "\t" $0 }' >> "$RUN/sp.upkgs"
  done
  U="$RUN/sp.user" ACT="$RUN/sp.act" SN="$SPACES_NAME" LA="$LAUNCHER_TSV" P0="$_u0f" U3="$_u3f" UP="$RUN/sp.upkgs" PC="$PKGC" $BB_AWK '
    BEGIN {
      cur = 0
      f = ENVIRON["U"]
      while ((getline l < f) > 0) {
        if (l ~ /^Current user:/) { s = l; sub(/^Current user: */, "", s); cur = s + 0; continue }
        if (l ~ /^  UserInfo\{/) {
          s = l; sub(/^  UserInfo\{/, "", s); sub(/\}.*/, "", s)
          id = s; sub(/:.*/, "", id)
          uid = id
          if (l ~ /<removing>/) continue   # 正在删除的用户不当作可用空间显示
          nm = s; sub(/^[^:]*:/, "", nm); sub(/:[^:]*$/, "", nm)
          uname[uid] = nm; uorder[nu++] = uid
          if (match(l, /serialNo=[0-9]+/)) usn[uid] = substr(l, RSTART + 9, RLENGTH - 9) + 0; else usn[uid] = 0
          continue
        }
        if (l ~ /^    Type: /) { s = l; sub(/^    Type: /, "", s); utype[uid] = s; continue }
        if (l ~ /^    State: /) { s = l; sub(/^    State: /, "", s); ustate[uid] = s; continue }
      }
      for (i = 0; i < nu; i++) {
        u = uorder[i]; t = utype[u]
        if (t ~ /full\.SYSTEM$/) { kind[u] = "main"; keep[nk++] = u }
        else if (t ~ /profile\.CLONE/) { kind[u] = "clone"; keep[nk++] = u }
        else if (t ~ /full\.SECONDARY/) { kind[u] = "full"; keep[nk++] = u }
      }
      # 主分身空间 = Clone 用户里最早创建的（serialNo 最小，并列取 uid 小）
      # 输出顺序：主空间 → 主分身空间 → 其余 Clone（uid 升序）→ 完整用户（uid 升序）
      prim = -1
      for (i = 0; i < nu; i++) {
        u = uorder[i]
        if (kind[u] != "clone") continue
        if (prim == -1 || usn[u] < usn[prim] || (usn[u] == usn[prim] && (u + 0) < (prim + 0))) prim = u
      }
      no = 0
      for (i = 0; i < nu; i++) { u = uorder[i]; if (kind[u] == "main") order[no++] = u }
      if (prim != -1) order[no++] = prim
      for (i = 0; i < nu; i++) { u = uorder[i]; if (kind[u] == "clone" && u != prim) order[no++] = u }
      for (i = 0; i < nu; i++) { u = uorder[i]; if (kind[u] == "full") order[no++] = u }
      f = ENVIRON["SN"]
      while ((getline l < f) > 0) {
        i = index(l, "\t"); if (i > 1) sname[substr(l, 1, i-1)] = substr(l, i+1)
      }
      f = ENVIRON["LA"]
      while ((getline l < f) > 0) {
        i = index(l, "\t"); if (i < 2) continue
        p = substr(l, 1, i-1); cp = substr(l, i+1)
        if (!(p in cat)) { cat[p] = 1; comp[p] = cp; catOrder[nc++] = p }
      }
      f = ENVIRON["P0"]
      while ((getline l < f) > 0) { if (l != "") { in0[l] = 1; tot0++ } }
      f = ENVIRON["U3"]
      while ((getline l < f) > 0) { if (l != "") user3[l] = 1 }
      f = ENVIRON["PC"]
      while ((getline l < f) > 0) {
        split(l, a, "\t")
        if (a[1] == "ver" && a[2] != "") ver[a[2]] = a[3]
      }
      f = ENVIRON["UP"]
      while ((getline l < f) > 0) {
        i = index(l, "\t"); if (i > 1) upkgs[substr(l, 1, i-1), substr(l, i+1)] = 1
      }
      did = ""
      f = ENVIRON["ACT"]
      while ((getline l < f) > 0) {
        if (l ~ /^Display #[0-9]+ /) { s = l; sub(/^Display #/, "", s); sub(/ .*/, "", s); did = s; continue }
        if (l ~ /^[ \t]*\* Task\{/) {
          if (l !~ / visible=true( |$)/) continue
          uid = ""; pkg = ""
          nf = split(l, fl, /[ \t]+/)
          for (i = 1; i <= nf; i++) {
            if (fl[i] ~ /^A=/) { x = fl[i]; sub(/^A=/, "", x); sub(/^[0-9]+:/, "", x); pkg = x }
            else if (fl[i] ~ /^U=/) { uid = substr(fl[i], 3) }
          }
          if (uid != "" && pkg != "" && !((uid, pkg) in run)) run[uid, pkg] = did
        }
      }
      ul = 0
      for (p in cat) if (p in user3) ul++
      ig = tot0 - nc; if (ig < 0) ig = 0
      print "@@META"
      print "launcher=" nc
      print "userlauncher=" ul
      print "syslauncher=" (nc - ul)
      print "ignored=" ig
      print "@@END"
      for (i = 0; i < no; i++) {
        u = order[i]
        print "@@SPACE " u
        nm = (u in sname) ? sname[u] : (u == 0 ? "主空间" : ((uname[u] == "" || uname[u] == "null") ? "" : uname[u]))
        if (u != 0 && (nm == "" || nm ~ /^user[0-9]+$/)) nm = (u == prim ? ("主分身空间" u) : ("分身空间" u))
        print "name=" nm
        print "primary=" ((u == prim) ? 1 : 0)
        print "type=" kind[u]
        print "running=" ((ustate[u] ~ /^RUNNING/) ? 1 : 0)
        print "current=" ((u == cur) ? 1 : 0)
        print "screen=0"   # v1.18 起应用以自由窗口启动，不再分配虚拟屏
        for (j = 0; j < nc; j++) {
          p = catOrder[j]
          if (u != 0 && !((u, p) in upkgs)) continue
          print "@@APP " p
          if ((u, p) in run) { print "run=1"; print "disp=" run[u, p] }
          else { print "run=0"; print "disp=0" }
          print "@@END"
        }
        print "@@END"
      }
      for (j = 0; j < nc; j++) {
        p = catOrder[j]
        print "@@CAT " p
        print "kind=" ((p in user3) ? "user" : "system")
        print "comp=" comp[p]
        print "ver=" ver[p]
        print "@@END"
      }
    }
  ' 2>/dev/null
  rm -f "$RUN/sp.user" "$RUN/sp.act" "$RUN/sp.upkgs" 2>/dev/null
}

# ---- 分身空间：新建 / 重命名 / 删除 / 启停 / 应用安装卸载启停 ----
space_create() {
  _name=$(sp_clean_name "$1"); _type=$2; _pkgs=$3
  case "$_type" in clone|full) ;; *) echo "ERR 无效的空间类型"; return 0 ;; esac
  _max=$(user_max)
  _cnt=$(dumpsys user 2>/dev/null | grep -c 'UserInfo{')
  if [ "$_cnt" -ge "$_max" ]; then
    _newmax=$((_cnt + 4))
    setprop fw.max_users "$_newmax" 2>/dev/null
    _max=$(user_max)
    if [ "$_cnt" -ge "$_max" ]; then
      log "space create $_type $_name 失败：用户数已达上限（$_cnt/$_max）"
      echo "ERR 用户数已达系统上限（$_cnt/$_max），提高 fw.max_users 未生效"
      return 0
    fi
  fi
  if [ "$_type" = "clone" ]; then
    _out=$(pm create-user --profileOf 0 --user-type android.os.usertype.profile.CLONE "$_name" 2>&1)
  else
    _out=$(pm create-user --profileOf 0 "$_name" 2>&1)
  fi
  _id=$(printf '%s\n' "$_out" | sed -n 's/^Success: created user id \([0-9][0-9]*\).*/\1/p' | head -1)
  if [ -z "$_id" ]; then
    _msg=$(printf '%s\n' "$_out" | $BB_AWK '
      /Cannot add more profiles/ { sub(/^.*ServiceSpecificException: */, ""); print; exit }
      /^Error: / && !/couldn.t create User/ { sub(/^Error: */, ""); print; exit }
      { if (first == "") first = $0 }
      END { if (first != "") print first }' | head -1)
    log "space create $_type $_name 失败：$_msg"
    echo "ERR 创建失败：${_msg:-未知错误}"
    return 0
  fi
  if [ -z "$_name" ]; then
    if [ "$_type" = "clone" ]; then
      _nclone=$(dumpsys user 2>/dev/null | $BB_AWK '/^  UserInfo\{/ { cur = $0; next } /^    Type: / { if (cur !~ /<removing>/ && $0 ~ /profile\.CLONE/) n++ } END { print n + 0 }')
      if [ "$_nclone" -le 1 ]; then _name="主分身空间$_id"; else _name="分身空间$_id"; fi
    else
      _name="分身空间$_id"
    fi
  fi
  pm rename-user "$_id" "$_name" >/dev/null 2>&1
  sp_name_set "$_id" "$_name"
  # 自动清理新空间里无用的桌面级系统应用（计算器 / SIM 工具 / 录音机 / 时钟等；只影响该新用户）
  _purged=$(space_purge_sys_apps "$_id")
  _fail=""
  if [ -n "$_pkgs" ]; then
    _oldifs=$IFS; IFS=','
    for _p in $_pkgs; do
      [ -n "$_p" ] || continue
      case "$_p" in *[!A-Za-z0-9._]*) continue ;; esac
      cmd package install-existing --user "$_id" "$_p" >/dev/null 2>&1
      sp_pkg_installed "$_id" "$_p" || _fail="$_fail $_p"
    done
    IFS=$_oldifs
  fi
  sp_user_pkgs_drop "$_id"
  if [ -n "$_fail" ]; then
    log "space create user $_id ($_type $_name) 初始应用失败：$_fail"
    echo "ERR 已创建 user $_id，但初始应用安装失败：$_fail"
  else
    log "space create user $_id ($_type $_name) apps=[$_pkgs]"
    printf 'ok\t%s\n' "$_id"
  fi
}

space_rename() {
  _uid=$1; _name=$(sp_clean_name "$2")
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  [ "$_uid" = "0" ] && { echo "ERR 主空间不可重命名"; return 0; }
  [ -n "$_name" ] || { echo "ERR 空间名称不能为空"; return 0; }
  sp_name_set "$_uid" "$_name"
  _out=$(pm rename-user "$_uid" "$_name" 2>&1)
  log "space rename $_uid -> $_name"
  echo ok
}

# 删除分身空间后维护主分身空间默认名：最老的 Clone 用户若是「分身空间<uid>」默认名 → 改成「主分身空间<uid>」；
# 不再是最老 Clone 的用户若是「主分身空间<uid>」→ 改回「分身空间<uid>」。只改自动默认名，自定义名不动。
sp_promote_primary_clone() {
  _uf="$RUN/sp.promote"
  dumpsys user > "$_uf" 2>/dev/null
  _prim=$($BB_AWK '
    /^  UserInfo\{/ {
      s = $0; sub(/^  UserInfo\{/, "", s); cur = s; sub(/:.*/, "", cur)
      if ($0 ~ /<removing>/) { cur = ""; next }
      sn[cur] = 0
      if (match($0, /serialNo=[0-9]+/)) sn[cur] = substr($0, RSTART + 9, RLENGTH - 9) + 0
      order[++n] = cur; next
    }
    /^    Type: / {
      s = $0; sub(/^    Type: /, "", s)
      if (cur != "" && s ~ /profile\.CLONE/) clone[cur] = 1
      next
    }
    END {
      prim = ""
      for (i = 1; i <= n; i++) {
        u = order[i]
        if (!(u in clone)) continue
        if (prim == "" || sn[u] < sn[prim] || (sn[u] == sn[prim] && (u + 0) < (prim + 0))) prim = u
      }
      if (prim != "") print prim
    }' "$_uf" 2>/dev/null)
  _clones=$($BB_AWK '
    /^  UserInfo\{/ { s = $0; sub(/^  UserInfo\{/, "", s); cur = s; sub(/:.*/, "", cur); if ($0 ~ /<removing>/) cur = ""; next }
    /^    Type: / { if (cur != "" && $0 ~ /profile\.CLONE/) print cur }
  ' "$_uf" 2>/dev/null)
  if [ -n "$_prim" ] && [ -n "$_clones" ]; then
    for _u in $_clones; do
      _cn=$(sp_name_get "$_u")
      [ -n "$_cn" ] || _cn=$($BB_AWK -v u="$_u" 'index($0, "UserInfo{" u ":") == 3 { s = $0; sub(/^  UserInfo\{[0-9]+:/, "", s); sub(/:.*/, "", s); print; exit }' "$_uf" 2>/dev/null)
      _nn=""
      if [ "$_u" = "$_prim" ]; then
        case "$_cn" in "分身空间$_u"|"分身$_u"|"") _nn="主分身空间$_u" ;; esac
      else
        case "$_cn" in "主分身空间$_u"|"分身$_u"|"") _nn="分身空间$_u" ;; esac
      fi
      if [ -n "$_nn" ] && [ "$_nn" != "$_cn" ]; then
        pm rename-user "$_u" "$_nn" >/dev/null 2>&1
        sp_name_set "$_u" "$_nn"
        log "space promote user $_u: $_cn -> $_nn"
      fi
    done
  fi
  rm -f "$_uf" 2>/dev/null
}

space_delete() {
  _uid=$1
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  [ "$_uid" = "0" ] && { echo "ERR 主空间不可删除"; return 0; }
  _cur=$(am get-current-user 2>/dev/null | tr -dc '0-9'); [ -n "$_cur" ] || _cur=0
  [ "$_uid" = "$_cur" ] && { echo "ERR 当前用户空间不可删除"; return 0; }
  am stop-user -w "$_uid" >/dev/null 2>&1
  _out=$(pm remove-user "$_uid" 2>&1)
  _rm_ok=0
  case "$_out" in *Success*|*removed*) _rm_ok=1 ;; esac
  # pm remove-user 是异步清理：等 dumpsys user 里该用户消失或进入 <removing>（最多约 8 秒）
  _gone=0; _i=0
  while [ "$_i" -lt 26 ]; do
    if ! sp_uid_valid "$_uid"; then _gone=1; break; fi
    if dumpsys user 2>/dev/null | grep -F "UserInfo{$_uid:" | grep -q '<removing>'; then _gone=1; break; fi
    sleep 0.3
    _i=$((_i + 1))
  done
  if [ "$_rm_ok" != 1 ] || [ "$_gone" != 1 ]; then
    _m=$(printf '%s\n' "$_out" | grep -v '^$' | head -1)
    log "space delete $_uid 失败：$_m"
    echo "ERR 删除失败：${_m:-用户仍存在}"
    return 0
  fi
  if [ -f "$SPACES_NAME" ]; then
    $BB_AWK -F'\t' -v u="$_uid" '$1 != u' "$SPACES_NAME" > "$SPACES_NAME.tmp" 2>/dev/null
    if [ -s "$SPACES_NAME.tmp" ]; then mv -f "$SPACES_NAME.tmp" "$SPACES_NAME" 2>/dev/null; else rm -f "$SPACES_NAME.tmp" "$SPACES_NAME" 2>/dev/null; fi
  fi
  sp_disp_remove "$_uid"
  sp_user_pkgs_drop "$_uid"
  hook_users_del "$_uid"
  sp_promote_primary_clone
  log "space delete user $_uid"
  echo ok
}

space_start() {
  _uid=$1
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  _cur=$(am get-current-user 2>/dev/null | tr -dc '0-9'); [ -n "$_cur" ] || _cur=0
  if [ "$_uid" != "$_cur" ] && ! sp_user_running "$_uid"; then
    _out=$(am start-user -w "$_uid" 2>&1)
    if ! sp_user_running "$_uid"; then
      _m=$(printf '%s\n' "$_out" | grep -v '^$' | head -1)
      log "space start $_uid 失败：$_m"
      echo "ERR 启动空间失败：${_m:-用户未启动}"
      return 0
    fi
  fi
  [ "$_uid" != "$_cur" ] && hook_users_add "$_uid"
  log "space start user $_uid (freeform)"
  printf 'ok\t0\n'
}

space_stop() {
  _uid=$1
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  [ "$_uid" = "0" ] && { echo "ERR 主空间不可停止"; return 0; }
  _cur=$(am get-current-user 2>/dev/null | tr -dc '0-9'); [ -n "$_cur" ] || _cur=0
  [ "$_uid" = "$_cur" ] && { echo "ERR 当前用户空间不可停止"; return 0; }
  _utype=$(dumpsys user 2>/dev/null | $BB_AWK -v u="$_uid" 'index($0, "UserInfo{" u ":") == 3 { on = 1; next } on && /^    Type: / { sub(/^    Type: /, ""); print; exit } on && index($0, "UserInfo{") == 3 { exit }')
  case "$_utype" in
    *profile.CLONE*)
      log "space stop $_uid 跳过：Clone 分身空间随主空间运行，系统不允许整体停止"
      echo "ERR Clone 分身空间随主空间运行，系统不允许整体停止；可停止里面的应用，或直接删除空间"
      return 0 ;;
  esac
  _out=$(am stop-user -w "$_uid" 2>&1)
  if sp_user_running "$_uid"; then
    _m=$(printf '%s\n' "$_out" | grep -v '^$' | head -1)
    log "space stop $_uid 失败：$_m"
    echo "ERR 停止空间失败：${_m:-用户仍在运行}"
    return 0
  fi
  sp_disp_remove "$_uid"   # 清理旧版虚拟屏映射残留（v1.18 起启动应用改用自由窗口，不再建虚拟屏）
  hook_users_del "$_uid"
  log "space stop user $_uid"
  echo ok
}

space_app_install() {
  _uid=$1; _pkg=$2
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  [ "$_uid" = "0" ] && { echo "ERR 主空间应用请在「用户应用」页管理"; return 0; }
  case "$_pkg" in ''|*[!A-Za-z0-9._]*) echo "ERR bad package"; return 0 ;; esac
  launcher_ensure
  $BB_AWK -F'\t' -v p="$_pkg" '$1 == p { f=1; exit } END { exit !f }' "$LAUNCHER_TSV" 2>/dev/null || { echo "ERR 该应用没有桌面入口，不支持添加到分身空间"; return 0; }
  if sp_pkg_installed "$_uid" "$_pkg"; then echo ok; return 0; fi
  _out=$(cmd package install-existing --user "$_uid" "$_pkg" 2>&1)
  sp_user_pkgs_drop "$_uid"
  if sp_pkg_installed "$_uid" "$_pkg"; then
    log "space install $_pkg -> user $_uid"
    echo ok
  else
    _m=$(printf '%s\n' "$_out" | grep -v '^$' | tail -1)
    log "space install $_pkg -> user $_uid 失败：$_m"
    echo "ERR 安装失败：${_m:-未知错误}"
  fi
}

space_app_uninstall() {
  _uid=$1; _pkg=$2
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  case "$_pkg" in ''|*[!A-Za-z0-9._]*) echo "ERR bad package"; return 0 ;; esac
  _out=$(pm uninstall --user "$_uid" "$_pkg" 2>&1)
  sp_user_pkgs_drop "$_uid"
  if sp_pkg_installed "$_uid" "$_pkg"; then
    _m=$(printf '%s\n' "$_out" | grep -v '^$' | tail -1)
    log "space uninstall $_pkg from user $_uid 失败：$_m"
    echo "ERR 卸载失败：${_m:-未知错误}"
    return 0
  fi
  if [ "$_uid" = "0" ]; then sp_main_cache_drop; rm -f "$STAMP" 2>/dev/null; fi
  if [ "$_uid" = "0" ] && [ -s "$CHANGED" ]; then
    PKG="$_pkg" $BB_AWK -F'\t' '{ a=$2; sub(/\/.*/, "", a); if (a != ENVIRON["PKG"]) print }' "$CHANGED" > "$CHANGED.tmp" 2>/dev/null
    mv -f "$CHANGED.tmp" "$CHANGED" 2>/dev/null
    [ -s "$CHANGED" ] || rm -f "$CHANGED" 2>/dev/null
    rm -f "$STAMP" 2>/dev/null
  fi
  log "space uninstall $_pkg from user $_uid"
  echo ok
}

space_app_start() {
  _uid=$1; _pkg=$2
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  case "$_pkg" in ''|*[!A-Za-z0-9._]*) echo "ERR bad package"; return 0 ;; esac
  sp_pkg_installed "$_uid" "$_pkg" || { echo "ERR 该空间未安装此应用"; return 0; }
  _cur=$(am get-current-user 2>/dev/null | tr -dc '0-9'); [ -n "$_cur" ] || _cur=0
  if [ "$_uid" != "$_cur" ] && ! sp_user_running "$_uid"; then
    am start-user -w "$_uid" >/dev/null 2>&1
    if ! sp_user_running "$_uid"; then echo "ERR 启动空间失败：用户 $_uid 未启动"; return 0; fi
  fi
  launcher_ensure
  _comp=$($BB_AWK -F'\t' -v p="$_pkg" '$1 == p { print $2; exit }' "$LAUNCHER_TSV" 2>/dev/null)
  [ -n "$_comp" ] || { echo "ERR 该应用没有桌面入口，无法启动"; return 0; }
  # v1.18：改为像 Windows 窗口一样的自由窗口（freeform）直接显示在主屏，可直接触摸操作；不再建虚拟屏
  _ff=$(settings get global enable_freeform_support 2>/dev/null | tr -d ' \r\n')
  [ "$_ff" = "1" ] || settings put global enable_freeform_support 1 >/dev/null 2>&1
  if [ "$_uid" != "$_cur" ]; then hook_users_add "$_uid"; fi
  _ts=$(date +%s)
  _out=$(am start --user "$_uid" --windowingMode 5 -n "$_comp" 2>&1)
  _i=0; _run=0
  while [ "$_i" -lt 8 ]; do
    sleep 0.5
    if sp_app_running "$_uid" "$_pkg"; then _run=1; break; fi
    _i=$((_i + 1))
  done
  if [ "$_run" = 1 ]; then
    log "space app-start $_pkg user $_uid freeform -> running"
    printf 'ok\t0\n'
    return 0
  fi
  _nl=$(logcat -d -b system -t 400 -v epoch 2>/dev/null | $BB_AWK -v ts="$_ts" '$1 + 0 >= ts - 1 && /Can.t resume non-current user/ { print "1"; exit }')
  if [ "$_nl" = "1" ]; then
    log "space app-start $_pkg user $_uid freeform 失败：Can't resume non-current user（需要 XP/LS Hook）"
    echo "ERR 启动失败：系统限制非当前用户前台运行（Can't resume non-current user），需要 XP/LS Hook"
  else
    _m=$(printf '%s\n' "$_out" | grep -v '^Starting:' | grep -v '^$' | head -1)
    log "space app-start $_pkg user $_uid freeform 失败：${_m:-未运行}"
    echo "ERR 启动失败：${_m:-应用未运行（可能被系统拦截）}"
  fi
}

space_app_stop() {
  _uid=$1; _pkg=$2
  sp_uid_valid "$_uid" || { echo "ERR 用户不存在"; return 0; }
  case "$_pkg" in ''|*[!A-Za-z0-9._]*) echo "ERR bad package"; return 0 ;; esac
  am force-stop --user "$_uid" "$_pkg" >/dev/null 2>&1
  sleep 0.3
  if sp_app_running "$_uid" "$_pkg"; then
    log "space app-stop $_pkg user $_uid 未生效"
    echo "ERR 停止失败：进程仍在运行"
  else
    log "space app-stop $_pkg user $_uid"
    echo ok
  fi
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
    # v1.19：sysall = 系统应用 + 高危应用一次返回（页面「系统应用」页合并展示，省掉一次引擎启动）
    [ "$want" = "sysall" ] && want=""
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
    cache_patch_pkg "$p" auto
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
    cache_patch_appops "$p" "$val"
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
    cache_patch_bucket "$p" "$expb"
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
    if [ "$want" = "on" ]; then _cd_dis=1; else _cd_dis=0; fi
    cache_patch_pkg "$p" "$_cd_dis"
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
    # 白名单在 emit_list 时实时读取 deviceidle whitelist，缓存里不存该状态，无需改动缓存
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
    sp_main_cache_drop
    rm -f "$STAMP" 2>/dev/null
    log "uninstall $p -> $out"
    echo "$out"
    ;;

  modulestate)
    module_state
    ;;

  monitor)
    mon_load
    printf '%s\t%s\t%s\t%s\n' "$MON_EN" "$MON_POLL" "$MON_WD" "$MON_IDLE"
    ;;

  setmonitor)
    cmd_setmonitor "$2" "$3" "$4" "$5"
    ;;

  spaces)
    cmd_spaces "$2"
    ;;

  space-create)
    space_create "$2" "$3" "$4"
    ;;

  space-rename)
    space_rename "$2" "$3"
    ;;

  space-delete)
    space_delete "$2"
    ;;

  space-start)
    space_start "$2"
    ;;

  space-stop)
    space_stop "$2"
    ;;

  space-app-install)
    space_app_install "$2" "$3"
    ;;

  space-app-uninstall)
    space_app_uninstall "$2" "$3"
    ;;

  space-app-start)
    space_app_start "$2" "$3"
    ;;

  space-app-stop)
    space_app_stop "$2" "$3"
    ;;

  *)
    echo "用法: $0 {list [all]|list-sys <分类>|state <pkg>|boot <pkg> on|off|bg <pkg> allow|restrict|bucket <pkg> 5|10|20|30|40|45|50|freeze <pkg> on|off|wl <pkg> on|off|getfreezemode|freezemode disable|hide|suspend|reset <范围>|reset-one <pkg>|uninstall <pkg>|logmsg <文本>|modulestate|monitor|setmonitor <en> <poll> <wd> <idle>|spaces|space-create <名称> <clone|full> <pkgs>|space-rename <uid> <名称>|space-delete <uid>|space-start <uid>|space-stop <uid>|space-app-install <uid> <pkg>|space-app-uninstall <uid> <pkg>|space-app-start <uid> <pkg>|space-app-stop <uid> <pkg>}"
    ;;
esac