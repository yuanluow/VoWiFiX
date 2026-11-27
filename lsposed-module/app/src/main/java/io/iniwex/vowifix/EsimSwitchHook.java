package io.iniwex.vowifix;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;

import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage;

/**
 * eSIM 配置切换前的 IMS 快速撤销（仅注入 com.android.phone）。
 * <p>
 * 禁蜂窝纯 VoWiFi 时，卡只通过 ePDG 隧道注册 IMS。此时在设置里「停用」或「切换」该 eSIM，基带要先完成
 * IMS 去注册才会执行 eUICC 的 REFRESH，而 IWLAN 上的 SIP 去注册常常要等到超时（约 30 秒），
 * 系统设置的切换对话框等不到结果就提示「停用失败 / 切换失败」，实际停用却在半分钟后才发生，下一张卡也没有被启用。
 * <p>
 * 这里在 EuiccController.switchToSubscription* 进入前，对正处于 IMS 注册态且由本模块管理（禁蜂窝或配置档命中）
 * 的卡槽先调用 ImsResolver.disableIms，让 IMS 栈在 2-3 秒内主动下线，切换随即完成；25 秒后自动 enableIms
 * 恢复（新卡加载后 IMS 会正常重新注册）。
 */
public final class EsimSwitchHook {

    private static final String TAG = "[VoWiFiX][EsimSwitch] ";
    private static final long REENABLE_DELAY_MS = 25_000L;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final boolean[] IMS_HELD = new boolean[]{false, false};

    private EsimSwitchHook() {
    }

    public static void init(XC_LoadPackage.LoadPackageParam lpparam) {
        if (lpparam == null || !"com.android.phone".equals(lpparam.packageName)) {
            return;
        }
        final ClassLoader cl = lpparam.classLoader;
        Class<?> euicc = XposedHelpers.findClassIfExists("com.android.internal.telephony.euicc.EuiccController", cl);
        if (euicc == null) {
            XposedBridge.log(TAG + "EuiccController not found, skip");
            return;
        }
        XC_MethodHook pre = new XC_MethodHook() {
            @Override
            protected void beforeHookedMethod(MethodHookParam param) {
                try {
                    Context ctx = null;
                    try {
                        Object c = XposedHelpers.getObjectField(param.thisObject, "mContext");
                        if (c instanceof Context) {
                            ctx = (Context) c;
                        }
                    } catch (Throwable ignored) {
                    }
                    for (int slot = 0; slot < 2; slot++) {
                        releaseImsIfManaged(cl, ctx, slot, param.method.getName());
                    }
                } catch (Throwable t) {
                    XposedBridge.log(TAG + "pre-switch failed: " + t);
                }
            }
        };
        int n = 0;
        for (java.lang.reflect.Method m : euicc.getDeclaredMethods()) {
            String name = m.getName();
            if (name.startsWith("switchToSubscription") || name.equals("deleteSubscription")) {
                XposedBridge.hookMethod(m, pre);
                n++;
            }
        }
        XposedBridge.log(TAG + "Hooked EuiccController profile switch (" + n + " methods)");
    }

    private static void releaseImsIfManaged(ClassLoader cl, Context ctx, final int slot, String why) {
        String ims = CarrierProfile.slotProp("gsm.ims.type" + slot, 0);
        if (ims.isEmpty()) {
            return;
        }
        boolean managed = false;
        if (ctx != null) {
            managed = CellBlockHook.shouldInterceptSlot(ctx, slot) || CarrierProfile.matchesSlot(ctx, slot);
        }
        if (!managed) {
            return;
        }
        synchronized (IMS_HELD) {
            if (IMS_HELD[slot]) {
                return;
            }
            IMS_HELD[slot] = true;
        }
        try {
            Class<?> resolverCls = XposedHelpers.findClassIfExists("com.android.internal.telephony.ims.ImsResolver", cl);
            if (resolverCls == null) {
                throw new IllegalStateException("ImsResolver missing");
            }
            Object resolver = XposedHelpers.callStaticMethod(resolverCls, "getInstance");
            XposedHelpers.callMethod(resolver, "disableIms", slot);
            XposedBridge.log(TAG + "slot" + slot + " IMS (" + ims + ") taken down before " + why + ", re-enable in "
                    + (REENABLE_DELAY_MS / 1000) + "s");
            MAIN.postDelayed(() -> {
                try {
                    XposedHelpers.callMethod(resolver, "enableIms", slot);
                    XposedBridge.log(TAG + "slot" + slot + " IMS re-enabled");
                } catch (Throwable t) {
                    XposedBridge.log(TAG + "slot" + slot + " enableIms failed: " + t);
                } finally {
                    synchronized (IMS_HELD) {
                        IMS_HELD[slot] = false;
                    }
                }
            }, REENABLE_DELAY_MS);
        } catch (Throwable t) {
            synchronized (IMS_HELD) {
                IMS_HELD[slot] = false;
            }
            XposedBridge.log(TAG + "slot" + slot + " disableIms failed: " + t);
        }
    }
}
