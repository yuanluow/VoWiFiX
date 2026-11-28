package io.iniwex.vowifix;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.os.PersistableBundle;
import android.provider.Settings;

import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;

/**
 * 运营商专属配置档（当前内置：AT&T 网络 MVNO，如 RedPocket 310280）。
 * <p>
 * 这类卡在境外使用时需要四件事同时成立才能稳定 Wi-Fi 通话：
 * 1) CarrierConfig 里允许跨卡通话（Cross-SIM / Oplus vodata），否则没有 Wi-Fi 时无法借卡 2 流量注册；
 * 2) 用户级 cross_sim_calling_enabled 打开；
 * 3) 基带选用允许漫游 VoWiFi 的 MBN（墨西哥 AT&T），而不是系统自动匹配的美国 AT&T；
 * 4) 状态栏运营商名覆盖（例如 "AT&T WiFi"），避免显示空白或驻留网名称。
 * 1/2/4 由本类在 com.android.phone 进程内注入；3 由 root 守护 service.sh 调用 vowifix-efs mbn ensure 完成。
 * 所有键均通过 Settings.Global 下发，由 UI/service.sh 从 {@link #CONF_PATH} 同步。
 */
public final class CarrierProfile {

    private static final String TAG = "[VoWiFiX][Profile] ";

    public static final String CONF_PATH = RootShell.DATA_DIR + "/carrier_profile.conf";

    public static final String KEY_ENABLED = "vowifix_profile_att";
    public static final String KEY_PLMNS = "vowifix_profile_att_plmn";
    public static final String KEY_NAME = "vowifix_profile_att_name";
    public static final String KEY_MBN = "vowifix_profile_att_mbn";

    public static final String DEFAULT_PLMNS = "310280";
    public static final String DEFAULT_NAME = "AT&T WiFi";
    /** 墨西哥 AT&T mcfg_sw.mbn 的 PDC 配置 ID（= 文件 SHA-1），随 root 模块一同分发 */
    public static final String MBN_ID = "fd45005e1fba5cadc0f562078c7e8fbd6fec6987";
    public static final String MBN_FILE = "mbn/att_mx_310280.mbn";
    /** Oplus vodata (C-IWLAN) 触发原因位图：bit(n-1) 对应 reason n，0x1f = 全部 5 个原因 */
    public static final int OPLUS_VODATA_TRIGGER_ALL = 0x1f;

    private static final long CROSS_SIM_RETRY_MS = 10 * 60 * 1000L;
    private static final long[] LAST_CROSS_SIM_ATTEMPT = new long[]{0L, 0L};
    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private CarrierProfile() {
    }

    // ------------------------------------------------------------------ 配置读取

    public static boolean isEnabled(Context ctx) {
        if (ctx == null) {
            return false;
        }
        try {
            return Settings.Global.getInt(ctx.getContentResolver(), KEY_ENABLED, 0) == 1;
        } catch (Throwable t) {
            return false;
        }
    }

    public static String getPlmns(Context ctx) {
        String v = getString(ctx, KEY_PLMNS);
        return v.isEmpty() ? DEFAULT_PLMNS : v;
    }

    public static String getName(Context ctx) {
        String v = getString(ctx, KEY_NAME);
        return v.isEmpty() ? DEFAULT_NAME : v;
    }

    private static String getString(Context ctx, String key) {
        if (ctx == null) {
            return "";
        }
        try {
            String v = Settings.Global.getString(ctx.getContentResolver(), key);
            return v == null ? "" : v.trim();
        } catch (Throwable t) {
            return "";
        }
    }

    /**
     * 该物理槽位当前 SIM 是否命中配置档。
     */
    public static boolean matchesSlot(Context ctx, int slotId) {
        if (ctx == null || slotId < 0 || slotId >= 2 || !isEnabled(ctx)) {
            return false;
        }
        String sim = slotProp("gsm.sim.operator.numeric", slotId);
        return CellBlockConfig.plmnMatchesBinding(getPlmns(ctx), sim);
    }

