#!/system/bin/sh
# 开机稳定后合并双卡 Modem EFS（overideconfig + 漫游开关解锁），并常驻后台监听热切卡自动适配与 QMI 热刷新

MODDIR="${0%/*}"
BIN="$MODDIR/system/bin/vowifix-efs"
DATA_DIR="/data/adb/vowifix"
OLD_DIR="/data/adb/vowifi_efs_backup"
LOG_FILE="$DATA_DIR/service.log"
PID_FILE="$DATA_DIR/watcher.pid"
LOCK_FILE="$DATA_DIR/diag.lock"
DISABLED_FLAG="$DATA_DIR/watcher.disabled"

# 立即脱离主引导序列转入后台守护，避免阻塞 KSU/APatch/Magisk 其他模块启动
# （--profile-now 为控制台调用的前台一次性模式，见 profile_apply_now）
if [ "$1" != "--watcher" ] && [ "$1" != "--profile-now" ]; then
    nohup /system/bin/sh "$0" --watcher </dev/null >/dev/null 2>&1 &
    exit 0
fi

mkdir -p "$DATA_DIR"
chmod 0755 "$DATA_DIR" 2>/dev/null

# 兼容并无损迁移旧目录备份文件，防止历史备份丢失
if [ -d "$OLD_DIR" ]; then
    for src in "$OLD_DIR"/*.bin "$OLD_DIR"/service.log; do
        [ -f "$src" ] || continue
        base="${src##*/}"
        if [ ! -e "$DATA_DIR/$base" ]; then
            cp -p "$src" "$DATA_DIR/$base" 2>/dev/null
        fi
    done
fi

log_msg() {
    # 截断过大日志防止长期运行无限膨胀
    if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -gt 65536 ]; then
        tail -n 120 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE"
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
    chmod 0644 "$LOG_FILE" 2>/dev/null
}

PROFILE_NOW=0
[ "$1" = "--profile-now" ] && PROFILE_NOW=1

# 单实例互斥：确保同一时刻仅有一个守护进程驻留监听（一次性模式不接管守护）
if [ "$PROFILE_NOW" -eq 0 ] && [ -f "$PID_FILE" ]; then
    OLD_PID="$(cat "$PID_FILE" 2>/dev/null)"
    if [ -n "$OLD_PID" ] && [ "$OLD_PID" != "$$" ] && [ -r "/proc/$OLD_PID/cmdline" ]; then
        if tr '\0' ' ' < "/proc/$OLD_PID/cmdline" 2>/dev/null | grep -q "service.sh"; then
            kill "$OLD_PID" 2>/dev/null
            sleep 1
        fi
    fi
fi
[ "$PROFILE_NOW" -eq 0 ] && echo "$$" > "$PID_FILE"

if [ ! -x "$BIN" ]; then
    chmod 0755 "$BIN" 2>/dev/null
fi

if [ ! -x "$BIN" ]; then
    log_msg "ERROR: vowifix-efs binary not executable at $BIN"
    rm -f "$PID_FILE"
    exit 0
fi

# 检查是否有活跃或呼入中的语音通话，避免在通话过程中刷新基带引起断话
is_call_active() {
    dumpsys telephony.registry 2>/dev/null | grep -qE 'mCallState=[12]'
}

# 等待当前基带与卡槽进入稳定 LOADED 状态（不卡在 NOT_READY/IMSI/UNKNOWN 中间态）
is_sim_settled() {
    bb="$(getprop gsm.version.baseband)"
    sim_st="$(getprop gsm.sim.state)"
    [ -n "$bb" ] || return 1
    echo "$sim_st" | grep -q "LOADED" || return 1
    echo "$sim_st" | grep -qE "NOT_READY|IMSI|UNKNOWN" && return 1
    return 0
}

get_sim_sig() {
    echo "$(getprop gsm.sim.state)|$(getprop gsm.sim.operator.numeric)|$(getprop gsm.sim.operator.iso-country)"
}

# 校准活跃卡 siminfo 数据库中被历史配置锁定为“移动网络优先 (1)”或未设 (-1) 的 WFC 模式；
# 仅在 wfc_ims_enabled != 0 时生效，绝不强行打开用户手动关闭的 VoWiFi 开关。
normalize_siminfo_wfc_mode() {
    reason="$1"
    rows="$(content query --uri content://telephony/siminfo --where "sim_id>=0" --projection _id:mcc_string:mnc_string:wfc_ims_enabled:wfc_ims_mode:wfc_ims_roaming_mode 2>/dev/null)"
    [ -n "$rows" ] || return 0

    printf '%s\n' "$rows" | tr -d '\r' | while IFS= read -r line; do
        echo "$line" | grep -q "_id=" || continue
        row_id="${line#*_id=}"; row_id="${row_id%%,*}"; row_id="${row_id%% *}"
        mcc="${line#*mcc_string=}"; mcc="${mcc%%,*}"; mcc="${mcc%% *}"
        mnc="${line#*mnc_string=}"; mnc="${mnc%%,*}"; mnc="${mnc%% *}"
        w_en="${line#*wfc_ims_enabled=}"; w_en="${w_en%%,*}"; w_en="${w_en%% *}"
        w_mode="${line#*wfc_ims_mode=}"; w_mode="${w_mode%%,*}"; w_mode="${w_mode%% *}"
        w_roam="${line#*wfc_ims_roaming_mode=}"; w_roam="${w_roam%%,*}"; w_roam="${w_roam%% *}"

        # 用户已明确关闭本卡 WLAN 通话开关时，尊重用户意图跳过校准
        [ "$w_en" = "0" ] && continue

        case "$w_mode:$w_roam" in
            1:*|*:1|-1:*|*:-1)
                if [ "$w_mode" != "2" ] || [ "$w_roam" != "2" ]; then
                    content update --uri content://telephony/siminfo --where "_id=$row_id" \
                        --bind wfc_ims_mode:i:2 --bind wfc_ims_roaming_mode:i:2 >/dev/null 2>&1
                    log_msg "INFO: [$reason] normalized siminfo _id=$row_id (${mcc}${mnc}, mode=$w_mode/$w_roam -> 2/2)"
                fi
                ;;
        esac
    done
}

