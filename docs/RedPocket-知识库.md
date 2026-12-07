# VoWiFiX · RedPocket / AT&T MVNO 集成知识库

> 分支：`redpocket`（https://github.com/yuanluow/VoWiFiX/tree/redpocket），基于上游 iniwex/VoWiFiX v1.0.6（提交 `0d71dc9`）。
> 当前版本：**v1.1.1**（versionCode 111），最后提交 `35b4fcd`，日期 2026‑12‑07。
> 相对上游共改动 17 个文件，+2013 / −38 行；本文记录全部新增代码的设计、数据流、实测结论和踩过的坑。

---

## 0. 目标与设备

| 项目 | 值 |
| --- | --- |
| 设备 | OnePlus 15（ColorOS，高通，GKI 平台，`diag-router` 后端，基带 `Q_V1_P14`） |
| 卡 0（eSIM 槽 0） | RedPocket（AT&T 网 MVNO），PLMN **310280**，subId 3 |
| 卡 1 | Vodafone UK / Voxi，PLMN **23415**，subId 2 |
| 目标 | 在英国用 RedPocket 做 Wi‑Fi Calling：显示名 **AT&T WiFi**，无 Wi‑Fi 时借卡 1 流量跨卡注册；卡 0 **零蜂窝驻网**（锁空网 00101），切回 Voxi 时自动放行蜂窝、名称恢复 |
| 基带配置（MBN） | 墨西哥 AT&T `mcfg_sw.mbn`（允许漫游 VoWiFi），SHA‑1 `fd45005e1fba5cadc0f562078c7e8fbd6fec6987`；基带自动匹配的是美国 AT&T `44c987fc…`（禁漫游 VoWiFi）；Voxi 为 `828c4863…` |

---

## 1. 总体架构（相对上游新增部分）

```
com.android.phone 进程（LSPosed）
 ├─ CarrierConfigHook ──► CarrierProfile.injectOrStrip()   运营商名 / 跨卡 IMS / vodata 注入或剥离
 ├─ CellBlockHook      ──► 锁空网 00101、重载后重锁、ServiceState 确认、RIL 在途请求去重
 └─ EsimSwitchHook     ──► eSIM 切换前先撤 IMS 注册（避免 IWLAN 去注册超时报"切换失败"）

/data/adb/modules/vowifix（KernelSU 模块）
 ├─ service.sh 守护   ──► 监听 gsm.sim.state/PLMN 变化 → MBN 预切换 → EFS 合并 → QMI 刷新 → IMS 看门狗
 ├─ system/bin/vowifix-efs ──► Diag EFS 读写 + QRTR QMI_VS 刷新 + QMI PDC（MBN 查询/加载/选择/激活/feature）
 └─ mbn/att_mx_310280.mbn   ──► 随模块分发的墨西哥 AT&T MBN

/data/adb/vowifix（数据目录）
 ├─ cell_block.conf       SLOT0_BLOCK/SLOT1_BLOCK/EXEMPT_CN_460/SLOT0_PLMN/SLOT1_PLMN
 ├─ carrier_profile.conf  ATT_ENABLED/ATT_PLMNS/ATT_NAME/ATT_MBN
 ├─ service.log           守护日志
 ├─ diag.lock / watcher.pid / watcher.disabled / .boot_done
 └─ slot*_orig*.bin       EFS 原始备份（按时间戳归档）
```

Settings.Global 控制键（守护写入，Hook 读取，ContentObserver 实时生效）：

| 键 | 含义 |
| --- | --- |
| `vowifix_cell_block_slot0/1` | 该槽位开启禁蜂窝 |
| `vowifix_cell_block_plmn0/1` | 规则绑定到的 SIM PLMN（逗号分隔，空=不绑定） |
| `vowifix_cell_exempt_cn` | 国内 460 卡自动豁免 |
| `vowifix_modem_raf_slot0/1` | Hook 回报的基带 RAF（供控制台显示） |
| `vowifix_profile_att` / `_plmn` / `_name` / `_mbn` | AT&T 配置档开关、匹配 PLMN、显示名、MBN 保持 |

---

## 2. LSPosed 侧代码

### 2.1 `CarrierProfile.java`（新增，271 行）

- `matchesSlot(ctx, slot)` / `matchesSub`：读 `vowifix_profile_att*`，按 SIM 的 `gsm.sim.operator.numeric` 与 PLMN 列表匹配。
- `inject(ctx, bundle)`：命中时写入
  `carrier_name_string=AT&T WiFi`、`carrier_name_override_bool=true`、`wfc_carrier_name_override_by_pnn_bool=false`、
  `carrier_cross_sim_ims_available_bool=true`、`enable_cross_sim_calling_on_ux_bool=true`、ColorOS 专有 `carrier_oplus_vodata_trigger_reason`，并自动打开用户级跨卡开关（`cross_sim_calling_enabled`）。