    static String slotProp(String key, int slotId) {
        String raw = CountrySpoofer.getSystemProperty(key, "");
        if (raw.isEmpty()) {
            return "";
        }
        String[] parts = raw.split(",", -1);
        return slotId < parts.length ? parts[slotId].trim() : "";
    }

    /**
     * subId -> phoneId（SubscriptionManager.getPhoneId 为隐藏静态 API，反射调用；失败返回 -1）。
     */
    public static int phoneIdForSub(int subId) {
        if (subId < 0) {
            return -1;
        }
        try {
            Object r = XposedHelpers.callStaticMethod(
                    android.telephony.SubscriptionManager.class, "getPhoneId", subId);
            if (r instanceof Number) {
                int p = ((Number) r).intValue();
                return (p >= 0 && p < 2) ? p : -1;
            }
        } catch (Throwable ignored) {
        }
        return -1;
    }

    // ------------------------------------------------------------------ 注入

    /**
     * 向 CarrierConfig bundle 注入配置档键。返回是否注入。
     */
    public static boolean inject(Context ctx, int phoneId, PersistableBundle bundle) {
        if (bundle == null || !matchesSlot(ctx, phoneId)) {
            return false;
        }
        String name = getName(ctx);
        // 显示名覆盖
        bundle.putBoolean("carrier_name_override_bool", true);
        bundle.putString("carrier_name_string", name);
        bundle.putInt("wfc_spn_format_idx_int", 0);
        bundle.putInt("wfc_data_spn_format_idx_int", 0);
        bundle.putBoolean("wfc_carrier_name_override_by_pnn_bool", false);
        // 跨卡通话（Cross-SIM Calling）：本卡无网时借另一张卡的流量注册 ePDG
        bundle.putBoolean("carrier_cross_sim_ims_available_bool", true);
        bundle.putBoolean("enable_cross_sim_calling_on_opportunistic_data_bool", true);
        // Oplus/ColorOS 专有：vodata (C-IWLAN) 触发原因，缺失则 OplusCiwlanController 永不下发 CIWLAN UI 开关
        bundle.putInt("carrier_oplus_vodata_trigger_reason", OPLUS_VODATA_TRIGGER_ALL);
        return true;
    }

    /** 本配置档会写入的全部键；换成非命中卡时必须从持久覆盖 bundle 中移除，否则名称会留给下一张卡 */
    private static final String[] PROFILE_KEYS = {
            "carrier_name_override_bool", "carrier_name_string", "wfc_spn_format_idx_int",
            "wfc_data_spn_format_idx_int", "wfc_carrier_name_override_by_pnn_bool",
            "carrier_cross_sim_ims_available_bool", "enable_cross_sim_calling_on_opportunistic_data_bool",
            "carrier_oplus_vodata_trigger_reason",
    };

    /**
     * 仅对「我们先前注入过」的 bundle 做清理：以 carrier_name_string 等于配置档名称为标记，
     * 避免误删其他运营商自带的同名键。返回是否有改动。
     */
    public static boolean strip(Context ctx, PersistableBundle bundle) {
        if (bundle == null) {
            return false;
        }
        String name = getName(ctx);
        String cur = bundle.getString("carrier_name_string", "");
        if (cur == null || !cur.equals(name)) {
            return false;
        }
        for (String k : PROFILE_KEYS) {
            bundle.remove(k);
        }
        return true;
    }

    /** 命中则注入，否则剔除残留；返回是否注入 */
    public static boolean injectOrStrip(Context ctx, int phoneId, PersistableBundle bundle) {
        if (inject(ctx, phoneId, bundle)) {
            return true;
        }
        if (strip(ctx, bundle)) {
            XposedBridge.log(TAG + "phone" + phoneId + " SIM no longer matches profile, stale keys removed");
        }
        return false;
    }

    public static boolean injectForSub(Context ctx, int subId, PersistableBundle bundle) {
        int phoneId = phoneIdForSub(subId);
        if (phoneId < 0) {
            return false;
        }
        boolean did = injectOrStrip(ctx, phoneId, bundle);
        if (did) {
            ensureCrossSimUserSetting(ctx, phoneId);
        }
        return did;
    }

