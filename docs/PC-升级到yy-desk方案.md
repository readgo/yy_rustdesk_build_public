# PC 端：AppImage 运行修复 + yy-light 自动升级到 yy-desk

## 一、结论

| # | 问题 | 根因 | 处理 |
|---|---|---|---|
| 1 | `yy-control-linux-x86_64-v3.0.130.AppImage` 启动即报 `symbol lookup error: libpango-1.0.so.0: undefined symbol: g_once_init_leave_pointer` | AppImage 只把 15 类系统库打进包、**没有 pango**。宿主 pango 1.56 是用 glib 2.80+ 编的，而包内 glib 是 22.04 的 2.72，压住了宿主 glib → 符号缺失 | AppImage 不再打包任何系统 GUI 库，与已跑通的 tar.gz 保持同一套宿主依赖 |
| 2 | 存量 `yy-light` 无法自动升到 `yy-desk` | 之前判定为"做不到"是错的。客户端本来就有第三方程序通道：包内放 `run.conf`，装完按它启动 | 发一个"迁移包"，以第三方程序身份投递；`yy-desk` 起来后自己完成归位、杀旧进程、接管自启、清旧目录 |

两项互不依赖，可以一起发一版验证。

---

## 二、AppImage 符号冲突

### 2.1 证据

在出错那台机器上解包 `v3.0.130` 实测：

| 检查项 | 结果 |
|---|---|
| 包内 `usr/lib/x86_64-linux-gnu/` | 29 MB，57 个系统库，含 `libglib-2.0.so.0`、`libgtk-3.so.0`、`libEGL/libGL/libdrm/libgbm` |
| 包内是否含 pango | **没有**（`find -name '*pango*'` 空） |
| 包内 glib 是否导出 `g_once_init_leave_pointer` | **0 个**（该符号 glib 2.80 才加） |
| 宿主 pango / glib | pango 1.56.0（需要 glib ≥ 2.80）/ glib 2.84.4 |

两种跑法对照（同一个解包目录，只改 `LD_LIBRARY_PATH`）：

```
# A) 用包里打进去的系统库 —— 复现报错
LD_LIBRARY_PATH=usr/lib/yy_control/lib:usr/lib/x86_64-linux-gnu  ./usr/lib/yy_control/rustdesk
→ symbol lookup error: /lib/x86_64-linux-gnu/libpango-1.0.so.0: undefined symbol: g_once_init_leave_pointer

# B) 只给自带的 lib/，系统库全用宿主 —— 正常进 GUI
LD_LIBRARY_PATH=usr/lib/yy_control/lib                          ./usr/lib/yy_control/rustdesk
→ flutter: restore lpos / active window changed，进程常驻不退出
```

结论：**只打一半的 GTK 栈比一个都不打更糟**。宿主的 pango 被包里的老 glib 顶掉，必然崩。

同一个坑还有两颗没爆的雷：

- `libgdk_pixbuf-2.0.so.0` 打进去了，但 loaders 是宿主目录下的 `.so`，它们会被 `LD_LIBRARY_PATH` 指到包内老 glib → 加载图片时同样报符号错误。
- `libEGL/libGL/libdrm/libgbm` 打进去了，这四个必须跟随宿主显卡驱动（mesa/nvidia），混版本会在建 GL 上下文时崩，且症状与显卡无关，极难排查。

### 2.2 改法

`build-all.yml` 的 `Package AppImage` 步骤：

1. 删掉整个 `for lib in ...; do cp ...` 循环，以及 `mkdir -p "$APPDIR/usr/lib/x86_64-linux-gnu"`。
2. `AppRun` 的 `LD_LIBRARY_PATH` 只保留 `$HERE/usr/lib/yy_control/lib`。

改完 AppImage = "带启动器的绿色包"，与 light 的 tar.gz 完全同一套依赖。

### 2.3 代价与边界

| 项 | 说明 |
|---|---|
| 依赖宿主 | GTK 3.24+ / glib 2.72+。发行版基线是 Ubuntu 22.04（GTK 3.24.33 / glib 2.72），22.04 之后的桌面发行版全部满足 |
| 与 glibc 基线一致 | 门禁已经把 glibc 钉在 2.34（= 22.04），比 22.04 更老的机器本来就跑不了，不存在"为了兼容老机器而必须自带 GTK"的场景 |
| 体积 | 少 29 MB 未压缩，压缩后预计少 10 MB 量级（当前包 43 MB，构建后以实测为准） |
| 不再需要维护库清单 | 清单式打包就是这次 bug 的来源：漏一个 pango 就整包崩，且只有到用户机器上才暴露 |

不选"打全 GTK 栈"：需要补 pango / pangocairo / harfbuzz / fontconfig / freetype / graphite2，还要为 gdk-pixbuf 生成 loaders 缓存，体积 +30 MB，且 `libGL/libEGL` 系列仍然必须排除，收益不抵复杂度。

---

## 三、yy-light 自动升级到 yy-desk

### 3.1 机制依据（全部是现有代码，不新造）