- `PROFILE_KEYS[]` + `strip(ctx, bundle)`（v1.1.1）：当该 sub 不再匹配、且 bundle 里 `carrier_name_string` 仍等于配置档名称时，移除全部配置档键。**修复换成 Voxi 后状态栏仍显示 "AT&T WiFi"** 的问题（CarrierConfig 缓存复用了旧 override）。
- `injectOrStrip()`：统一入口，`CarrierConfigHook` 的 `applyToOverrideArray` 与 `CarrierConfigManager` 客户端 Hook 都调用它。

### 2.2 `CarrierConfigHook.java`（+35 行）

在 `OplusCarrierConfigLoader` / `CarrierConfigLoader` 的 override 数组写回处以及 `CarrierConfigManager.getConfigForSubId` 返回处调用 `CarrierProfile.injectOrStrip`，保证 Settings / 状态栏 / IMS 三条读取路径一致。

### 2.3 `CellBlockHook.java`（+294 行，核心）

状态（均按槽位数组，`STATE_LOCK` 保护）：

| 字段 | 作用 |
| --- | --- |
| `MANAGED_BLOCKED` | 本 Hook 正在管理该槽的锁网 |
| `LAST_LOCK_TRIGGER_MS` / `LOCK_DEBOUNCE_MS=12s` | 普通节流 |
| `RELOCK_AFTER_RELOAD` / `RELOCK_SINCE_MS` / `RELOCK_RETRY_MS=3s` / `RELOCK_MAX_MS=90s` | SIM 重载后的重锁模式 |
| `LAST_LOCK_SEND_MS`（1 s 去重） | 同一时刻多路触发只发一次 |
| `LOCK_REQ_OUTSTANDING_SINCE_MS` / `LOCK_REQ_TIMEOUT_MS=30s` | RIL 在途请求，未应答不重发 |
| `GUARD_PERIOD_MS=4s` | 周期守护 |

关键流程：

1. **规则绑定 PLMN**：`shouldInterceptSlot()` 要求 SIM 状态 READY/LOADED 且 `gsm.sim.operator.numeric` 命中 `vowifix_cell_block_plmnN`；Voxi 加载时自动 `restoreAutoNetworkSelection`。
2. **重载检测** `isSlotReloading()`：`gsm.sim.state` 为 NOT_READY/PIN 等中间态 → 置 `RELOCK_AFTER_RELOAD`、记录 `RELOCK_SINCE_MS`、清零节流与在途标记，日志 `SIM reloading (...)`；READY 且已有 PLMN 不算重载（允许在 READY 时刻立刻锁网）。
3. **SIM 广播接收器** `registerSimStateReceiver()`：监听 `SIM_STATE_CHANGED` / `SIM_CARD_STATE_CHANGED` / `SIM_APPLICATION_STATE_CHANGED`，READY 后 ~0.2 s 触发 `scheduleSyncAllPhones`。
4. **重锁直到确认**：`reconcileSlotSelectionIfNeeded` 与 `scheduleSyncAllPhones` 中，`isAlreadyLockedOnBlockPlmn()`（ServiceState 手动选网 + WWAN 脱网）成立才清除重锁标记（日志 `relock confirmed by ServiceState`）；未确认时重锁模式按 3 s 重试，90 s 超时退回普通节流（`relock window expired`）。
5. **在途请求**：`applyManualBlockPlmn` 给 `Phone.selectNetworkManually(opInfo, persist=false, Message)` 传回调，`LOCK_RESULT_HANDLER` 记录应答耗时与错误（`manual selection answered after N ms`）；未应答（≤30 s）不重发，SIM 重载时标记清零。
6. **非管理卡**：`clearRelockState()` 在槽位判定为不拦截时清掉重锁与在途状态，避免 90 s 窗口从 Voxi 阶段开始计时。
7. **启动注册**：进程起来 5 s 后主动 `ensureObserverAndReportRaf`（ContentObserver + 广播接收器 + 周期守护），拿不到 Phone Context 时回退 `ActivityThread.currentApplication()`，每 30 s 打一次未注册状态。
8. **拦截**：`Phone.setNetworkSelectionModeAutomatic` / `RIL.setNetworkSelectionModeAutomatic` 对受管槽位直接吞掉并回成功，日志 `blocked ...`。