    /**
     * 确保用户级跨卡通话开关打开（仅在 com.android.phone 进程内有效，通过 com.android.ims.ImsManager）。
     */
    public static void ensureCrossSimUserSetting(final Context ctx, final int phoneId) {
        if (ctx == null || phoneId < 0 || phoneId >= 2) {
            return;
        }
        long now = System.currentTimeMillis();
        synchronized (LAST_CROSS_SIM_ATTEMPT) {
            if (now - LAST_CROSS_SIM_ATTEMPT[phoneId] < CROSS_SIM_RETRY_MS) {
                return;
            }
            LAST_CROSS_SIM_ATTEMPT[phoneId] = now;
        }
        MAIN.postDelayed(() -> {
            try {
                if (!matchesSlot(ctx, phoneId)) {
                    return;
                }
                Class<?> imsMgr = XposedHelpers.findClassIfExists("com.android.ims.ImsManager", ctx.getClassLoader());
                if (imsMgr == null) {
                    return;
                }
                Object im = XposedHelpers.callStaticMethod(imsMgr, "getInstance", ctx, phoneId);
                if (im == null) {
                    return;
                }
                Object enabled = XposedHelpers.callMethod(im, "isCrossSimCallingEnabledByUser");
                if (Boolean.TRUE.equals(enabled)) {
                    return;
                }
                XposedHelpers.callMethod(im, "setCrossSimCallingEnabled", true);
                XposedBridge.log(TAG + "phone" + phoneId + " cross-SIM calling user setting turned on");
            } catch (Throwable t) {
                XposedBridge.log(TAG + "phone" + phoneId + " setCrossSimCallingEnabled failed: " + t);
            }
        }, 2500L);
    }

    // ------------------------------------------------------------------ 脚本生成（UI 用）

    /**
     * 写入配置文件并同步 Settings.Global；由 service.sh 在开机/切卡时按同一格式再同步一次。
     */
    public static String buildApplyShellScript(boolean enabled, String plmns, String name, boolean mbn, String logTag) {
        String en = enabled ? "1" : "0";
        String mb = mbn ? "1" : "0";
        String p = CellBlockConfig.sanitizePlmnList(plmns);
        if (p.isEmpty()) {
            p = DEFAULT_PLMNS;
        }
        String n = (name == null || name.trim().isEmpty()) ? DEFAULT_NAME : name.trim();
        n = n.replace("'", "").replace("\n", " ");
        String tag = (logTag == null || logTag.isEmpty()) ? "ui" : logTag;
        return ""
                + "DATA_DIR='" + RootShell.DATA_DIR + "'\n"
                + "CONF='" + CONF_PATH + "'\n"
                + "LOG='" + RootShell.LOG_PATH + "'\n"
                + "mkdir -p \"$DATA_DIR\"\n"
                + "TMP=\"${CONF}.tmp.$$\"\n"
                + "cat > \"$TMP\" <<'CONF_EOF'\n"
                + "ATT_PROFILE=" + en + "\n"
                + "ATT_PLMN=" + p + "\n"
                + "ATT_NAME=" + n + "\n"
                + "ATT_MBN=" + mb + "\n"
                + "CONF_EOF\n"
                + "chmod 0644 \"$TMP\"; mv -f \"$TMP\" \"$CONF\"\n"
                + "settings put global " + KEY_PLMNS + " '" + p + "' >/dev/null 2>&1\n"
                + "settings put global " + KEY_NAME + " '" + n + "' >/dev/null 2>&1\n"
                + "settings put global " + KEY_MBN + " " + mb + " >/dev/null 2>&1\n"
                + "settings put global " + KEY_ENABLED + " " + en + " >/dev/null 2>&1\n"
                + "echo \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: [" + tag + "] carrier profile updated (att=" + en
                + ", plmn=" + p + ", name=" + n + ", mbn=" + mb + ")\" >> \"$LOG\"\n";
    }
}