| 能力 | 位置 | 现状 |
|---|---|---|
| 区分自更新 / 第三方程序 | `ota_install_pc.rs` `is_self_update_item` | 按 `app_name` 前缀判定；不命中 `yy-desk-<平台>-` / `yy-light-<平台>-` 就走第三方分支 |
| 第三方程序安装 | `install_other_dir` | 落 `~/.<app>/apps/<基础名>/<基础名>-v<版本>/`，保留 5 个版本，`rename` 原子落位 |
| 包内启动约定 | `run_conf_launcher` | `run.conf` 第一行 = 主程序相对路径（拒绝绝对路径与 `..`），装完以该目录为工作目录启动 |
| 旧实例清理 | `ipc::kill_old_instance` | PC 全平台生效，杀掉同族其它进程（路径含 `yy_light` / `yy-desk`）并等 3 秒 |
| 自启接管 | `register_autostart_exclusive` | 每次启动重写自启指向当前 exe，并删同族旧条目 |
| 重启后结案 | `pending_update.json` | 新进程核对 `PC_LIGHT_VERSION == marker.version` 才报 success |

已在本机现存客户端 `v1.0.73` / `v1.0.79` 的 `librustdesk.so` 里确认：`run.conf`、`.staging_`、`pending_update.json`、`install_dir` 全部存在。**设备侧不需要先升级客户端，这套协议现成可用。**

### 3.2 迁移包结构

Linux（`targz`）：

```
yy-desk-migrate-linux-x86_64-v3.0.131/
├── run.conf          # 第 1 行: yy-desk      第 2 行: migrate=1
├── yy-desk           # 主程序（与绿色包同一个 bundle，改名后）
├── data/             # flutter 资源
├── lib/              # flutter 引擎与插件
└── upgrade-linux.sh  # 手工兜底，与绿色包同一份
```

Windows（`zip`）：

```
yy-desk-migrate-windows-x86_64-v3.0.131/
├── run.conf          # 第 1 行: yy-desk.exe   第 2 行: migrate=1
├── yy-desk.exe
└── data/ ...
```

两条硬约束：

1. **包内只能有一个可执行候选**。`run.conf` 缺失时客户端会退回"目录内第一个可执行文件"，多个 `.exe` 会挑错。Linux 侧 `yy-desk` 是唯一不带点的文件名，`upgrade-linux.sh` / `run.conf` 带点不会被选中。
2. **`run.conf` 第 2 行 `migrate=1`** 是给客户端看的标记：安装时看到它就写 `pending_update.json`，让新进程启动后能核对版本结案。老客户端只读第一行，多出来的行不影响。

### 3.3 mgmt 侧配置

| 字段 | 值 | 原因 |
|---|---|---|
| `app_name` | `yy-desk-migrate-linux-x86_64` / `yy-desk-migrate-windows-x86_64` | 必须以 `yy-desk-migrate-` 开头。写成 `yy-desk-linux-…` 会被判成自更新，走错分支 |
| `platform` | `linux` / `windows` | 平台过滤生效，Linux 包不会推给 Windows 设备 |
| `file_type` | `targz` / `zip` | 对应 `install_other_dir` |
| `install_dir` | **留空** | 这个字段被当成绝对路径直接用，`~` 不会展开；填了反而装错地方 |
| `package_name` | **留空** | 填 `com.carriez.yydesk` 会被判成自更新 |
| `version` | `3.0.131` | 归位目录名和结案校验都用它 |

操作顺序：上传包 → 建更新任务（选设备）→ 下发。

### 3.4 客户端执行流程

1. **下发**：mgmt 推 `install` 给旧 `yy_light`（v1.0.73/1.0.79）。
2. **安装**：走第三方分支，解压到 `~/.yy_light/apps/yy-desk-migrate-linux-x86_64/yy-desk-migrate-linux-x86_64-v3.0.131/`（老客户端没有版本目录模型时落在 `~/.yy_light/ota/yy_ota/`）。
3. **写结案标记**：检测到 `run.conf` 第二行 `migrate=1` → 写 `pending_update.json`（版本 3.0.131）。
4. **启动**：按 `run.conf` 拉起 `yy-desk`，工作目录为该版本目录。
5. **归位**（新增逻辑）：`yy-desk` 启动时发现自己的 exe 位于配置目录下的 `apps/` 或 `ota/` 临时区 →
   a. 在 `~/yy-desk/` 下建 `.staging_<queue_id>`，把当前目录整体拷进去；
   b. `rename` 成 `~/yy-desk/yy-desk-v3.0.131/`；
   c. 排定从新目录重启（Windows：`schtasks` + `run.vbs` 延迟 3 秒；Linux：直接 `spawn`）；
   d. 当前进程 `exit(0)`，把单实例位让出去。
6. **接管**：新位置进程启动 → `kill_old_instance()` 杀掉旧 `yy_light` → `register_autostart_exclusive()` 把自启改写为新路径并删除 `yy_light` 旧条目 → `pending_update.json` 校验版本一致 → 上报 success。
7. **清场**（best-effort，失败只记日志）：
   - 删 `~/.yy_light/apps/yy-desk-migrate-*` 临时目录；
   - 删 `~/yy_light/yy-light-*` 旧版本目录（旧进程已退出，可删）；
   - `~/.config/yy_light` **不动**（设备 ID、收藏、历史、服务器设置全部沿用）。

