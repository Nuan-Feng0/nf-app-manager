#!/system/bin/sh
# Magisk 安装时自动 source 本脚本（在所有文件解压、默认权限 0644 之后执行）。
# busybox httpd 执行 cgi-bin 下的 CGI 要求可执行位，不补的话页面能开、所有 API 都 404。
chmod 0755 "$MODPATH/webroot/cgi-bin/api" 2>/dev/null
ui_print "- CGI 权限：0755"