CELL_CONF="$DATA_DIR/cell_block.conf"

# 清理历史版本遗留的制式降级快照与隔离掩码，防止妨碍现行全制式 + 手动锁网策略
is_legacy_iso_mask() {
    case "$1" in
        32|65536|2048|16|64|8|32768) return 0 ;;
        *) return 1 ;;
    esac
}

int_to_bin20() {
    v="$1"
    out=""
    i=0
    while [ "$i" -lt 20 ] || [ "$v" -gt 0 ]; do
        out="$((v % 2))$out"
        v="$((v / 2))"
        i=$((i + 1))
    done
    printf '%s' "$out"
}

migrate_legacy_slot_cell_snapshot() {
    s="$1"
    snap="$DATA_DIR/slot${s}_cell_orig.conf"
    row="$(content query --uri content://telephony/siminfo --where "sim_id=$s" --projection _id:allowed_network_types_for_reasons 2>/dev/null | tr -d '\r' | grep '_id=' | head -n 1)"
    cur_sub="$(printf '%s' "$row" | sed -nE 's/.*_id=([0-9]+).*/\1/p')"
    cur_reasons="$(printf '%s' "$row" | sed -n 's/.*allowed_network_types_for_reasons=//p')"
    cur_user="$(printf '%s' "$cur_reasons" | sed -nE 's/.*user=([0-9]+).*/\1/p')"

    [ -f "$snap" ] || is_legacy_iso_mask "$cur_user" || return 0

    ORIG_SUB_ID=""
    ORIG_REASONS=""
    ORIG_PREF_MODE=""
    ORIG_OPLUS_USER_MODE=""
    [ -f "$snap" ] && . "$snap"

    target_raf=916479
    orig_user="$(printf '%s' "$ORIG_REASONS" | sed -nE 's/.*user=([0-9]+).*/\1/p')"
    if [ -n "$orig_user" ] && ! is_legacy_iso_mask "$orig_user"; then
        target_raf="$orig_user"
    fi
    target_bin="$(int_to_bin20 "$target_raf")"

    if [ -n "$cur_sub" ]; then
        if [ "$cur_sub" = "$ORIG_SUB_ID" ] && [ -n "$ORIG_REASONS" ] && [ -n "$orig_user" ] && ! is_legacy_iso_mask "$orig_user"; then
            content update --uri content://telephony/siminfo --where "_id=$cur_sub" \
                --bind "allowed_network_types_for_reasons:s:$ORIG_REASONS" >/dev/null 2>&1
            [ -n "$ORIG_PREF_MODE" ] && [ "$ORIG_PREF_MODE" != "null" ] && \
                settings put global "preferred_network_mode${cur_sub}" "$ORIG_PREF_MODE" >/dev/null 2>&1
            if [ -n "$ORIG_OPLUS_USER_MODE" ] && [ "$ORIG_OPLUS_USER_MODE" != "null" ]; then
                settings put global "oplus_user_preferred_network_mode${cur_sub}" "$ORIG_OPLUS_USER_MODE" >/dev/null 2>&1
            else
                settings delete global "oplus_user_preferred_network_mode${cur_sub}" >/dev/null 2>&1
            fi
        else
            settings delete global "oplus_user_preferred_network_mode${cur_sub}" >/dev/null 2>&1
        fi
        cmd phone set-allowed-network-types-for-users -s "$s" "$target_bin" >/dev/null 2>&1
    fi

    rm -f "$snap"
    log_msg "INFO: slot$s migrated legacy rat snapshot (sub=$cur_sub, raf=$target_raf)"
}

