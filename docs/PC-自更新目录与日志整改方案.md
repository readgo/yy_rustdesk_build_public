# PC 自更新目录与日志路径整改方案

> 状态：已实施（代码改动在 yy_rustdesk `src/ota_install_pc.rs`、`src/ipc.rs`、
> `src/platform/windows.rs`、`libs/hbb_common/src/config.rs`）。
> 适用：yy-desk / yy-control 的 Windows zip 绿色版、Linux tar.gz 目录版。
> 不在范围：Android APK、Linux AppImage（AppImage 原地覆盖，无路径漂移）。

---

## 结论

自更新落地目录从「每次新建版本目录」改为「固定 `current` + 单个 `previous` 回滚点」；
日志从用户隐藏目录改到安装根 `logs/`；Windows 命名管道创建失败增加重试。

三项一起解决：**OTA 后进程秒退**、**OTA 后防火墙放行失效**、**日志落点漂移**。
Linux 只涉及前两项中的目录与日志（无防火墙层）。

---

## 一、问题与证据

### 1.1 OTA 后进程秒退（Windows）

日志时序（2026-12-04 08:55，v3.0.130 实测）：

```
08:55:36.898  new version extracted to C:\Users\jing\yy-desk\yy-desk-windows-x86_64-v3.0.130-1
08:55:37.312  scheduled relaunch via schtasks ... (delayed=3s)
08:55:39.422  old process exit for self-update handover
08:55:40.727  ERROR Failed to start ipc_cm server at path \\.\pipe\yy_light\query_cm: 拒绝访问。 (os error 5)
08:55:40.727  ERROR Failed to start cm ipc server: 拒绝访问。 (os error 5)
08:55:40.727  INFO  quit cm
```

代码链路是确定的：

```
ui_cm_interface::start_listen → ipc::new_listener("_cm") 返回 Err
  → log "Failed to start cm ipc server"
  → quit_cm()
  → platform::quit_gui()
  → Windows: std::process::exit(0)
```

**建管道被拒的原因**：旧进程 08:55:39.422 退出，vbs 只等 3 秒，新进程 08:55:40.715 就起来，间隔 1.3 秒。推断旧进程尚未完全释放命名管道，新进程对同名管道设置安全属性时被拒。

> 这一条是**推断**：本地无 Windows 环境，无法实测管道释放时序。但「失败即 exit(0)」是代码事实，重试可以消除该竞态。

### 1.2 日志落点

| 平台 | 当前 | 目标 |
|---|---|---|
| Windows | `%USERPROFILE%\.yy_light\log` | `<base>\logs` |
| Linux 目录版 | `~/.local/share/logs/yy_light` | `<base>/logs` |
| Linux AppImage | `~/.local/share/logs/yy_light` | 保持（挂载点只读，无法写程序目录） |

`libs/hbb_common/src/config.rs` 的 `log_path()` Windows 分支写死 `.{APP_NAME}/log`，Linux 分支写死 `.local/share/logs/{APP_NAME}`，都不看程序位置。

### 1.3 防火墙放行失效（Windows）

`register_firewall_rule()` 注册的规则：

```rust
let rule_name = format!("yy_light_{}", get_app_name());   // 实际是 yy_light_yy_light
"program={}", exe_str                                      // exe 绝对路径
```

每次更新换目录 → exe 路径变 → 旧规则指向已不存在的路径 → 新 exe 没有入站放行。
`netsh advfirewall add rule` 需要管理员权限，普通用户必然失败：

```
08:45:50.695  WARN register_firewall_rule: add failed: （空）
```

当前代码只打印 stderr，netsh 的错误信息多数落在 stdout，所以日志是空的（此点为推断，需实测确认）。

### 1.4 目录漂移（两平台）

| 平台 | 每版目录形态 | 后果 |
|---|---|---|
| Windows | `<base>\<name>-v<ver>[-N]` | 防火墙规则、自启注册表都要跟着改；同名冲突产生 `-1/-2` 冗余目录 |
| Linux 目录版 | `<base>/<name>-v<ver>[-N]` | 自启 `.desktop` 的 Exec 路径要跟着改；目录持续堆积 |

Linux 不会出现"拒绝访问"：`ipc::new_listener` 在非 Windows 分支先调用 `check_pid` 删除旧 socket。所以 Linux 不需要管道重试，只需固定目录。

---

## 二、目标目录模型

```
<base>/
├── current/                 ← 唯一运行目录，路径永久不变
├── previous/                ← 上一版，回滚点（只留一份）
├── logs/                    ← 日志（本次新增）
└── .update/
    └── staging_<qid>/       ← 解压暂存，与 current 同盘，rename 原子切换
```

`<base>` 推导（沿用现有 `self_update_base_dir`，新增 `current` 识别）：

1. 取当前 exe 所在目录；
2. 目录名为 `current` → 取父目录；
3. 目录名形如 `xxx-v<数字>[.<数字>...][-N]` → 取父目录；
4. 结果必须在用户主目录下，否则回退 `~/yy_light`（历史兜底）。