### 2.4 `EsimSwitchHook.java`（新增，120 行）

Hook `EuiccController.switchToSubscription*`（6 个重载）：若目标端口对应的槽位被禁蜂窝管理或命中配置档，先 `ImsManager.setWfcSetting(false)`/撤销 IMS 注册，25 s 后恢复。解决纯 IWLAN 注册态下 SIP 去注册超时导致 ColorOS 提示「停用失败 / 切换失败」。

### 2.5 `MainActivity.java`（+303 行）/ `TelephonyProbe.java`（+56 行）

控制台新增：
- 「禁蜂窝」每卡开关旁的「仅限当前这张卡」（写 `SLOTn_PLMN`）；
- 「AT&T 配置档」卡片：启用、MBN 保持、当前基带配置 ID、立即重新应用（调用 `profile_apply_now`）；
- 诊断区显示配置档匹配状态、当前 MBN、IMS 注册态（AOSP 通用探测，不依赖 ColorOS 接口）。

### 2.6 `CellBlockConfig.java`（+59 行）
新增 `KEY_BLOCK_PLMN_PREFIX`、`slotPlmnKey()`、PLMN 列表解析与匹配工具。

---

## 3. Root 模块侧代码

### 3.1 `root-module/service.sh`（+354 行）

新增函数与职责：

| 函数 | 作用 |
| --- | --- |
| `load_carrier_profile` / `sync_carrier_profile` | 读 `carrier_profile.conf` → 写 Settings.Global |
| `sync_cell_block_rules` | 读 `cell_block.conf`（含 `SLOTn_PLMN`）→ 写 Settings.Global |
| `profile_slot_match` / `slot_cell_blocked` / `wfc_user_enabled` | 判定条件 |
| `profile_mbn_active` / `profile_mbn_ensure` | `vowifix-efs mbn selected` 查询、`mbn ensure <file>` 激活（`MBN_CURRENT`/`MBN_LOADED`/`MBN_ACTIVATED` 输出） |
| `profile_pre_swap` | 切卡/开机时 **先** 切 MBN（基带每次启用 RedPocket 都会自动选回美国 AT&T MBN），返回 0 表示发生了激活（基带会重载） |
| `profile_tick` | 每轮巡检：MBN 保持（每张卡最多 3 次激活，超限 WARN）+ IMS 看门狗 |
| `ims_restart` | WFC 开着、蜂窝已锁/仅 IWLAN 却 45 s 未注册 → `cmd phone ims disable/enable`，退避 30 s→30 min，每第 3 次改用 MCFG 刷新 |
| `profile_reset_slot_state` | 换卡时重置该槽的 MBN 激活计数与看门狗状态 |
| `swap_scope` | 只处理发生变化的卡槽（`patch slot0` + `refresh slot0`），卡 1 换 eSIM 不再踢卡 2 |
| `apply_patch_and_refresh` | EFS 合并 → 等 6 s 落盘 → QMI_VS 0x8e 刷新 |

热切卡处理顺序（v1.1.1）：
1. 侦测 `get_slot_sig`（state|PLMN|ISO）变化并等待稳定；
2. 记录 `HANDLED_S0/S1`（处理开始时的签名），`profile_reset_slot_state`；
3. `profile_pre_swap`：如需则激活墨西哥 MBN（基带重载一次）；
4. `apply_patch_and_refresh`：在新 MBN 上合并 EFS 并刷新（第二次重载）；
5. 处理完比较签名，若期间 SIM 又变了 → 日志 `SIM changed again during processing, re-evaluating` 并重跑。
   （修复了 v1.1.0 在 40 s 处理窗口内漏掉一次切卡、MBN 停在美国配置导致 WFC 不注册的 bug。）

开机路径同样先 `profile_pre_swap` 再 `apply_patch_and_refresh "boot"`。

### 3.2 其他
- `customize.sh` / `module.prop`：版本 v1.1.1；`mbn/att_mx_310280.mbn` 随包分发。
- `uninstall.sh`：卸载时额外清理 `vowifix_profile_*` 与 `vowifix_cell_block_plmn*` 键。

---

## 4. `efs-tool/vowifix_efs.c`（+524 行）

QMI PDC（服务 0x24）走纯内核 QRTR（`AF_QIPCRTR`），无需 libqmi：