# 将持久禁蜂窝配置同步到 Settings.Global，由进程内 CellBlockHook 执行手动锁空网 00101 与国内卡豁免恢复
sync_cell_block_rules() {
    reason="$1"
    if [ ! -f "$CELL_CONF" ]; then
        need_del=0
        for s in 0 1; do
            v="$(settings get global "vowifix_cell_block_slot${s}" 2>/dev/null)"
            if [ "$v" = "1" ]; then
                # 先置 0 通知进程内 ContentObserver 切回自动选网，延时后再删除残留控制键
                settings put global "vowifix_cell_block_slot${s}" 0 >/dev/null 2>&1
                need_del=1
            fi
            migrate_legacy_slot_cell_snapshot "$s"
        done
        if [ "$need_del" -eq 1 ]; then
            sleep 2
            settings delete global vowifix_cell_block_slot0 >/dev/null 2>&1
            settings delete global vowifix_cell_block_slot1 >/dev/null 2>&1
        fi
        settings delete global vowifix_cell_block_plmn0 >/dev/null 2>&1
        settings delete global vowifix_cell_block_plmn1 >/dev/null 2>&1
        return 0
    fi

    SLOT0_BLOCK="$(sed -nE 's/^SLOT0_BLOCK=([01]).*/\1/p' "$CELL_CONF" | head -n 1)"
    SLOT1_BLOCK="$(sed -nE 's/^SLOT1_BLOCK=([01]).*/\1/p' "$CELL_CONF" | head -n 1)"
    EXEMPT_CN_460="$(sed -nE 's/^EXEMPT_CN_460=([01]).*/\1/p' "$CELL_CONF" | head -n 1)"
    SLOT0_PLMN="$(sed -nE 's/^SLOT0_PLMN=([0-9,]*).*/\1/p' "$CELL_CONF" | head -n 1)"
    SLOT1_PLMN="$(sed -nE 's/^SLOT1_PLMN=([0-9,]*).*/\1/p' "$CELL_CONF" | head -n 1)"
    [ -z "$SLOT0_BLOCK" ] && SLOT0_BLOCK=0
    [ -z "$SLOT1_BLOCK" ] && SLOT1_BLOCK=0
    [ -z "$EXEMPT_CN_460" ] && EXEMPT_CN_460=1

    # 规则绑定的 SIM PLMN（空 = 任意卡）必须先于开关下发，避免 Hook 在旧绑定上误锁
    for s in 0 1; do
        eval "want=\$SLOT${s}_PLMN"
        cur="$(settings get global "vowifix_cell_block_plmn${s}" 2>/dev/null)"
        [ "$cur" = "null" ] && cur=""
        if [ "$cur" != "$want" ]; then
            if [ -n "$want" ]; then
                settings put global "vowifix_cell_block_plmn${s}" "$want" >/dev/null 2>&1
            else
                settings delete global "vowifix_cell_block_plmn${s}" >/dev/null 2>&1
            fi
        fi
    done

    [ "$(settings get global vowifix_cell_exempt_cn 2>/dev/null)" != "$EXEMPT_CN_460" ] && \
        settings put global vowifix_cell_exempt_cn "$EXEMPT_CN_460" >/dev/null 2>&1
    [ "$(settings get global vowifix_cell_block_slot0 2>/dev/null)" != "$SLOT0_BLOCK" ] && \
        settings put global vowifix_cell_block_slot0 "$SLOT0_BLOCK" >/dev/null 2>&1
    [ "$(settings get global vowifix_cell_block_slot1 2>/dev/null)" != "$SLOT1_BLOCK" ] && \
        settings put global vowifix_cell_block_slot1 "$SLOT1_BLOCK" >/dev/null 2>&1

    migrate_legacy_slot_cell_snapshot 0
    migrate_legacy_slot_cell_snapshot 1
    log_msg "INFO: [$reason] synced cell block rules (slot0=$SLOT0_BLOCK[$SLOT0_PLMN], slot1=$SLOT1_BLOCK[$SLOT1_PLMN], exempt_cn=$EXEMPT_CN_460)"
}

# ===================== AT&T 网络 MVNO 配置档（RedPocket 等 310280 卡） =====================
# 配置文件由控制台写入；此处只负责：1) 同步到 Settings.Global 供进程内 Hook 读取；
# 2) 让基带选用墨西哥 AT&T MBN（允许漫游 VoWiFi）而不是自动匹配的美国 AT&T；
# 3) Wi-Fi 通话长时间未注册时重启 IMS 栈（不碰 SIM，不会解开 00101 锁）。
PROFILE_CONF="$DATA_DIR/carrier_profile.conf"
PROFILE_MBN="$MODDIR/mbn/att_mx_310280.mbn"
PROFILE_MBN_ID="fd45005e1fba5cadc0f562078c7e8fbd6fec6987"
P_ENABLED=0; P_PLMN=310280; P_MBN=1; P_NAME="AT&T WiFi"

load_carrier_profile() {
    P_ENABLED=0; P_PLMN=310280; P_MBN=1; P_NAME="AT&T WiFi"
    [ -f "$PROFILE_CONF" ] || return 1
    v="$(sed -nE 's/^ATT_PROFILE=([01]).*/\1/p' "$PROFILE_CONF" | head -n 1)"; [ -n "$v" ] && P_ENABLED="$v"
    v="$(sed -nE 's/^ATT_PLMN=([0-9,]+).*/\1/p' "$PROFILE_CONF" | head -n 1)"; [ -n "$v" ] && P_PLMN="$v"
    v="$(sed -nE 's/^ATT_MBN=([01]).*/\1/p' "$PROFILE_CONF" | head -n 1)"; [ -n "$v" ] && P_MBN="$v"
    v="$(sed -nE 's/^ATT_NAME=(.*)$/\1/p' "$PROFILE_CONF" | head -n 1)"; [ -n "$v" ] && P_NAME="$v"
    return 0
}

