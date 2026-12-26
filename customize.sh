#!/system/bin/sh
# Magisk 安装时自动 source 本脚本（在所有文件解压、默认权限 0644 之后执行）。
# busybox httpd 执行 cgi-bin 下的 CGI 要求可执行位，不补的话页面能开、所有 API 都 404。
chmod 0755 "$MODPATH/webroot/cgi-bin/api" 2>/dev/null
ui_print "- CGI 权限：0755"

# 装模块时顺带装配套 Hook APK（NF分身多开补丁，供 LSPosed/Xposed 加载；已装则覆盖升级）
if [ -f "$MODPATH/bin/NFHook.apk" ]; then
  _ho=$(pm install -r "$MODPATH/bin/NFHook.apk" 2>&1 | tail -1)
  ui_print "- 配套 Hook APK（NF分身多开补丁）：${_ho:-已尝试安装}"
  ui_print "  启用：LSPosed 管理器里给 NF分身多开补丁 勾「系统框架」作用域后重启"
else
  ui_print "- 未找到 bin/NFHook.apk，跳过 Hook APK 安装"
fi