| 子命令 | QMI 消息 | 说明 |
| --- | --- | --- |
| `mbn selected [slot]` | GET_SELECTED_CONFIG 0x22 | 打印 `MBN_CURRENT sub=N id=<sha1>`；TLV 0x11=当前，0x12=待生效（仅不同时出现）；`VX_PDC_DUMP=1` 打印全部 TLV |
| `mbn info <id>` | GET_CONFIG_INFO 0x28 | 配置版本/描述 |
| `mbn load <file>` | LOAD_CONFIG 0x26 | 分片上传 MBN，配置 ID 即文件 SHA‑1 |
| `mbn select <id> [slot]` | SET_SELECTED_CONFIG 0x23 | 设为待生效 |
| `mbn activate [slot]` | ACTIVATE_CONFIG 0x27 | 激活（基带重载） |
| `mbn ensure <file> [slot]` | 以上组合 | 已是目标则 `MBN_CURRENT`，否则 load→select→activate，输出 `MBN_ACTIVATED` |
| `mbn feature [slot]` | GET_FEATURE 0x2D | 打印 selection_mode / refresh_mode / carrier / flexmap |
| `mbn setfeature <sel|-> <refresh|-> [slot] [carrier|-] [flexmap|-]` | SET_FEATURE 0x2E | 写 feature（实测无效，见 §6） |

实现要点：`pdc_dump_tlvs()`、`pdc_get_feature()`、`pdc_set_feature()`、`pdc_tlv_u32()`；指示（indication）回包用同一 QRTR socket 等待 `ind` 0x22/0x27 等；错误码 3 = 基带拒绝。
编译：`zig cc -target aarch64-linux-musl -static -O2 -Wl,-z,max-page-size=16384`，产物 123400 字节，`--self-test` 通过。

---

## 5. 实测时间线（2026‑12‑07，Voxi → RedPocket）

| 时刻（相对） | 事件 |
| --- | --- |
| 0 s | `EuiccController.switchToSubscription`，EsimSwitchHook 先撤 IMS |
| +1 s | `UNSOL_SIM_REFRESH`，SIM NOT_READY；基带自动选择美国 AT&T MBN（44c987fc） |
| +5 s | SIM READY → CellBlockHook 立即发 `SET_NETWORK_SELECTION_MANUAL 00101` |
| +20 s | service.sh `profile_pre_swap` 激活墨西哥 MBN → MCFG 重载（第二次） |
| +23 s | 守护在新配置上合并 EFS |
| +28 s | 基带才应答 +5 s 那条手动选网（延迟约 23 s）；随后约 4 s 短暂驻留 EE（23430） |
| +34 s | EFS 刷新 → 第三次重载；READY 后重锁，`relock confirmed by ServiceState` |
| +41 s | WFC 注册（IWLAN），状态栏 AT&T WiFi，卡 0 脱网手动态 |

v1.1.0 时同一流程约 **2 分钟** 才脱网；现在 **约 41 s** 全部完成，且 WFC 与脱网几乎同时。

---

## 6. 结论与死路（不要再试）

1. **PDC 自动选择无法关闭**：设备 `selection_mode=3（IIN+IMSI）`，`refresh_mode=1`。`setfeature 0` 被拒（错误 3），1/2/3 接受但回读不变。每次启用 RedPocket 基带必然先选美国 MBN，所以"先切 MBN 再合并 EFS"是最少重载次数的方案（3 次重载：初始、MBN 激活、EFS 刷新）。
2. **待生效选择 + 厂商刷新不激活 MBN**：`select` 后做 QMI_VS 0x8e（cfg=1 act=1）不会应用 pending 配置，必须 `activate`。
3. **MCFG 重载期间基带不处理手动选网**：请求会排队 20 多秒后才应答，重载结束后基带先自动驻网约 4～6 s，再处理手动请求。Android 侧无法消除这 4 s 窗口；EFS 刷新的重载反而是把它踢下网的动作。缩短 `service.sh` 的 6 s 落盘等待可以压缩窗口，但有 EFS 未写稳的风险，不建议。
4. **MEP 端口重映射 Hook**：不可行，已放弃。
5. **Android 不会在重载时主动下发自动选网**：驻网是基带自己做的，所以拦截 `setNetworkSelectionModeAutomatic` 对这个窗口无帮助。
6. **LSPosed 模块日志会丢行**：高负载时段（切卡、进程重启）logcat 丢弃行，`/data/adb/lspd/log/verbose_*.log` 里计数器跳号可证。验证以 `getprop gsm.operator.numeric`、`dumpsys telephony.registry` 的 `isManualNetworkSelection` 和 RIL 抓包为准。
7. **更新 APK 后不要立刻 kill phone 进程**：LSPosed 还没更新模块信息，新进程可能不注入；隔几秒再重启进程或直接重启手机。
8. **kill com.android.phone 会触发守护误判为热切卡**（SIM 状态抖动）并重跑 EFS 补丁（全部 ALREADY_PATCHED），无害。