sync_carrier_profile() {
    reason="$1"
    if ! load_carrier_profile; then
        if [ "$(settings get global vowifix_profile_att 2>/dev/null)" = "1" ]; then
            settings put global vowifix_profile_att 0 >/dev/null 2>&1
            log_msg "INFO: [$reason] carrier profile conf missing, profile disabled"
        fi
        return 0
    fi
    set_if_diff() { cur="$(settings get global "$1" 2>/dev/null)"; [ "$cur" = "null" ] && cur=""; [ "$cur" != "$2" ] && settings put global "$1" "$2" >/dev/null 2>&1; }
    set_if_diff vowifix_profile_att_plmn "$P_PLMN"
    set_if_diff vowifix_profile_att_name "$P_NAME"
    set_if_diff vowifix_profile_att_mbn "$P_MBN"
    set_if_diff vowifix_profile_att "$P_ENABLED"
    log_msg "INFO: [$reason] synced carrier profile (att=$P_ENABLED, plmn=$P_PLMN, mbn=$P_MBN, name=$P_NAME)"
}

slot_prop() { getprop "$1" | cut -d, -f$(( $2 + 1 )); }

# 该槽位 SIM 是否命中配置档 PLMN 列表
profile_slot_match() {
    s="$1"
    [ "$P_ENABLED" = "1" ] || return 1
    [ "$(slot_prop gsm.sim.state "$s")" = "LOADED" ] || return 1
    num="$(slot_prop gsm.sim.operator.numeric "$s")"
    [ -n "$num" ] || return 1
    case ",$P_PLMN," in *",$num,"*) return 0 ;; esac
    return 1
}

# 当前基带为该槽位选中的 SW MBN 是否就是配置档 MBN
profile_mbn_active() {
    out="$("$BIN" mbn selected "slot$1" --no-lock 2>/dev/null)"
    echo "$out" | grep -q "id=$PROFILE_MBN_ID"
}

# 加载/选择/激活配置档 MBN（基带会重启一次）。返回：0=本次激活 1=已是目标 2=失败
profile_mbn_ensure() {
    s="$1"; reason="$2"
    [ -f "$PROFILE_MBN" ] || { log_msg "WARN: [$reason] profile mbn file missing: $PROFILE_MBN"; return 2; }
    OUT="$(
        (
            tries=0
            while ! /system/bin/flock -n 8 2>/dev/null; do
                tries=$((tries + 1)); [ "$tries" -ge 30 ] && { echo DIAG_LOCK_BUSY; exit 1; }; sleep 1
            done
            "$BIN" mbn ensure "$PROFILE_MBN" "slot$s" --no-lock 2>&1
        ) 8>"$LOCK_FILE"
    )"
    if echo "$OUT" | grep -q "already_active=1"; then
        return 1
    fi
    if echo "$OUT" | grep -q "activated=1"; then
        log_msg "INFO: [$reason] slot$s MBN switched to profile config (modem restarting) | $(echo "$OUT" | tr '\n' '; ')"
        return 0
    fi
    log_msg "WARN: [$reason] slot$s MBN ensure failed | $(echo "$OUT" | tr '\n' '; ')"
    return 2
}

# 重启该槽位 IMS 栈以重新发起 Wi-Fi 通话注册（约 6 秒），不触碰 SIM 与基带配置
ims_restart() {
    s="$1"
    cmd phone ims disable -s "$s" >/dev/null 2>&1
    sleep 3
    cmd phone ims enable -s "$s" >/dev/null 2>&1
}

wfc_user_enabled() {
    content query --uri content://telephony/siminfo --where "sim_id=$1" --projection wfc_ims_enabled 2>/dev/null | grep -q 'wfc_ims_enabled=1'
}

# 蜂窝侧已被 00101 锁住或仅 IWLAN 在线（注册 PLMN 为空或等于本卡归属 PLMN）
slot_cell_blocked() {
    p="$(slot_prop gsm.operator.numeric "$1")"
    [ -z "$p" ] || [ "$p" = "$(slot_prop gsm.sim.operator.numeric "$1")" ]
}

# 守护循环每 3 秒调用一次；仅在 SIM 稳定且无切卡处理挂起时工作
PT_MBN_NEXT_0=0; PT_MBN_NEXT_1=0; PT_MBN_ACT_0=0; PT_MBN_ACT_1=0
PT_UNREG_0=0; PT_UNREG_1=0; PT_KICK_N_0=0; PT_KICK_N_1=0; PT_KICK_NEXT_0=0; PT_KICK_NEXT_1=0
PT_SIM_KEY=""; PT_SIM_CHANGED_TS=0

profile_reset_slot_state() {
    eval "PT_MBN_NEXT_$1=0; PT_MBN_ACT_$1=0; PT_UNREG_$1=0; PT_KICK_N_$1=0; PT_KICK_NEXT_$1=0"
}

# 切卡处理前置：命中配置档的卡若基带配置不对，先切 MBN（基带重启），EFS 合并与刷新留给重启后的下一轮切卡处理，
# 这样一次切卡只经历「基带重启 + 一次刷新」两次短暂断网，而不是「刷新 + 重启 + 刷新」三次。返回 0 = 已下发激活。
profile_pre_swap() {
    load_carrier_profile || return 1
    [ "$P_ENABLED" = "1" ] && [ "$P_MBN" = "1" ] || return 1
    for s in 0 1; do
        profile_slot_match "$s" || continue
        eval "act=\$PT_MBN_ACT_$s"
        [ "${act:-0}" -ge 3 ] && { log_msg "WARN: [sim_hot_swap] slot$s MBN activation cap reached ($act), skipping"; continue; }
        is_call_active && continue
        profile_mbn_active "$s" && continue
        profile_mbn_ensure "$s" "sim_hot_swap"; prc=$?
        now="$(date +%s)"
        if [ "$prc" -eq 0 ]; then
            eval "PT_MBN_ACT_$s=$((act + 1)); PT_MBN_NEXT_$s=$((now + 300))"
            return 0
        fi
    done
    return 1
}