`current` 固定后，防火墙规则、自启注册表、`.desktop` 的 Exec 全部只需写一次。

---

## 三、Windows 自更新流程

1. Rust 解压到 `.update\staging_<qid>`，`flatten_staging_single_subdir` 摊平。
2. 写 `pending_update.json`（位置不变，仍在 `%APPDATA%\yy_light\ota`）。
3. 写 `relaunch.vbs`，编码改为 **UTF-16LE + BOM**（wscript 原生支持）。现有实现按 ANSI 写、遇到非 ASCII 路径退回 schtasks 直启；改 Unicode 后中文用户名也走延迟切换。
4. vbs 逻辑：

```vbs
WScript.Sleep 5000
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
cur  = "<base>\current"
prev = "<base>\previous"
stg  = "<base>\.update\staging_<qid>"
exe  = cur & "\rustdesk.exe"

On Error Resume Next
If fso.FolderExists(prev) Then fso.DeleteFolder prev, True
Err.Clear
If fso.FolderExists(cur) Then fso.MoveFolder cur, prev
If Err.Number <> 0 Then WScript.Quit 1          ' 归档失败：不动 current，旧版本继续跑
Err.Clear
fso.MoveFolder stg, cur
If Err.Number <> 0 Then
  fso.MoveFolder prev, cur                       ' 上位失败：回滚
  WScript.Quit 1
End If
sh.Run """" & exe & """", 1, False
```

5. schtasks 创建一次性任务并 `/run`（任务名 `yy_light_relaunch` 不变）。
6. OTA worker 全部步骤完成后 `exit(0)`（现有逻辑不变）。
7. 新进程启动 → 重写自启 → 补防火墙规则（路径未变则跳过）→ 对账 `pending_update.json`。

**为什么切换交给 vbs 而不是 Rust**：Windows 不能重命名正在运行的 exe 所在目录，必须等旧进程退出后再 rename。

---

## 四、Linux 自更新流程

Linux 允许 rename 正在运行 exe 所在目录（inode 保持），切换可在 Rust 内完成：

1. 解压到 `<base>/.update/staging_<qid>`，摊平。
2. 若 `previous` 存在 → 删除。
3. `rename(current, previous)`；`current` 不存在则跳过。
4. `rename(staging, current)`；失败则 `rename(previous, current)` 回滚并返回错误。
5. `chmod 755 current/<exe>`。
6. spawn `current/<exe>`，等 3 秒确认存活（现有逻辑保留）。
7. 旧进程由 `kill_old_instance` 清理，随后 exit。

AppImage 自更新**不改**：仍是归档旧 AppImage 到 `.update/.history/`，新文件覆盖原路径，本来就没有路径漂移。

---

## 五、日志路径规则

`Config::log_path()` 改为：

1. 计算 `portable_base()`：exe 父目录；若目录名为 `current` 或 `xxx-v<ver>[-N]`，取父目录；必须在 home 之下。
2. 尝试 `create_dir_all(base/logs)`，成功即返回该路径。
3. 失败则回退原路径。

| 场景 | 结果 |
|---|---|
| Windows 绿色版 `C:\Users\jing\yy-desk\current\rustdesk.exe` | `C:\Users\jing\yy-desk\logs` |
| Windows 安装版 `C:\Program Files\...` | 回退 `%USERPROFILE%\.yy_light\log` |
| Linux 目录版 `~/yy-desk/current/yy-desk` | `~/yy-desk/logs` |
| Linux AppImage `/tmp/.mount_xxx/usr/bin/yy-desk` | 回退 `~/.local/share/logs/yy_light` |

旧日志不迁移：新目录首次启动即新建，`~/.yy_light/log` 与 `~/.local/share/logs/yy_light` 留在原位，人工清理。

---

## 六、命名管道创建重试（仅 Windows）

`ipc::new_listener` 在 `endpoint.incoming()` 返回错误时，按错误文本匹配决定是否重试：

- `os error 5`
- `Access is denied`
- `拒绝访问`

重试 12 次、间隔 500ms（合计 6 秒），仍失败才返回 Err。
Linux 分支不变（已有 `check_pid` 清理旧 socket）。

配合 vbs 延迟 3s → 5s，覆盖旧进程退出与内核回收管道的窗口。

---

## 七、防火墙（Windows）

1. 规则名改为固定 `yy_desk_pc`（当前是 `yy_light_yy_light`）。
2. 添加前删除同名旧规则，并清理历史名 `yy_light_yy_light`。
3. 失败时同时打印 stdout 与 stderr，避免日志为空。
4. `current` 路径固定后，**放行一次即可长期有效**，后续 OTA 不再需要重新放行。
5. 首次仍需管理员执行一次；非管理员时日志明确写「需管理员放行一次」，不静默。

交付文档里给出、由人工执行的命令（脚本不自动执行）：

```
netsh advfirewall firewall add rule name="yy_desk_pc" dir=in action=allow program="<base>\current\rustdesk.exe" enable=yes profile=any
```

---

