package com.nf.appmgr;

import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Looper;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStreamWriter;
import java.io.Writer;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;

/**
 * 读取主空间带桌面入口（ACTION_MAIN + CATEGORY_LAUNCHER）的应用，输出 UTF-8 TSV：包名<TAB>组件全名（pkg/cls）。
 * root 下由 app_process 运行；每个包只保留第一个匹配到的桌面入口 Activity。
 *
 * 用法：com.nf.appmgr.AppLauncher <输出文件>
 * 输出：DONE n=<条数>；失败输出 ERR <原因> 并退出非 0。
 */
public final class AppLauncher {
    public static void main(String[] args) {
        if (args.length < 1) {
            System.out.println("ERR usage: AppLauncher <outfile>");
            System.exit(1);
            return;
        }
        try {
            PackageManager pm = packageManager();
            Intent it = new Intent(Intent.ACTION_MAIN);
            it.addCategory(Intent.CATEGORY_LAUNCHER);
            int flags = PackageManager.MATCH_ALL | PackageManager.MATCH_DISABLED_COMPONENTS;
            TreeMap<String, String> out = new TreeMap<String, String>();
            List<ResolveInfo> list = null;
            try {
                list = pm.queryIntentActivities(it, flags);
            } catch (Throwable ignored) {}
            if (list != null) {
                for (ResolveInfo ri : list) {
                    if (ri == null || ri.activityInfo == null) continue;
                    String pkg = ri.activityInfo.packageName;
                    String cls = ri.activityInfo.name;
                    if (pkg == null || pkg.length() == 0 || cls == null || cls.length() == 0) continue;
                    if (!pkg.equals(clean(pkg)) || !cls.equals(clean(cls))) continue;
                    if (!out.containsKey(pkg)) out.put(pkg, pkg + "/" + cls);
                }
            }
            File dst = new File(args[0]);
            File parent = dst.getParentFile();
            if (parent != null && !parent.isDirectory() && !parent.mkdirs()) {
                throw new IllegalStateException("mkdirs failed");
            }
            File tmp = new File(dst.getPath() + ".tmp");
            Writer w = new OutputStreamWriter(new FileOutputStream(tmp), "UTF-8");
            try {
                for (Map.Entry<String, String> e : out.entrySet()) {
                    w.write(e.getKey());
                    w.write('\t');
                    w.write(e.getValue());
                    w.write('\n');
                }
            } finally {
                try { w.close(); } catch (Throwable ignored) {}
            }
            if (dst.exists() && !dst.delete()) throw new IllegalStateException("delete old launcher");
            if (!tmp.renameTo(dst)) throw new IllegalStateException("rename failed");
            System.out.println("DONE n=" + out.size());
            System.exit(0);
        } catch (Throwable t) {
            System.out.println("ERR " + brief(t));
            System.exit(2);
        }
    }

    /** app_process 没有现成 Application：借 ActivityThread 拿系统 Context（user 0）的 PackageManager。 */
    static PackageManager packageManager() throws Throwable {
        Looper.prepareMainLooper();
        Class<?> at = Class.forName("android.app.ActivityThread");
        Object thread = at.getMethod("systemMain").invoke(null);
        Context ctx = null;
        try {
            ctx = (Context) at.getMethod("getSystemContext").invoke(thread);
        } catch (Throwable ignored) {}
        if (ctx == null) ctx = (Context) at.getMethod("getApplication").invoke(thread);
        if (ctx == null) throw new IllegalStateException("no context");
        return ctx.getPackageManager();
    }

    static String clean(String s) {
        StringBuilder sb = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c == '\t' || c == '\r' || c == '\n') c = ' ';
            if (c >= 0x20) sb.append(c);
        }
        return sb.toString().trim();
    }

    static String brief(Throwable t) {
        StringBuilder sb = new StringBuilder();
        for (Throwable c = t; c != null && sb.length() < 200; c = c.getCause()) {
            if (sb.length() > 0) sb.append(" <- ");
            sb.append(c.getClass().getSimpleName());
            if (c.getMessage() != null) sb.append(": ").append(c.getMessage());
        }
        String s = sb.toString().replace('\n', ' ').replace('\r', ' ').replace('\t', ' ');
        return s.length() > 160 ? s.substring(0, 160) : s;
    }
}