PT_SIM_NUM=""
profile_tick() {
    now="$(date +%s)"
    numkey="$(getprop gsm.sim.operator.numeric)"
    key="$(getprop gsm.sim.state)|$numkey"
    if [ "$key" != "$PT_SIM_KEY" ]; then
        PT_SIM_KEY="$key"; PT_SIM_CHANGED_TS="$now"
        for s in 0 1; do eval "PT_UNREG_$s=0; PT_KICK_N_$s=0; PT_KICK_NEXT_$s=0"; done
        # 只有换了卡（PLMN 变化）才重置 MBN 激活计数；基带重启/刷新只改 state 不改 PLMN，计数保留以免无限重试
        if [ "$numkey" != "$PT_SIM_NUM" ]; then
            PT_SIM_NUM="$numkey"
            for s in 0 1; do eval "PT_MBN_NEXT_$s=0; PT_MBN_ACT_$s=0"; done
        fi
        return 0
    fi
    load_carrier_profile || return 0
    [ "$P_ENABLED" = "1" ] || return 0
    # SIM 稍稳定 60 秒后再动基带：让高通 MCFG 自动匹配先跑完，避免互相覆盖
    [ $((now - PT_SIM_CHANGED_TS)) -ge 60 ] || return 0
    # 刷新冷却：刚做过 EFS 刷新 30 秒内不碰基带
    [ "$LAST_REFRESH_TS" -eq 0 ] || [ $((now - LAST_REFRESH_TS)) -ge 30 ] || return 0

    for s in 0 1; do
        profile_slot_match "$s" || continue
        eval "mbn_next=\$PT_MBN_NEXT_$s; mbn_act=\$PT_MBN_ACT_$s; unreg=\$PT_UNREG_$s; kick_n=\$PT_KICK_N_$s; kick_next=\$PT_KICK_NEXT_$s"

        # 1) MBN 守护：每 5 分钟核对一次；被基带自动匹配覆盖时 30 秒后重试，单次 SIM 会话最多激活 3 次
        if [ "$P_MBN" = "1" ] && [ "$now" -ge "$mbn_next" ]; then
            if is_call_active; then
                eval "PT_MBN_NEXT_$s=$((now + 15))"
            elif [ "$mbn_act" -ge 3 ]; then
                log_msg "WARN: [profile] slot$s MBN activated $mbn_act times this SIM session without sticking, pausing keeper 30 min"
                eval "PT_MBN_NEXT_$s=$((now + 1800))"
            else
                profile_mbn_ensure "$s" "profile"; prc=$?
                now="$(date +%s)"
                if [ "$prc" -eq 0 ]; then
                    eval "PT_MBN_ACT_$s=$((mbn_act + 1))"
                    LAST_REFRESH_TS="$now"
                    sleep 60
                    now="$(date +%s)"
                    if profile_mbn_active "$s"; then
                        log_msg "INFO: [profile] slot$s profile MBN active"
                        eval "PT_MBN_NEXT_$s=$((now + 300))"
                    else
                        log_msg "WARN: [profile] slot$s MBN reverted by modem auto-select, retry in 30s"
                        eval "PT_MBN_NEXT_$s=$((now + 30))"
                    fi
                    eval "PT_UNREG_$s=0"
                    return 0
                elif [ "$prc" -eq 1 ]; then
                    eval "PT_MBN_NEXT_$s=$((now + 300))"
                else
                    eval "PT_MBN_NEXT_$s=$((now + 120))"
                fi
            fi
        fi

        # 2) IMS 守护：WFC 开着、蜂窝被锁/仅 IWLAN、却持续 45 秒未注册 -> 重启 IMS（退避 30s,1m,2m,...≤30m；每第 3 次改用 MCFG 刷新）
        ims="$(slot_prop gsm.ims.type"$s" 0)"
        if [ -n "$ims" ]; then
            [ "$unreg" -ne 0 ] && log_msg "INFO: [profile] slot$s IMS registered ($ims)"
            eval "PT_UNREG_$s=0; PT_KICK_N_$s=0; PT_KICK_NEXT_$s=0"
            continue
        fi
        wfc_user_enabled "$s" || { eval "PT_UNREG_$s=0"; continue; }
        [ "$unreg" -eq 0 ] && { eval "PT_UNREG_$s=$now"; unreg="$now"; }
        if [ $((now - unreg)) -ge 45 ] && [ "$now" -ge "$kick_next" ] && slot_cell_blocked "$s" && ! is_call_active; then
            kick_n=$((kick_n + 1))
            if [ $((kick_n % 3)) -eq 0 ]; then
                log_msg "INFO: [profile] slot$s IMS unregistered $((now - unreg))s -> mcfg refresh (#$kick_n)"
                ( /system/bin/flock -n 8 2>/dev/null && "$BIN" refresh "slot$s" --no-lock >/dev/null 2>&1 ) 8>"$LOCK_FILE"
                LAST_REFRESH_TS="$now"
            else
                log_msg "INFO: [profile] slot$s IMS unregistered $((now - unreg))s -> ims restart (#$kick_n)"
                ims_restart "$s"
            fi
            b=$((30 << kick_n)); [ "$b" -gt 1800 ] && b=1800
            eval "PT_KICK_N_$s=$kick_n; PT_KICK_NEXT_$s=$((now + b))"
        fi
    done
    return 0
}

