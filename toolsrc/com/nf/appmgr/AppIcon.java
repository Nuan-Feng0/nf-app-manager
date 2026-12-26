package com.nf.appmgr;

import android.content.Context;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Path;
import android.graphics.drawable.Drawable;
import android.os.Looper;

import java.io.File;
import java.io.FileOutputStream;

/**
 * 把应用图标画成 96×96 的 PNG（圆角矩形裁切、透明底），给 NF应用管理模块 的页面头像用。
 * root 下由 app_process 运行；输入包名列表，一次批量生成到输出目录。
 *
 * 用法：com.nf.appmgr.AppIcon <输出目录> <包名> [<包名> ...]
 * 输出（每包一行）：OK <pkg> <字节数> / ERR <pkg> <原因>；最后一行 DONE ok=<n> err=<m>
 */
public final class AppIcon {
    static final int SIZE = 96;
    static final float RADIUS = SIZE * 0.22f;

    public static void main(String[] args) {
        if (args.length < 2) {
            System.out.println("ERR usage: AppIcon <outdir> <pkg>...");
            System.exit(1);
            return;
        }
        File dir = new File(args[0]);
        if (!dir.isDirectory() && !dir.mkdirs()) {
            System.out.println("ERR outdir " + args[0]);
            System.exit(1);
            return;
        }
        PackageManager pm;
        try {
            pm = packageManager();
        } catch (Throwable t) {
            System.out.println("ERR context " + brief(t));
            System.exit(2);
            return;
        }
        int ok = 0, err = 0;
        for (int i = 1; i < args.length; i++) {
            String pkg = args[i];
            File tmp = new File(dir, pkg + ".png.tmp");
            File out = new File(dir, pkg + ".png");
            try {
                render(pm, pkg, tmp);
                if (out.exists() && !out.delete()) throw new IllegalStateException("delete old png");
                if (!tmp.renameTo(out)) throw new IllegalStateException("rename failed");
                ok++;
                System.out.println("OK " + pkg + " " + out.length());
            } catch (Throwable t) {
                try { tmp.delete(); } catch (Throwable ignored) {}
                err++;
                System.out.println("ERR " + pkg + " " + brief(t));
            }
        }
        System.out.println("DONE ok=" + ok + " err=" + err);
        System.exit(0);
    }

    /** app_process 没有现成 Application：借 ActivityThread 拿系统 Context（user 0）的 PackageManager。 */
    static PackageManager packageManager() throws Throwable {
        // systemMain() 里会创建 Handler，当前线程必须有 Looper，否则报
        // "Can't create handler inside thread that has not called Looper.prepare()"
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

    static void render(PackageManager pm, String pkg, File dst) throws Throwable {
        Drawable d = pm.getApplicationIcon(pkg);
        Bitmap bmp = Bitmap.createBitmap(SIZE, SIZE, Bitmap.Config.ARGB_8888);
        try {
            Canvas c = new Canvas(bmp);
            Path clip = new Path();
            clip.addRoundRect(0, 0, SIZE, SIZE, RADIUS, RADIUS, Path.Direction.CW);
            c.clipPath(clip);
            d.setBounds(0, 0, SIZE, SIZE);
            d.draw(c);
            FileOutputStream fo = new FileOutputStream(dst);
            try {
                if (!bmp.compress(Bitmap.CompressFormat.PNG, 100, fo)) {
                    throw new IllegalStateException("png compress failed");
                }
            } finally {
                fo.close();
            }
        } finally {
            bmp.recycle();
        }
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