package com.nf.appmgr.hook;

import android.os.Process;

import de.robv.android.xposed.IXposedHookLoadPackage;
import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage;

import java.io.FileOutputStream;
import java.lang.reflect.Method;

/**
 * NF分身多开补丁（NF应用管理模块 配套 LSPosed/Xposed 模块，只针对系统框架 system_server）。
 *
 * 职责只有两段补丁 + 一个心跳：
 *  1) UserManagerService.canAddMoreProfilesToUser(...) 直接放行 → 解除「同一父用户只允许 1 个 Clone」限制；
 *  2) WindowManagerService.isUserVisible(userId) 对 persist.sys.nf_hook.users 白名单里的用户返回 true
 *     → 让非当前用户（full.SECONDARY）在虚拟屏上的 Activity 能 resume / 显示 / 接收输入；
 *     白名单为空时完全走系统原逻辑，不改变任何默认行为；
 *  3) 注入成功后写 /data/system/nf_hook.state 心跳文件，供 NF应用管理模块读取显示「Hook 已生效」。
 */
public class HookEntry implements IXposedHookLoadPackage {

    private static final String TAG = "NFHook";
    private static final String VERSION = "1.1";
    private static final String STATE_FILE = "/data/system/nf_hook.state";
    private static final String PROP_USERS = "persist.sys.nf_hook.users";

    /** ① Clone 数量限制：直接返回 true。 */
    static class CloneLimitHook extends XC_MethodHook {
        @Override
        protected void beforeHookedMethod(MethodHookParam param) {
            param.setResult(Boolean.TRUE);
        }
    }

    /** ② 非当前用户可见性：白名单内的 userId 返回 true，其余走原方法。 */
    static class UserVisibleHook extends XC_MethodHook {
        @Override
        protected void beforeHookedMethod(MethodHookParam param) {
            try {
                if (param.args == null || param.args.length != 1) return;
                Object a = param.args[0];
                if (!(a instanceof Integer)) return;
                int userId = (Integer) a;
                String prop = getSystemProperty(PROP_USERS, "");
                boolean allow = isAllowedUser(userId, prop);
                if (allow || userId == 14) {
                    XposedBridge.log(TAG + " isUserVisible uid=" + userId + " allow=" + allow + " prop=[" + prop + "]");
                }
                if (allow) {
                    param.setResult(Boolean.TRUE);
                }
            } catch (Throwable t) {
                XposedBridge.log(TAG + " isUserVisible hook error: " + t);
            }
        }
    }

    /** ③ 直接兜底：ActivityRecord.showToCurrentUser() 对白名单用户返回 true。 */
    static class ShowToCurrentUserHook extends XC_MethodHook {
        @Override
        protected void beforeHookedMethod(MethodHookParam param) {
            try {
                Object rec = param.thisObject;
                if (rec == null) return;
                int userId = XposedHelpers.getIntField(rec, "mUserId");
                String prop = getSystemProperty(PROP_USERS, "");
                boolean allow = isAllowedUser(userId, prop);
                if (allow) {
                    XposedBridge.log(TAG + " showToCurrentUser uid=" + userId + " -> true");
                    param.setResult(Boolean.TRUE);
                }
            } catch (Throwable t) {
                XposedBridge.log(TAG + " showToCurrentUser hook error: " + t);
            }
        }
    }

    @Override
    public void handleLoadPackage(XC_LoadPackage.LoadPackageParam lp) throws Throwable {
        // 只处理系统框架（system_server），其他进程被勾选也不做事
        if (lp == null || !"android".equals(lp.packageName)) {
            return;
        }
        StringBuilder st = new StringBuilder();
        st.append("ver=").append(VERSION).append(";pid=").append(Process.myPid());

        // ① Clone 数量限制
        try {
            Class<?> ums = XposedHelpers.findClass("com.android.server.pm.UserManagerService", lp.classLoader);
            XposedBridge.hookAllMethods(ums, "canAddMoreProfilesToUser", new CloneLimitHook());
            st.append(";clone=1");
            XposedBridge.log(TAG + " hooked UserManagerService.canAddMoreProfilesToUser");
        } catch (Throwable t) {
            st.append(";clone=0");
            XposedBridge.log(TAG + " hook canAddMoreProfilesToUser failed: " + t);
        }

        // ② 非当前用户可见性
        try {
            Class<?> wms = XposedHelpers.findClass("com.android.server.wm.WindowManagerService", lp.classLoader);
            XposedBridge.hookAllMethods(wms, "isUserVisible", new UserVisibleHook());
            st.append(";visible=1");
            XposedBridge.log(TAG + " hooked WindowManagerService.isUserVisible");
        } catch (Throwable t) {
            st.append(";visible=0");
            XposedBridge.log(TAG + " hook isUserVisible failed: " + t);
        }

        // ③ ActivityRecord.showToCurrentUser 兜底（直接按记录所属 userId 放行）
        try {
            Class<?> ar = XposedHelpers.findClass("com.android.server.wm.ActivityRecord", lp.classLoader);
            XposedBridge.hookAllMethods(ar, "showToCurrentUser", new ShowToCurrentUserHook());
            st.append(";showcur=1");
            XposedBridge.log(TAG + " hooked ActivityRecord.showToCurrentUser");
        } catch (Throwable t) {
            st.append(";showcur=0");
            XposedBridge.log(TAG + " hook showToCurrentUser failed: " + t);
        }

        st.append(";ts=").append(System.currentTimeMillis() / 1000L);
        String state = st.toString();

        // ③ 心跳文件：root 可读，NF应用管理模块 modulestate 读取
        boolean wrote = false;
        try {
            FileOutputStream fos = new FileOutputStream(STATE_FILE, false);
            try {
                fos.write(state.getBytes("UTF-8"));
            } finally {
                fos.close();
            }
            wrote = true;
        } catch (Throwable t) {
            XposedBridge.log(TAG + " write state failed: " + t);
        }
        XposedBridge.log(TAG + " loaded: " + state + ";stateWritten=" + wrote);
    }

    private static boolean isAllowedUser(int userId, String prop) {
        if (prop == null || prop.length() == 0) return false;
        String[] parts = prop.split(",");
        for (String p : parts) {
            String s = p.trim();
            if (s.length() == 0) continue;
            try {
                if (Integer.parseInt(s) == userId) return true;
            } catch (NumberFormatException ignored) {
            }
        }
        return false;
    }

    /** 用反射读系统属性，避免编译期依赖 @hide API。 */
    private static String getSystemProperty(String key, String def) {
        try {
            Class<?> sp = Class.forName("android.os.SystemProperties");
            Method m = sp.getMethod("get", String.class, String.class);
            Object v = m.invoke(null, key, def);
            return v == null ? def : v.toString();
        } catch (Throwable t) {
            return def;
        }
    }
}