# 控制台「立即重新应用」：同步配置 -> 必要时切 MBN 并等待 -> 必要时重启 IMS，逐行输出进度
profile_apply_now() {
    sync_carrier_profile "manual"
    load_carrier_profile
    if [ "$P_ENABLED" != "1" ]; then echo "PROFILE_DISABLED"; return 0; fi
    matched=""
    for s in 0 1; do profile_slot_match "$s" && matched="$matched $s"; done
    [ -n "$matched" ] || { echo "PROFILE_NO_MATCHING_SIM plmn=$P_PLMN"; return 0; }
    for s in $matched; do
        echo "PROFILE_SLOT $s"
        if [ "$P_MBN" = "1" ]; then
            if is_call_active; then echo "PROFILE_CALL_ACTIVE"; return 2; fi
            profile_mbn_ensure "$s" "manual"; prc=$?
            if [ "$prc" -eq 0 ]; then
                echo "PROFILE_MBN_ACTIVATING"
                sleep 60
                if profile_mbn_active "$s"; then echo "PROFILE_MBN_OK"; else echo "PROFILE_MBN_REVERTED"; fi
            elif [ "$prc" -eq 1 ]; then echo "PROFILE_MBN_ALREADY"
            else echo "PROFILE_MBN_FAILED"; fi
        fi
        if [ -z "$(slot_prop gsm.ims.type"$s" 0)" ]; then
            echo "PROFILE_IMS_RESTART"
            ims_restart "$s"
            i=0; while [ "$i" -lt 8 ] && [ -z "$(slot_prop gsm.ims.type"$s" 0)" ]; do sleep 3; i=$((i + 1)); done
        fi
        echo "PROFILE_IMS slot$s=$(slot_prop gsm.ims.type"$s" 0)"
    done
    log_msg "INFO: [manual] profile re-applied (slots:$matched)"
    return 0
}

LAST_REFRESH_TS=0