---

## 7. 构建与发布（Windows，无 WSL）

工具链（全部便携解压，无需安装）：JDK 21、Gradle 8.11.1、Android SDK（platforms;android-35 + build-tools;35.0.0，许可哈希文件写在 `sdk/licenses/`）、AGP 8.7.3、zig 0.17.1。

```powershell
# vowifix-efs（静态 arm64）
zig cc -target aarch64-linux-musl -static -O2 -s -Wl,-z,max-page-size=16384 efs-tool\vowifix_efs.c -o root-module\system\bin\vowifix-efs
```

```powershell
# APK
gradle -p lsposed-module assembleRelease --no-daemon
```

```powershell
# 模块 zip（必须从 root-module 目录内按条目名打包，不能带 "./" 前缀，否则 ksud "Unable to extract zip"）
tar.exe -a -cf dist\VoWiFiX-v1.1.1.zip -C root-module customize.sh mbn META-INF module.prop service.sh system system.prop uninstall.sh
```

注意事项：
- `service.sh` 含中文，**绝不能**用 PowerShell 的 `Get-Content | Set-Content` 回写（会乱码、加 BOM、CRLF）。用 adb push / git / `[IO.File]` UTF‑8 无 BOM。仓库已设 `core.autocrlf=false`。
- 调试签名换机器后 APK 签名不同，需先 `pm uninstall io.iniwex.vowifix` 再安装。
- `ksud module install <zip>` 安装到 `modules_update`，重启生效；热更新可直接 push `service.sh` 到 `/data/adb/modules/vowifix/` 并 `kill` 守护（watcher.pid）让 `service.sh` 重新拉起。

---

## 8. 日常排查速查

```sh
# 守护日志
tail -n 30 /data/adb/vowifix/service.log
# 当前 MBN / feature
/data/adb/modules/vowifix/system/bin/vowifix-efs mbn selected 0
/data/adb/modules/vowifix/system/bin/vowifix-efs mbn feature 0
# 锁网状态
getprop gsm.sim.state; getprop gsm.operator.numeric
dumpsys telephony.registry | grep -oE "isManualNetworkSelection=[^,]+|mVoiceRegState=[^,]+|getRilDataRadioTechnology=[^,]+"
# 模块日志（CellBlock/Profile/EsimSwitch）
grep -hE "CellBlock|Profile\]|EsimSwitch" $(ls -t /data/adb/lspd/log/modules_* | head -n 1) | tail -n 40
# RIL 选网抓包
logcat -b radio | grep -E "SET_NETWORK_SELECTION|UNSOL_SIM_REFRESH|UNSOL_MCFG_REFRESH"
```

预期日志序列（切到 RedPocket）：`IMS taken down before switchToSubscriptionWithPort` → `SIM reloading (NOT_READY)` → `selectNetworkManually(00101)` → `[sim_hot_swap] slot0 MBN switched to profile config` → `profile MBN activated, merging EFS` → `refresh target=slot0 ... EFS_REFRESH_OK=1` → `relock confirmed by ServiceState`。

---

## 9. 提交历史（redpocket 分支，自上游 0d71dc9 起）

| 提交 | 内容 |
| --- | --- |
| 0aeabbb | v1.1.0：禁蜂窝按卡 PLMN 绑定与重载保持、AT&T 配置档、`mbn` PDC 子命令与墨西哥 MBN 保持、IMS 看门狗、控制台开关 |
| 64d913f | 切卡先切 MBN 再合并 EFS；MBN 激活计数仅在换卡时重置 |
| a40419f | MBN 激活后立刻合并 EFS 并一次刷新；守护周期 20 s→10 s |
| f461559 | CellBlock 进程启动后主动注册观察者与周期守护 |
| 5f06938 | EsimSwitchHook：切换前撤销 IMS 注册 |
| 1d5f2a4 | 切卡只修补/刷新变化的卡槽 |
| 92cea96 | 守护同一次开机内重启不再重复全量合并 |
| 24e09a3 | 配置档剥离失配的 AT&T 键；efs-tool PDC get/set feature |
| ba53e0b | v1.1.1：重载后立即重锁；处理期间不漏切卡 |
| d58ad4d | 开机先切配置档 MBN 再 EFS 补丁 |
| 46d2afb | 重锁直到 ServiceState 确认（3 s 重试 / 90 s 超时 / 1 s 去重） |
| 8fb59ac | 同时只允许一条在途锁网请求；非管理卡清重锁状态 |
| 35b4fcd | SIM 重载时清掉在途标记 |