## 八、改动文件清单

| 文件 | 位置 | 改动 |
|---|---|---|
| `libs/hbb_common/src/config.rs` | 新增 `portable_install_base()` / `is_version_dir_name()`；`log_path()` 两平台分支 | 优先 `<base>/logs`，建目录失败或不满足「在 home 下 + 目录名为 current/版本目录」时回退原路径 |
| `src/ota_install_pc.rs` | 新增常量 `CURRENT_DIR` / `PREVIOUS_DIR` / `LOGS_DIR` | 目录名单一来源 |
| `src/ota_install_pc.rs` | `self_update_base_dir()` | 识别 `current` 目录名；版本目录识别兼容 `-N` 序号尾巴（`…-v3.0.130-1`） |
| `src/ota_install_pc.rs` | `pc_install_dir_self()` | 目标固定 `<base>/current`，不再调 `unique_dir`；Linux 内直接 rename 切换 + 失败回滚；Windows 只备好 staging 交 vbs |
| `src/ota_install_pc.rs` | 新增 `self_exe_in()` | 按「当前进程名 → yy-desk / yy_light / rustdesk / yy_control」定位新包主程序，兼容改名 |
| `src/ota_install_pc.rs` | `relaunch_in_dir()` | 参数改为 (`base`, `staging`, `exe_name`)；Windows 写 UTF-16LE vbs + schtasks，延迟 5s；Linux spawn `current/<exe>` |
| `src/ota_install_pc.rs` | 新增 `windows_handover_vbs()` / `write_utf16le()` | vbs 做「归档 → 上位 → 回滚 → 启动」，过程写 `.update\handover.log` |
| `src/ota_install_pc.rs` | `cleanup_stale_self_dirs()` | 去掉 `keep_target` 参数；显式保留 `current` / `previous` / `logs` / `.update` |
| `src/ipc.rs` | `new_listener()` | Windows 上 `os error 5` 等访问被拒错误重试 12 次 × 500ms |
| `src/platform/windows.rs` | `register_firewall_rule()` | 规则名固定 `yy_desk_pc`、清历史名 `yy_light_<app_name>`、失败时打印 stdout+stderr 并给出放行命令 |

运行时行为变化：

- 更新后安装路径不再带版本号，固定为 `<base>/current`；
- 日志目录变为 `<base>/logs`；
- 首次更新后，旧的按版本命名的同族目录会在下一次更新时被清理（`current` / `previous` 之外）；
- Windows 每次交接的成败与原因追加在 `<base>\.update\handover.log`。

---

## 九、迁移与回滚

**首次迁移**：`current` 不存在，vbs 第 2 步跳过归档，直接把 staging 改名成 `current`。
旧目录（如 `yy-desk-windows-x86_64-v3.0.130`）继续保留，下一次更新时由 `cleanup_stale_self_dirs` 删除。

**自动回滚**：vbs 中 `MoveFolder stg, cur` 失败时，立即把 `previous` 改回 `current` 并退出，旧版本继续可用。

**手工回滚**：

1. 停进程；
2. `current` 改名 `current.bad`；
3. `previous` 改名 `current`；
4. 启动 `current/<exe>`。

---

## 十、验收标准

Windows（连推两版，如 v3.0.131 → v3.0.132）：

| # | 检查 | 通过判据 |
|---|---|---|
| 1 | 首次 OTA 后路径 | `%USERPROFILE%\yy-desk\current\rustdesk.exe` 存在，且进程从该路径运行 |
| 2 | 第二次 OTA 后路径 | 仍是同一路径，未出现 `current-1` |
| 3 | 进程存活 | 第二次 OTA 后 30 秒进程仍在，日志无 `quit cm` |
| 4 | 日志落点 | `%USERPROFILE%\yy-desk\logs` 有新日志，`~\.yy_light\log` 无新增 |
| 5 | 防火墙 | 管理员放行一次后，连续两次 OTA 均无需再放行，远端可连 |
| 6 | 回滚点 | `previous` 存在且为上一版 |

Linux 目录版（连推两版）：

| # | 检查 | 通过判据 |
|---|---|---|
| 1 | 路径 | `~/yy-desk/current/yy-desk` 存在，两次 OTA 不变 |
| 2 | 自启 | `~/.config/autostart/*.desktop` 的 `Exec` 指向 `.../current/...` |
| 3 | 日志 | `~/yy-desk/logs` 有新日志 |
| 4 | 回滚点 | `~/yy-desk/previous` 为上一版 |

---

## 十一、明确不做的事

- **不改 `YY_APP_NAME`**：它决定配置目录与设备 ID，改了平台会认为是新设备。管道名、托盘名继续显示 `yy_light`。
- **不改配置目录**：`%APPDATA%\yy_light` / `~/.config/yy_light` 保持，设备身份不变。
- **不迁移历史日志**。
- **不改 AppImage 自更新**：原地覆盖，无路径漂移。
- **不给非管理员自动提权**：UAC 弹窗在无人值守设备上无人点，只会让情况更糟。