# 串行执行：等通话空闲 -> 持 shared flock -> 合并 EFS + 校准 siminfo + 同步禁蜂窝规则 -> 有写入则严格等 6s 落盘 -> QRTR 热刷新 -> 静候 20s 安全窗口
apply_patch_and_refresh() {
    reason="$1"
    # $2 = 本次只处理的卡槽（slot0|slot1|all，默认 all）。切卡时只动发生变化的那张卡：
    # 另一张卡的 EFS 不写、也不刷新，避免卡 1 换 eSIM 时把卡 2 一起踢下网。
    PATCH_SCOPE="${2:-all}"

    wait_call=0
    while is_call_active && [ "$wait_call" -lt 360 ]; do
        [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && return 0
        if [ "$wait_call" -eq 0 ]; then
            log_msg "INFO: call active, deferring patch ($reason)"
        fi
        sleep 5
        wait_call=$((wait_call + 1))
    done

    DETECT_LINE="$("$BIN" detect 2>/dev/null | head -n 1)"
    DIAG_BACKEND="${DETECT_LINE#BACKEND=}"
    [ -n "$DIAG_BACKEND" ] || DIAG_BACKEND="none"

    if [ "$DIAG_BACKEND" = "none" ]; then
        # 无可用 Diag 通道（如 GKI 新平台）时进入仅上层与 siminfo 校准模式，跳过 EFS 写入避免报错刷屏
        log_msg "INFO: [$reason] no diag backend available (GKI/upper-layer only mode), skipping EFS patch (bb=$(getprop gsm.version.baseband), sim=$(getprop gsm.sim.state), op=$(getprop gsm.sim.operator.numeric))"
        normalize_siminfo_wfc_mode "$reason"
        sync_cell_block_rules "$reason"
        sync_carrier_profile "$reason"
        return 0
    fi

    did_refresh=0
    REFRESH_TARGET="all"
    (
        tries=0
        while ! /system/bin/flock -n 8 2>/dev/null; do
            tries=$((tries + 1))
            if [ "$tries" -ge 30 ]; then
                log_msg "WARN: [$reason] diag.lock busy timeout after 30s"
                exit 1
            fi
            sleep 1
        done

        log_msg "INFO: [$reason] running vowifix-efs patch $PATCH_SCOPE (backend=$DIAG_BACKEND, bb=$(getprop gsm.version.baseband), sim=$(getprop gsm.sim.state), op=$(getprop gsm.sim.operator.numeric))"
        OUT=$("$BIN" patch "$PATCH_SCOPE" --no-lock --backup-dir "$DATA_DIR" 2>&1)
        RC=$?
        log_msg "RC=$RC | $(echo "$OUT" | tr '\n' '; ')"

        normalize_siminfo_wfc_mode "$reason"
        sync_cell_block_rules "$reason"
        sync_carrier_profile "$reason"

        [ "$RC" -ne 0 ] && exit 1

        if echo "$OUT" | grep -qE "CHANGED=[1-9]"; then
            # 仅按实际被写入变更的卡槽选择性触发 QMI 热刷新，热插副卡时不打断主卡在线状态
            CHG_S0=0
            CHG_S1=0
            printf '%s\n' "$OUT" | grep -qE "(/efsprofiles/overideconfig|/nv/item_files/ims/qp_ims_service_enablement_config|/data/iwlan_s2b_config\.xml) ->" && CHG_S0=1
            printf '%s\n' "$OUT" | grep -q "_Subscription01 ->" && CHG_S1=1
            # 只刷新本次处理范围内的卡槽
            [ "$PATCH_SCOPE" = "slot0" ] && CHG_S1=0
            [ "$PATCH_SCOPE" = "slot1" ] && CHG_S0=0
            if [ "$CHG_S0" -eq 1 ] && [ "$CHG_S1" -eq 0 ]; then
                REFRESH_TARGET="slot0"
            elif [ "$CHG_S0" -eq 0 ] && [ "$CHG_S1" -eq 1 ]; then
                REFRESH_TARGET="slot1"
            elif [ "$CHG_S0" -eq 0 ] && [ "$CHG_S1" -eq 0 ]; then
                log_msg "INFO: [$reason] EFS changed outside scope $PATCH_SCOPE, refresh skipped"
                exit 0
            else
                REFRESH_TARGET="all"
            fi

            # 规程 A：EFS_SYNC_COMPLETE=1 后至少静候 5 秒以上才能触发任何基带复位或刷新动作
            log_msg "INFO: [$reason] EFS updated (target=$REFRESH_TARGET), waiting 6s for persistent flush before QMI refresh..."
            sleep 6

            now_ts="$(date +%s)"
            elapsed_refresh=$((now_ts - LAST_REFRESH_TS))
            if [ "$LAST_REFRESH_TS" -ne 0 ] && [ "$elapsed_refresh" -lt 45 ]; then
                log_msg "INFO: [$reason] refresh cooldown active (${elapsed_refresh}s < 45s), skipping extra refresh"
                exit 0
            fi

            if is_call_active; then
                log_msg "INFO: [$reason] call became active during flush window, deferring refresh (target=$REFRESH_TARGET)"
                case "$REFRESH_TARGET" in
                    slot0) exit 20 ;;
                    slot1) exit 21 ;;
                    *) exit 22 ;;
                esac
            fi

            ROUT=$("$BIN" refresh "$REFRESH_TARGET" --no-lock 2>&1)
            RRC=$?
            log_msg "INFO: [$reason] refresh target=$REFRESH_TARGET RRC=$RRC | $(echo "$ROUT" | tr '\n' '; ')"
            [ "$RRC" -eq 0 ] && exit 10
            exit 1
        fi
        exit 0
    ) 8>"$LOCK_FILE"
    TX_RC=$?

    case "$TX_RC" in
        20) REFRESH_TARGET="slot0"; TX_RC=2 ;;
        21) REFRESH_TARGET="slot1"; TX_RC=2 ;;
        22) REFRESH_TARGET="all"; TX_RC=2 ;;
    esac

    if [ "$TX_RC" -eq 2 ]; then
        while is_call_active; do
            [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && return 0
            sleep 5
        done
        (
            tries=0
            while ! /system/bin/flock -n 8 2>/dev/null; do
                tries=$((tries + 1))
                [ "$tries" -ge 30 ] && exit 1
                sleep 1
            done
            ROUT=$("$BIN" refresh "$REFRESH_TARGET" --no-lock 2>&1)
            RRC=$?
            log_msg "INFO: [$reason] deferred refresh target=$REFRESH_TARGET RRC=$RRC | $(echo "$ROUT" | tr '\n' '; ')"
            [ "$RRC" -eq 0 ] && exit 10
            exit 1
        ) 8>"$LOCK_FILE"
        TX_RC=$?
    fi

    if [ "$TX_RC" -eq 10 ]; then
        LAST_REFRESH_TS="$(date +%s)"
        did_refresh=1
    fi

    if [ "$did_refresh" -eq 1 ]; then
        # 规程 B：基带刷新后等待 baseband 与 LOADED 恢复并再安静延迟 20 秒不碰 Diag 通道
        w=0
        while [ "$w" -lt 30 ]; do
            if is_sim_settled; then
                break
            fi
            sleep 2
            w=$((w + 2))
        done
        sleep 20
    fi
    return 0
}

if [ "$PROFILE_NOW" -eq 1 ]; then
    profile_apply_now
    exit $?
fi

# 1. 等待 Android 启动完成（最长 120 秒）
elapsed=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$elapsed" -lt 120 ]; do
    sleep 2
    elapsed=$((elapsed + 2))
done

# 2. 等待基带版本号非空且至少一张 SIM 加载完成（最长 60 秒）
elapsed=0
while [ "$elapsed" -lt 60 ]; do
    if is_sim_settled; then
        break
    fi
    sleep 2
    elapsed=$((elapsed + 2))
done

# 3. 遵循防 MHI/MCFG 竞态规程：确认基带就绪后再安静等待 15 秒
sleep 15

# 同一次开机内守护被重启（控制台/热更新）时不要再做全量 EFS 合并 + 双卡刷新，否则两张卡都会被踢下网一次
BOOT_MARK="$DATA_DIR/.boot_done"
CUR_BOOT_ID="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
if [ -f "$DISABLED_FLAG" ]; then
    log_msg "INFO: watcher paused via watcher.disabled, skipping boot auto-patch"
