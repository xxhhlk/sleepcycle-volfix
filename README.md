# sleepcycle-volfix

Fixes the media volume not being restored after stopping a Sleep Cycle alarm — jailbreak tweak for iOS 13.

针对 Sleep Cycle 停止闹钟后媒体音量不还原问题的越狱插件。

- 目标环境：iPhone SE 2020 (iPhone12,8) / iOS 13.4.1 / unc0ver / Sleep Cycle 6.22.40 (20570)
- 包含两个 tweak：
  - `SleepCycleVolFix` — 修复插件
  - `SleepCycleDiag` — 只读诊断插件（只记录音频会话 / 路由 / 系统音量 / UI / 通知事件，不改任何状态）

## Bug 行为（实机诊断结论）

Sleep Cycle 响铃时会把系统媒体音量设为闹铃音量（实测 0.700）：

- **贪睡**时 App 自己会把音量还原到监测开始时的原值（移动手机触发贪睡同样生效）；
- **停止**闹钟时 App 不还原，音量停留在 0.7；
- 蓝牙场景下，App 响铃时的会话重建 / 外放 override 还会把 0.7 留进"内置扬声器"路由记忆，之后断开蓝牙时扬声器会带着 70% 出现。

## 修复逻辑

1. 开始监测时记录当前输出设备 + 媒体音量（按设备建表）；监测中、响铃前的路由切换补记新设备音量。
2. 响铃 / 贪睡期间不干预（App 贪睡自身的还原不受影响，也不会把 App 调高后的目标音量覆盖成原值）。
3. 停止判定：`GMApp.SleepViewController` 消失（伴随 `GMApp.StartAlarmViewController` 出现 / 播放停止 / 引擎停止 / 会话释放；贪睡与解锁都不会触发页面切换）。
4. 停止时：
   - 内置扬声器 → 媒体音量设 0；
   - 其他设备且有该设备的记录 → 恢复原音量；
   - 无记录 / 输出不明确 → 不改动。
5. （0.1.1）若停止发生在蓝牙 / 耳机上：挂一次性收尾——之后路由回到内置扬声器时，若带出的音量等于闹钟目标值（从 App 的滑杆写入学习得到），归 0；其他值一律不动。

## 目录结构

```
SleepCycleVolFix/   修复 tweak（产品）
SleepCycleDiag/     诊断 tweak（只读，排查/复现用）
```

日志（设备上）：

- `/var/mobile/Library/Logs/SleepCycleVolFix.log`（App 容器 Documents 内有镜像副本）
- `/var/mobile/Library/Logs/SleepCycleDiag.log`（诊断插件）

## 构建

theos（实测：macOS 10.15 VM + 新版 theos + iPhoneOS 13.7 SDK + Xcode 11 clang）：

```sh
export THEOS=~/theos
make package THEOS=$THEOS \
  PREFIX=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/ \
  TARGET=iphone:clang:13.7:13.0 -j4
```

根目录为聚合构建（两个 tweak）；也可进入子目录单独 `make package`。

安装：

```sh
dpkg -i packages/*.deb
# 然后重启 Sleep Cycle
```

## 已验证场景（2026-12-26，短闹钟实机）

| 场景 | 结果 |
|---|---|
| A 扬声器：响铃 → 停止 | 停止后媒体音量 = 0 ✓ |
| B 贪睡（移动手机）→ 再次响铃 → 停止 | 贪睡时不触发；最终停止后 = 0 ✓ |
| C 蓝牙：响铃 → 停止 → 断开蓝牙 | 停止恢复蓝牙原音量；断开后扬声器归 0 ✓ |
| D 取消监测 / 响铃后才接入设备 | 不改动音量 ✓ |

## 已知限制

- 仅在 iOS 13.4.1 + Sleep Cycle 6.22.40 (20570) 实机验证；依赖 App 内部 Swift 类名（`GMApp.*`），App 更新后可能失效（可先用 `SleepCycleDiag` 复核事件再适配）。
- 停止判定依赖页面切换；若未来版本停止流程变化，可能识别不到。
- post-alarm 收尾状态仅保存在进程内；App 被杀后断开蓝牙不会自动收尾。
- 涉及闹钟叫醒功能，日常使用前请自行完成过夜验证，并保留备用闹钟。

## AI 使用限制（软 + 硬两层，参考 no-claude/guard）

- **硬**：[LICENSE](LICENSE) 为 "MIT + NO CLAUDE" —— 在 MIT 基础上明确禁止 Claude / Anthropic 产品使用本仓库代码，其余人保留 MIT 全部权利。
- **软**：机器可读的拒绝信号 —— [.claudeignore](.claudeignore)（全量忽略）、[robots.txt](robots.txt)（拒绝 ClaudeBot 抓取）、[AI_POLICY.md](AI_POLICY.md)（使用政策说明）。