### 3.5 归位目录命名

`app_name` 仍是 `yy_light`（配置目录不能变，见 OTA 方案"明确不做 2"），产品目录名按下表映射：

| `app_name` | 产品目录 | 归位后目录 |
|---|---|---|
| `yy_light` | `~/yy-desk/` | `~/yy-desk/yy-desk-v3.0.131/` |
| `yy_light_yutomat` | `~/yy-desk-yutomat/` | `~/yy-desk-yutomat/yy-desk-v3.0.131/` |

归位后，后续常规自更新包（`app_name = yy-desk-linux-x86_64`）落在同一父目录，`cleanup_stale_self_dirs` 按 `yy-desk` 家族统一清理旧版本。

### 3.6 边界

| 场景 | 行为 |
|---|---|
| 重复推送同一版本 | `unique_dir` 加 `-1` 序号，不会覆盖正在跑的目录 |
| 归位中途断电/失败 | 旧目录与旧进程未动，下次推送重来；临时区残留由下次安装覆盖 |
| 用户在 `~/Downloads` 手动解压运行 | **不触发归位**（只认配置目录下的 `apps/`、`ota/`），沿用现有手工升级路径 |
| 迁移后仍保留旧 `yy_light` 快捷方式 | 指向已删目录，双击无效；自启已由新进程接管，不影响开机 |
| 迁移包推给 control 设备 | `is_self_update_item` 不命中、`assets/apps` 互不影响，但 control 不走 OTA 升级，只按平台过滤挡住 |

---

## 四、改动清单

| 文件 | 改动 |
|---|---|
| `.github/workflows/build-all.yml` | `Package AppImage` 删除系统库拷贝循环、`AppRun` 只留自带 `lib/`；新增 `Package migrate bundle` 步骤（在 light 的两个平台打包后，复制 bundle + 写 `run.conf` + 打迁移包），新增对应 upload artifact 与 Release 附件 |
| `src/ota_install_pc.rs` | 新增 `relocate_if_from_staging()`（检测 + 归位 + 重启 + 清理）；`run_conf_migrate_flag()` 解析 `run.conf` 第二行；`install_other_dir` 里按标记写 `pending_update.json` |
| `src/core_main.rs` | 启动段在 `kill_old_instance()` 之后、`start_server()` 之前调用归位，命中即退出 |
| `docs/OTA与构建问题整改方案.md` | "明确不做 4" 改为指向本文档（存量升级走独立迁移通道，不在自更新通道里做） |

产物命名（沿用现有规则，`{家族}-{平台}-{架构}-v{版本}.{扩展名}`）：

- `yy-desk-migrate-linux-x86_64-v3.0.131.tar.gz`
- `yy-desk-migrate-windows-x86_64-v3.0.131.zip`

---

## 五、验证

先在**本机**用现成的 v1.0.79 客户端验证，不进 CI：

| # | 操作 | 判据 |
|---|---|---|
| 1 | 手工造一个迁移包（复制 `~/yy_light/yy-light-linux-x86_64-v1.0.79/` + 改名 `yy-desk` + 写 `run.conf`），放到 `~/.yy_light/apps/yy-desk-migrate-linux-x86_64/yy-desk-migrate-linux-x86_64-v0.0.1/` | 目录结构就位 |
| 2 | 直接跑该目录的 `yy-desk` | 日志出现 `[relocate]`，约 3 秒内 `~/yy-desk/yy-desk-v0.0.1/yy-desk` 起来 |
| 3 | `pgrep -af yy_light` | 空 |
| 4 | `cat ~/.config/autostart/*.desktop` | `Exec` 指向 `~/yy-desk/yy-desk-v0.0.1/yy-desk`，无 `yy_light` 条目 |
| 5 | `ls ~/.yy_light/apps/` | `yy-desk-migrate-*` 已删 |
| 6 | `ls ~/.config/yy_light` | 设备 ID / 收藏 / 设置仍在 |

接着发一版 CI 验证 AppImage：

| # | 操作 | 判据 |
|---|---|---|
| 7 | 构建后跑 `pkg` 里的 AppImage | 进 GUI，无 `symbol lookup error` |
| 8 | `--appimage-extract` 后看 `usr/lib/x86_64-linux-gnu` | 不存在 |
| 9 | 日志 `maxGLIBC=2.34` | 仍达标 |

最后用 mgmt 对一台真机走完整链路（下发 → 归位 → 自启 → 版本上报）。

---

## 六、不做

1. 不把 AppImage 改成打全 GTK 栈——体积与维护成本不划算，且 `libGL/libEGL` 无论如何要排除。
2. 不改 `app_name`、不迁配置目录。
3. 不对 control 做 OTA 迁移——control 只发 AppImage，按原有方式替换。
4. 不删 `~/.config/yy_light`，也不需要任何配置迁移：新旧客户端共用同一份配置。
5. 不在迁移包里放 shell 包装器做主启动——Windows 上没有等价物，`run.conf` 直接指主程序，两端同一套。