elif [ -n "$CUR_BOOT_ID" ] && [ "$(cat "$BOOT_MARK" 2>/dev/null)" = "$CUR_BOOT_ID" ]; then
    log_msg "INFO: [restart] watcher restarted within the same boot, boot patch already done; syncing rules only"
    sync_cell_block_rules "restart"
    sync_carrier_profile "restart"
else
    # 开机时基带同样会按 IMSI 自动选回原厂 MBN：先切配置档 MBN，再做开机 EFS 合并 + 刷新，
    # 把「MBN 激活 + 刷新」合成同一次中断，而不是开机刷新后 60 秒再由守护激活一次
    if profile_pre_swap; then
        sleep 2
        log_msg "INFO: [boot] profile MBN activated, merging EFS on the new config right away"
    fi
    apply_patch_and_refresh "boot"
    [ -n "$CUR_BOOT_ID" ] && printf '%s' "$CUR_BOOT_ID" > "$BOOT_MARK"
fi

PREV_SIG="$(get_sim_sig)"
SAW_CHANGE=0
WAS_DISABLED=0
[ -f "$DISABLED_FLAG" ] && WAS_DISABLED=1

# 按卡槽记录上次处理完成时的签名，用来判断这次切卡只涉及哪一张卡
get_slot_sig() { echo "$(slot_prop gsm.sim.state "$1")|$(slot_prop gsm.sim.operator.numeric "$1")|$(slot_prop gsm.sim.operator.iso-country "$1")"; }
DONE_S0="$(get_slot_sig 0)"; DONE_S1="$(get_slot_sig 1)"
swap_scope() {
    c0=0; c1=0
    [ "$(get_slot_sig 0)" != "$DONE_S0" ] && c0=1
    [ "$(get_slot_sig 1)" != "$DONE_S1" ] && c1=1
    if [ "$c0" -eq 1 ] && [ "$c1" -eq 0 ]; then echo slot0
    elif [ "$c0" -eq 0 ] && [ "$c1" -eq 1 ]; then echo slot1
    else echo all; fi
}

# 4. 常驻后台监听热切卡/切换运营商（低功耗每 3 秒仅读内存属性）
while true; do
    if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] || [ ! -x "$BIN" ]; then
        log_msg "INFO: module disabled/removed, watcher exiting"
        rm -f "$PID_FILE"
        exit 0
    fi

    sleep 3

    if [ -f "$DISABLED_FLAG" ]; then
        if [ "$WAS_DISABLED" -eq 0 ]; then
            log_msg "INFO: background auto-patch paused (watcher.disabled present)"
            WAS_DISABLED=1
        fi
        PREV_SIG="$(get_sim_sig)"
        SAW_CHANGE=0
        continue
    elif [ "$WAS_DISABLED" -eq 1 ]; then
        log_msg "INFO: background auto-patch resumed"
        WAS_DISABLED=0
    fi

    CUR_SIG="$(get_sim_sig)"
    if [ "$CUR_SIG" != "$PREV_SIG" ]; then
        SAW_CHANGE=1
        PREV_SIG="$CUR_SIG"
        continue
    fi

    # 切卡处理已完成的稳定期：运营商配置档守护（MBN 保持 + IMS 看门狗）
    if [ "$SAW_CHANGE" -eq 0 ]; then
        profile_tick
        continue
    fi

    if [ "$SAW_CHANGE" -eq 1 ] && is_sim_settled; then
        # 防抖等待 8 秒：留足高通 MCFG/PDC 解压并覆写新卡配置文件的时间
        sleep 8
        SETTLED_SIG="$(get_sim_sig)"
        if [ "$SETTLED_SIG" != "$CUR_SIG" ]; then
            PREV_SIG="$SETTLED_SIG"
            continue
        fi

        if is_sim_settled; then
            # 记录本次处理所依据的卡槽签名；换了卡的槽位重置配置档计数（MBN 激活次数/IMS 退避）
            HANDLED_S0="$(get_slot_sig 0)"; HANDLED_S1="$(get_slot_sig 1)"
            [ "$HANDLED_S0" != "$DONE_S0" ] && profile_reset_slot_state 0
            [ "$HANDLED_S1" != "$DONE_S1" ] && profile_reset_slot_state 1
            if [ ! -f "$DISABLED_FLAG" ] && profile_pre_swap; then
                # PDC 激活会立刻把新 MBN 的 EFS 项写入，但基带真正重启往往滞后 30-50 秒。
                # 不等它：马上在新 EFS 上做合并，并用 QMI 刷新把「重载 SIM + 应用新 MBN」合成同一次中断，
                # 整体从 SIM 加载到 Wi-Fi 通话恢复约 30 秒。
                sleep 2
                log_msg "INFO: [sim_hot_swap] profile MBN activated, merging EFS on the new config right away"
            fi
            SCOPE="$(swap_scope)"
            apply_patch_and_refresh "sim_hot_swap" "$SCOPE"
            # 以「本次处理时」的签名作为基线，而不是处理结束后的当前值：
            # 若处理期间（刷新/等待的几十秒内）用户又换了一张卡，下一轮能立刻发现并再处理一次
            PREV_SIG="$SETTLED_SIG"
            DONE_S0="$HANDLED_S0"; DONE_S1="$HANDLED_S1"
            SAW_CHANGE=0
            if [ "$(get_sim_sig)" != "$SETTLED_SIG" ]; then
                log_msg "INFO: [sim_hot_swap] SIM changed again during processing, re-evaluating"
            fi
        fi
    fi
done
