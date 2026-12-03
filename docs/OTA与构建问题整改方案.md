# OTA 与构建问题整改方案

| 项 | 内容 |
|---|---|
| 日期 | 2026-12-03 |
| 状态 | **已实施**（实施记录见第七节） |
| 涉及仓库 | `yy_rustdesk`（客户端源码）、`yy_rustdesk_build_public`（CI） |
| 触发方式 | 发布脚本 commit + 打版本 tag + 推 main，由 main 的 push 触发构建 |

---

## 一、结论摘要

1. **构建基线上移是事实，但不是本次主动降版本造成的。** 你机器上 `yy-light-linux-x86_64-v1.0.73` 与 `v1.0.79` 的 `librustdesk.so` 最高只要求 GLIBC 2.34；新包 `yy-desk-linux-x86_64-v3.0.121` 要求 2.39。同一个包目录里另外 12 个 `.so` 全部没有变化，**只有 Rust 这一个文件被抬高**。

2. **抬高只来自 3 个符号**，没有一个是业务代码写的：
   ```
   __isoc23_strtol   GLIBC_2.38  强符号
   pidfd_spawnp      GLIBC_2.39  弱符号  ← Rust 标准库自动行为
   pidfd_getpid      GLIBC_2.39  弱符号  ← Rust 标准库自动行为
   ```
   你机器 glibc 为 2.38。卡住的是 2.39 那两个符号——**弱符号同样会被拦**，因为 `ld.so` 校验的是版本节点是否存在，不看绑定强弱。

3. **Linux 侧必须让产物回到低基线，否则"以后能自我升级"无法成立。** 新进程起不来就退出，OTA 永远只能报"假成功"。这一点无法绕开。light 与 control 是同一个原因、同一批符号，两条线一起失败，只是 light 静默退出（`return 0`）所以看起来像能跑。

4. **回到低基线的方式不是在 runner 上降版本。** 历史上 `ubuntu-22.04` runner 已失败两次（`401a087` apt 源损坏、`1a577af` vcpkg 下载失败），失败点是 runner 镜像与 runner 侧网络。本方案给三个 Linux job 加 `container: ubuntu:22.04`（Docker 官方镜像，apt 源干净），`runs-on` 保持 `ubuntu-24.04`，配套 9 处容器适配。

5. **门禁从来是绿的，这才是 2.39 能发出去的真正原因。** `Verify no GLIBC_2.39 symbols` 读的是 `target/release/librustdesk.so`，而 cargo 产物叫 `liblibrustdesk.so`；文件不存在时 `objdump` 无输出、grep 不匹配，直接打印 OK。整改为两道闸：编译后按阈值 2.34 校验（带 `test -f`），发布前对最终压缩包解压复验；并要求"把阈值临时调低必须变红"作为验收项。

6. **改名造成的一次性断代已确认，存量按你的决定手动处理。** 本文档只保证新版本 `yy-desk` 之间的升级链路可用。

7. **触发链路定案：main 的 push 触发，版本 tag 只作标记。** 这是唯一能同时满足「每版独立 tag」「构建中推代码不受影响」「缓存长期命中」三个条件的组合，依据见问题 1。

8. **Windows / Linux 切到 yy-desk 都是“手动运行一次即接管”。** 新版启动时终止旧 `yy-light` 进程、把自启项改名为 `yy-desk` 并指向自己，同时把以后的更新基准目录改为当前所在目录（不再写死 `yy_light`）。Linux 侧必须先完成问题 5 的基线整改，否则新版替换后起不来。

9. **10 个产物统一为一条命名规则：`{家族}-{平台}{-变体}[-{架构}]-v{版本}.{扩展名}`。** light 与 control 走同一条模板，`artifact` 只写家族名，变体由 `sfx` 表达；平台段必须在变体之前，否则 OTA 判不出自身。`app_name`（配置目录与身份）不在统一范围。

10. **Android 刷屏不是“级别太高”这么简单，是级别钉死 + 一条 INFO 级高频语句。** `on_message called` 每收到一个网络消息打一条（INFO），只调级别到 Info 根本压不住；必须级别可配（默认 Info）并把这 4 条高频语句降到 trace，同时给日志文件加 32MB 轮转。

---

## 二、问题清单与定案方案

### 问题 1：重新打 tag 没有触发新的 CI 构建

**现象**
2026-12-03 重新打 `release-3.0`，Actions 没有产生新的 run。

**证据**
GitHub API 查询该仓库 run 列表，12-03 只有一个 run：

```
id      47009476833
event   push
branch  release-3.0
sha     096d37b
created 2026-12-03T01:11:32Z  (北京时间 09:11)
status  success
```

此后无任何新 run。本地与远端 `release-3.0`、`main` 全部指向同一个 `096d37b`。

**根因**
`scripts/publish.sh` 的执行逻辑是：

```bash
git tag -f "$TAG" origin/main
git push -f origin "$TAG"
```

`build_public` 的 `main` 从 09:05 之后没有再产生新提交，每次执行 tag 都被强制指向**同一个 commit**。对 GitHub 而言，ref 的 SHA 没变，不构成一次 push 事件，workflow 不会启动。

**为什么不能简单地"每版打一个新 tag 来触发"**
GitHub 官方缓存规则（Dependency caching reference，Restrictions for accessing a cache）两条原文：

> Workflow runs can restore caches created in either the **current branch or the default branch** (usually `main`).

> Workflow runs also **cannot restore caches created for different tag names**. For example, a cache created for the tag `release-a` with the base `main` would not be accessible to a workflow run triggered for the tag `release-b` with the base `main`.

也就是说：

| 场景 | 能否拿到缓存 |
|---|---|
| 同一个 tag 反复跑 | ✅ 能 |
| 每版一个新 tag（`v3.0.121` → `v3.0.122`） | ❌ 互相看不到 |
| tag 触发，但 `main` 上有同 key 缓存 | ✅ 能（回退到默认分支） |
| `main` 从未跑过构建，全部是 tag 触发 | ❌ tag 互不可见、main 又为空 → 永远冷启动 |

所以「每版新 tag + tag 触发 + 缓存命中」三者不能同时成立。要缓存长期命中，触发 ref 必须是 `main`。

**定案方案**

**触发源**：`push` 到 `main`。

**版本标识**：每次发布在 `main` 上留一个提交，并在该提交上打版本 tag（`v3.0.122`）。

**发布脚本 `scripts/publish.sh` 行为**

```bash
set -e
cd "$(dirname "$0")/.."
git fetch origin main
git checkout main
git pull --ff-only

CUR=$(tr -d ' \n' < VERSION)                    # 3.0.121
IFS='.' read -r M m p <<< "$CUR"
NEW="$M.$m.$((p + 1))"                          # 3.0.122

echo "$NEW" > VERSION
git add VERSION
git commit -m "release: v$NEW"
git tag "v$NEW"
git push origin main "v$NEW"                    # 一次 push，main + tag
```

- `on:` 只监听 `branches: [main]`，tag 的推送不会额外触发一次，**一次发布只产生一个 run**。
- 版本号来源是发布仓的 `VERSION` 文件，初值 `3.0.121`。**不再读也不写源码仓库的 `app_version`**。
- 源码里的 `app_version` 由 CI 在打包 artifact 时改工作区副本，**不回写源码**。源码 `main` 完全不受构建影响。

**幂等判定（guard job）**

push 到 main 分两种：发布提交（带 tag）与普通提交（不带 tag）。只有前者应该构建。

```yaml
guard:
  runs-on: ubuntu-24.04
  outputs:
    should_build: ${{ steps.check.outputs.should_build }}
    version: ${{ steps.check.outputs.version }}
  steps:
    - uses: actions/checkout@v4
      with:
        fetch-depth: 0            # 必须，否则本地没有 tag
    - id: check
      env:
        GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
      run: |
        TAG=$(git describe --tags --exact-match HEAD 2>/dev/null || true)
        if [ -z "$TAG" ]; then
          echo "HEAD 上没有 tag → 普通提交，跳过"
          echo "should_build=false" >> "$GITHUB_OUTPUT"; exit 0
        fi
        if gh release view "$TAG" >/dev/null 2>&1; then
          echo "$TAG 已发布 → 跳过"
          echo "should_build=false" >> "$GITHUB_OUTPUT"; exit 0
        fi
        echo "should_build=true" >> "$GITHUB_OUTPUT"
        echo "version=${TAG#v}" >> "$GITHUB_OUTPUT"

bump-version:
  needs: [guard]
  if: needs.guard.outputs.should_build == 'true'
```

判定依据用 **Release 是否存在**，不用"tag 是否存在"：tag 是先打的，构建可能失败；拿 tag 当判据会让失败一次之后永远不再重试。

**级联跳过**：其余 9 个 job 都是 `needs: [bump-version]`。bump-version 被跳过时 GitHub 自动级联跳过，`release` 也不会误发。**下游 job 一行都不用改。**

**bump-version 的职责变更**

| 项 | 原行为 | 新行为 |
|---|---|---|
| 版本号 | 读源码 `app_version` 并 +1 | 用 guard 输出，或读 artifact 内 `app_version` 覆盖为 guard 版本 |
| 是否写源码 | `git push` 回源码分支 | **完全不 push** |
| 产物 | `src-<版本>` artifact | 不变 |
| 新增输出 | — | `dep_hash`（给缓存 key 用） |

**缓存 key 定案**

```yaml
# bump-version 内计算并输出
echo "dep_hash=$(sha256sum vcpkg.json Cargo.lock | sha256sum | cut -c1-12)" >> "$GITHUB_OUTPUT"

# prepare-* / build-* 内
key: build-env-linux-pc-v5-${{ needs.bump-version.outputs.dep_hash }}
restore-keys: build-env-linux-pc-v5-
```

- 触发 ref 是 `main`，缓存作用域固定为 `main`，跨版本共享；
- 依赖文件不变 → key 不变 → 直接命中，`cache-hit == 'true'` 时跳过 `save`，**不重复上传几 GB**；
- 依赖真变了 → key 变化 → 自动重编，不需要人工升 v5/v6；
- 不再使用 `${{ github.run_id }}` 做 key，避免每轮生成新条目把 10GB 额度挤爆。

**构建期间推新代码的影响**

| 环节 | 是否受影响 |
|---|---|
| 已触发的 run | 不受影响，`github.sha` 在触发瞬间锁定 |
| 源码内容 | bump-version 一次性 clone 并打成 `src-<版本>` artifact，下游 10 个 job 全用这份快照 |
| 源码仓库 | CI 不再 push，你可以随时推 |
| 追溯 | bump-version 把源码 `git rev-parse HEAD` 写进 run summary 与 Release notes |

触发到 clone 之间有几秒窗口。本方案按"可追溯"处理（记录 sha），不做浅克隆 fetch 任意 sha 的强校验——那会引入新的兼容问题。

**验证判据**
- 执行发布脚本后，main 出现 `release: vX` 提交与同名 tag，Actions 产生 1 个 run；
- 该 run 的 guard 输出 `should_build=true`；
- 普通代码提交（无 tag）推送后，run 出现但 guard 判 `should_build=false`，不构建；
- 第二个版本发布时，`prepare-*` 日志出现 `Cache restored from key: build-env-*-v5-*`，耗时从 10 分钟降到约 2 分钟；
- `release` job 创建的 Release 名为 `vX`，包含 9 个产物。

**代价与边界**
1. build_public 每发一版多一个提交（`release: vX`）。
2. **同一版本不能重复构建**（已确认不做 force 开关）。构建失败时 Release 不存在，用空提交重推即可重跑同一版本；已成功发布过的版本要重跑必须发新版本。
3. Release 一旦创建即视为"已发布"，不校验产物是否齐全。若出现部分产物缺失，需手动删除该 Release 后重推。

**风险**
guard 依赖 `gh release view`，需要 `GITHUB_TOKEN` 具备 `contents: read`（默认具备）。`actions/checkout` 必须 `fetch-depth: 0`，否则 `git describe --exact-match` 取不到 tag，会把所有发布提交误判为普通提交。

---

### 问题 2：手动运行 yy-desk 后仍是旧版本，后续更新仍装回 yy_light 目录

**现象**

1. 手动解压到 `C:\Users\jing\yy-desk\yy-desk-windows-x86_64-v3.0.121` 并双击运行，界面仍是旧的 `yy-light`，旧进程继续存活。
2. 之后推送的更新，仍解压到 `C:\Users\jing\yy_light\yy-desk-windows-x86_64-v3.0.121`，而不是 `C:\Users\jing\yy-desk\`。
3. 目标：运行 `yy-desk` 后关掉旧 `yy-light`、自启指向 `yy-desk`、以后更新都落在 `yy-desk` 目录。存量 `yy-light` 不要求自动 OTA 到 `yy-desk`。

**证据（代码位置）**

| 位置 | 内容 | 后果 |
|---|---|---|
| `src/core_main.rs` 启动段 | `kill_old_instance()` 的 cfg 是 `all(feature="yy_light", not(any(windows, android, ios)))` | **Windows 直接跳过**，从不杀旧实例 |
| `src/ipc.rs` `kill_old_instance` | 函数本身也是 `#[cfg(not(any(windows, ...)))]` | Windows 没有实现 |
| `src/server.rs` `start_server(false)` | 先 `ipc::connect(1000, "")`，连上就只同步配置，不再启动自己的 server | 新进程变成 UI-only，旧 server 与旧窗口留在前台 |
| `src/ota_install_pc.rs` `self_update_base_dir` | `Path::new(&home).join("yy_light")` 硬编码 | 无论程序放在哪，OTA 都装回 `C:\Users\jing\yy_light\` |
| `build-all.yml` 矩阵 | `"app_name":"yy_light"`、`"artifact":"yy-desk"` | 只改了包名，应用身份仍是 `yy_light` |

**根因（三条独立缺陷，不是同一个问题）**

1. **Windows 没有“启动即替换”逻辑。** Linux 侧有，Windows 侧被 cfg 排除。新 `rustdesk.exe` 启动后先探测 IPC，连上旧实例就只做配置同步，不接管 server。旧进程一直占着 `yy_light` 这个身份（pipe、端口、托盘、自启同名），所以你看到的是旧窗口。
2. **安装基准目录与“在哪个目录运行”完全无关。** `self_update_base_dir()` 写死 `~/yy_light`，因此手动放在 `~\yy-desk\` 也没用，下一轮 OTA 依然装回 `~\yy_light\`。
3. **应用身份未变，自启键名仍是 `yy_light`。** 新进程运行时会把 `Run\yy_light` 的值改写为 `yy-desk` 的 exe 路径，因此开机启动的是 yy-desk；但注册表键名、配置目录、托盘名都还是 `yy_light`。

**定案方案**

**A. Windows 启动即替换（必须）**

| 项 | 内容 |
|---|---|
| 文件 | `src/core_main.rs`、`src/ipc.rs` |
| 改法 | `kill_old_instance()` 的 cfg 去掉 `windows`（只排除 android/ios），放在 `start_server(false)` 之前**同步**执行 |
| Windows 实现 | 遍历进程快照，取完整 exe 路径，只终止同时满足以下条件的进程：① pid ≠ 自己；② 完整路径 ≠ 自己的 exe；③ 路径段含 `\yy_light\` 或 `\yy-desk\` |
| 等待 | 终止后最多等 3 秒，确认旧进程退出再继续启动 |
| 边界 | 不按 exe 名盲杀；`C:\Program Files\RustDesk\` 下的官方版不受影响 |

顺序必须严格：**先杀旧进程 → 再 `start_server`**。反了就会重演 2026-09-23 那次“新 exe 撞上单实例静默秒退”。

**B. 安装基准目录就地化（必须）**

`self_update_base_dir()` 改为按当前运行位置推导：

1. 取当前 exe 所在目录；
2. 若目录名形如 `<name>-v<数字>`（版本目录），返回它的父目录；
3. 否则回退 `<home>/yy_light`。

| 当前运行位置 | 基准目录 | 下次更新落到 |
|---|---|---|
| `C:\Users\jing\yy-desk\yy-desk-windows-x86_64-v3.0.121\` | `C:\Users\jing\yy-desk` | `C:\Users\jing\yy-desk\yy-desk-windows-x86_64-v3.0.122` |
| `C:\Users\jing\yy_light\yy-light-windows-x86_64-v1.0.84\` | `C:\Users\jing\yy_light`（不变） | 老目录，行为与现在一致 |
| 直接放在任意目录（无版本目录结构） | `~/yy_light`（兜底） | 不变 |

Linux 同一函数同一逻辑：在 `~/yy-desk/...` 下运行就升到 `~/yy-desk/`，在老位置运行仍是 `~/yy_light/`。

**C. 自启项：删旧键、建 `yy-desk`（已确认执行）**

只改注册表层，不动 `app_name`。因此配置目录 `%APPDATA%\yy_light` 保持不变，设备 ID、收藏、历史、服务器设置全部继承，无迁移。

`register_autostart_exclusive()` 改为：

1. 写自己的键：主变体键名 `yy-desk`，变体按映射 `yy_light_yutomat` → `yy-desk-yutomat`；
2. 值 = 当前 exe 完整路径；
3. 枚举 `Run` 下所有值，名字含 `yy_light`、`yy-light`、`yy_desk`、`yy-desk` 的，除刚建的这个键外全部删除。

同时必须修一处判断缺陷：现有实现只判 `contains("yy_light") || contains("yydesk")`，`yy-desk` 带横线不命中，同族清理会对新键失效，需补 `yy-desk`。

| 项 | 改前 | 改后 |
|---|---|---|
| 自启键名 | `yy_light` | `yy-desk` |
| 自启值 | 旧/新 exe 路径 | 当前 exe 路径 |
| `Run\yy_light` | 保留 | 删除 |
| `app_name` | `yy_light` | **不变** |
| 配置目录 | `%APPDATA%\yy_light` | **不变** |

边界：若切换后再去运行旧目录里的 `yy-light`，老二进制会用老代码重建 `Run\yy_light`。因此确认新版稳定后，把 `C:\Users\jing\yy_light\` 整个目录删掉，避免误启。

配套一致性（必须同批改，漏一处就会出问题）：

| 位置 | 现状 | 必须同步改为 |
|---|---|---|
| `platform/windows.rs` `register_autostart_exclusive` | 键名取 `get_app_name()` = `yy_light`；家族判定缺 `yy-desk` | 键名 `yy-desk`（变体 `yy-desk-*`）；家族判定补 `yy-desk` |
| `platform/linux.rs` `register_autostart_exclusive` | 文件名 `<app_name>.desktop` = `yy_light.desktop`；家族判定缺 `yy-desk` | 文件名 `yy-desk.desktop`；判定补 `yy-desk` |
| `platform/linux.rs` `check_autostart_config` | 关闭自启时删 `yy_light.desktop` | 改删 `yy-desk.desktop`，并顺带删残留的 `yy_light.desktop` |

第三处不同步的后果：界面里关闭“开机自启”后，`yy-desk.desktop` 仍在，下次开机照样启动。

**D. 旧目录处理（不自动删）**

新旧基准目录不同，`cleanup_stale_self_dirs` 只清理 `C:\Users\jing\yy-desk\` 下的旧版本，不会碰 `C:\Users\jing\yy_light\`。旧目录等你确认新版稳定后手动删。

**E. 生效前提**

以上 A、B 必须打进 `yy-desk` 包本身才生效，老 `yy-light` 二进制里没有这些逻辑。流程是：改完 → 构建一版 yy-desk → 手动运行一次完成切换 → 之后 OTA 全部走新逻辑。不依赖存量客户端自动升级。

**验证判据**

| # | 操作 | 预期 |
|---|---|---|
| 1 | 双击 `C:\Users\jing\yy-desk\yy-desk-windows-x86_64-v3.0.121\rustdesk.exe` | 日志出现 `kill old instance pid=... path=...\yy_light\...` |
| 2 | 查看任务管理器 | 只有一个 `rustdesk.exe`，路径在 `yy-desk` 下 |
| 3 | 查看界面“关于” | 版本 = 3.0.121 |
| 4 | `reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Run"` | 存在 `yy-desk`，值为 yy-desk 的 exe 路径；`yy_light` 已不存在 |
| 5 | mgmt 推送 v3.0.122（`app_name=yy-desk-windows-x86_64`） | 解压到 `C:\Users\jing\yy-desk\yy-desk-windows-x86_64-v3.0.122`，日志 `self=true` |
| 6 | 重启机器 | 起来的是 yy-desk v3.0.122 |

**风险**

| 风险 | 说明 | 处置 |
|---|---|---|
| 杀错进程 | 若按 exe 名匹配会误伤官方 RustDesk | 只按路径段 `\yy_light\` / `\yy-desk\` 匹配 |
| 权限不足 | 旧进程以管理员运行、新进程不是，终止会失败 | 日志明确报警；需以相同权限运行一次 |
| 双实例短暂并存 | 终止与启动之间存在毫秒级窗口 | 终止同步完成后才 spawn `start_server` |
| 基准目录误判 | 用户把 exe 放在形如 `xxx-v3` 的无关目录 | 只影响安装落点，启动日志会打印推导结果，可当场核对 |

---

### 问题 3：Linux 更新存在同样问题

**现象**
OTA 后 `~/.yy_light/apps/yy-desk-linux-x86_64/yy-desk-linux-x86_64-v3.0.121/` 已解压并被拉起，但界面仍是老版本；进程表中新进程为僵尸。

手动解压到 `~/yy-desk/yy-desk-linux-x86_64-v3.0.121/` 直接运行，现象完全相同：旧进程不退、界面仍是旧版。

**证据**

```
1533894  3520  Z  [yy-desk] <defunct>     # 父进程 3520 = yy-light-linux-x86_64-v1.0.79/yy_light
```

`~/.config/yy_light/ota_queue.json` 中该队列 `status: done`（假成功）。
自启项仍指向老目录：

```
~/.config/autostart/yy_light.desktop
Exec=/home/jing/yy_light/yy-light-linux-x86_64-v1.0.79/yy_light --silent
```

**根因（三条，前两条与问题 2 同源）**
1. **与问题 2 同源**：老版本不认 `yy-desk-` 前缀，走 other-app 分支，不停旧进程、不改自启。
2. **即使走 self 分支也起不来**：新进程加载 `librustdesk.so` 时失败，立即退出成为僵尸。失败原因是 glibc 版本不足，见问题 5。
3. **安装基准目录同样写死**：`self_update_base_dir()` 返回 `~/yy_light`，与当前运行位置无关，所以更新永远落回 `~/yy_light/`，不会进 `~/yy-desk/`。

第 2 层不解决，第 1、3 层改完也没用——新进程照样秒退。

**定案方案（与问题 2 同一套，Linux 差异单列）**

A、B、C 与问题 2 共用同一份实现，不重复写：

| 项 | 与问题 2 的关系 | Linux 侧要求 |
|---|---|---|
| A. 启动即替换 | 新进程启动、`start_server(false)` 之前终止旧实例 | 已有 `kill_old_instance`，但匹配方式必须换：从 cmdline 改为读 `/proc/<pid>/exe` 的**真实路径**，只认路径段 `/yy_light/`、`/yy-desk/`，且 pid ≠ 自己 |
| B. 基准目录就地化 | 三平台共用一个函数 | 运行在 `~/yy-desk/<name>-v<版本>/` 下，后续更新落 `~/yy-desk/`；运行在 `~/yy_light/` 仍是老行为 |
| C. 自启改名 | 同一语义，落到 `.desktop` 文件 | 写 `~/.config/autostart/yy-desk.desktop`，删除 `yy_light.desktop`；`check_autostart_config` 同步改删 `yy-desk.desktop` |

A 必须换匹配方式的原因：现有实现按 cmdline 匹配，`vim ~/yy-desk/notes.md`、`grep yy-desk` 这类进程会被误杀；而 AppImage 挂载路径（`/tmp/.mount_yy-xxxx/`）又不含 `yy-desk`，反而杀不到。用 `/proc/pid/exe` 的真实路径判断，两头都解决。

**D. 前置条件（Linux 独有，顺序不能反）**

必须先完成问题 5 的 glibc 基线整改，再启用 A。否则会出现比现在更糟的结果：A 把旧进程杀掉、拉起新进程，新进程加载 `librustdesk.so` 失败立刻退出——旧版没了，新版也起不来。

**E. 生效前提**

与问题 2 相同：新逻辑必须打进 yy-desk 包。Linux 的切换动作是手动解压到 `~/yy-desk/yy-desk-linux-x86_64-v3.0.121/` 并直接运行其中的 `yy-desk`，即完成接管。

**验证判据**

| # | 操作 | 预期 |
|---|---|---|
| 1 | 在 `~/yy-desk/yy-desk-linux-x86_64-v3.0.121/` 执行 `./yy-desk` | 日志出现 `killing old instance`，目标路径为 `~/yy_light/.../yy_light` |
| 2 | `ps -ef \| grep -E "yy-desk\|yy_light"` | 只剩一个进程，路径在 `~/yy-desk/` |
| 3 | 界面或上报版本 | 3.0.121 |
| 4 | `ls ~/.config/autostart/` | 有 `yy-desk.desktop`，无 `yy_light.desktop` |
| 5 | `grep Exec ~/.config/autostart/yy-desk.desktop` | 指向 `~/yy-desk/.../yy-desk --silent` |
| 6 | mgmt 推送 v3.0.122（`app_name=yy-desk-linux-x86_64`） | 解压到 `~/yy-desk/yy-desk-linux-x86_64-v3.0.122`，日志 `self=true` |
| 7 | 重启后 | 运行的是 yy-desk v3.0.122 |

**风险**

| 风险 | 说明 | 处置 |
|---|---|---|
| 新版起不来，比现在更糟 | 基线未修就启用替换 | 严格按 D 的顺序：先问题 5，再本项 |
| 误杀编辑器或 grep | cmdline 匹配范围过宽 | 改用 `/proc/pid/exe` 真实路径 |
| 同机多变体互杀 | `yy_light_yutomat` 与主变体路径同族 | 一台机器只跑一个变体，写入运维约束 |
| 旧目录残留 | `~/yy_light/` 不再被启动 | 确认稳定后手动删除 |

---

### 问题 4：产物命名规则不统一（light / control / 变体各写一套）

**现象**

同一次构建产出的 10 个文件，命名结构互不相同：

| 产物 | 实际文件名 | 结构 |
|---|---|---|
| light 标准 Linux | `yy-desk-linux-x86_64-v3.0.121.tar.gz` | 家族-平台-架构 |
| light yutomat Linux | `yy-light-yutomat-linux-x86_64-v3.0.121.tar.gz` | **旧家族名 + 变体在平台前** |
| light 标准 Windows | `yy-desk-windows-x86_64-v3.0.121.zip` | 家族-平台-架构 |
| light yutomat Windows | `yy-light-yutomat-windows-x86_64-v3.0.121.zip` | **旧家族名 + 变体在平台前** |
| control 标准 Linux | `yy-control-linux-x86_64-v3.0.121.AppImage` | 家族-平台-架构 |
| control yutomat Linux | `yy-control-yutomat-linux-x86_64-v3.0.121.AppImage` | **变体在平台前** |
| control 标准 Windows | `yy-control-windows-x86_64-v3.0.121.zip` | 家族-平台-架构 |
| control yutomat Windows | `yy-control-yutomat-windows-x86_64-v3.0.121.zip` | **变体在平台前** |
| APK 标准 | `yy-desk-apk-v3.0.121.apk` | 家族-平台 |
| APK yutomat | `yy-desk-apk-yutomat-v3.0.121.apk` | 家族-平台-变体 |

三种结构并存：`家族-平台-变体`、`家族-变体-平台`、`旧家族-变体-平台`。

**证据**

`yy_rustdesk_build_public/.github/workflows/build-all.yml`：

```yaml
# 496 行 light 主变体：artifact 与 sfx 都手工写死
MATRIX='[{"variant":"yy_light","app_name":"yy_light","artifact":"yy-desk","sfx":"", ...}]'

# 518 行 light 变体：只用 app_name 推导，没有 sfx 字段
ARTIFACT=$(echo "$APP_NAME" | tr '_' '-')

# 555 行 control 主变体
MATRIX='[{"variant":"yy_control","app_name":"yy_control","artifact":"yy-control","sfx":"", ...}]'

# 579 行 control 变体：同样只推导，没有 sfx
ARTIFACT=$(echo "$APP_NAME" | tr '_' '-')
```

打包模板本身是对的，两处都用 `$NAME-linux${SFX}-x86_64`（Linux 991 行、Windows 1227 行、AppImage 1459 行）。问题在于变体项没给 `sfx`，而 `artifact` 又被 `app_name` 推导成了带变体的整串。

同一文件的打包注释里已写明期望结构：

```
# 解压结构固定（不带版本）：yy-desk/yy-desk-linux[-yutomat]/yy-desk
```

**根因**

三条矩阵（light、control、APK）各写一套命名逻辑：

| 矩阵 | 标准版 | 变体 |
|---|---|---|
| light | 手工 `artifact=yy-desk` + `sfx=""` | `app_name` 推导 → `yy-light-yutomat`，无 `sfx` |
| control | 手工 `artifact=yy-control` + `sfx=""` | `app_name` 推导 → `yy-control-yutomat`，无 `sfx` |
| APK | 手工 `job_name=yy-desk-apk` | 手工 `job_name=yy-desk-apk-yutomat` |

只有 APK 的变体段位置是对的（平台 `apk` 在前、变体在外），因为它是唯一手工写全的。两个桌面矩阵都靠推导，于是变体段挤到了平台前面，light 还额外保留了旧家族名 `yy-light`。

**为什么顺序不能反（功能约束，不是审美）**

产物名同时是 mgmt 推送 OTA 时填的 `app_name`。`is_self_update_item` 按平台前缀判自身：

```rust
app.starts_with(&format!("yy-desk-{}-", plat))   // plat = linux / windows
```

| 推送时填的名字 | 前缀判定 | 结果 |
|---|---|---|
| `yy-desk-linux-yutomat-x86_64` | 命中 `yy-desk-linux-` | `self=true`，正常自更新 |
| `yy-desk-yutomat-linux-x86_64` | 不命中 | `self=false`，重演问题 2 |

所以「家族 → 平台 → 变体 → 架构」是硬顺序。

**统一规则（定案，全家族唯一）**

```
{家族}-{平台}{-变体}[-{架构}]-v{版本}.{扩展名}
```

| 段 | 取值 | 说明 |
|---|---|---|
| 家族 | `yy-desk`（含 APK）、`yy-control` | 只有两个，不再出现 `yy-light` |
| 平台 | `linux`、`windows`、`apk` | 必须在变体之前 |
| 变体 | 空（标准版）、`-yutomat` | 紧贴平台之后 |
| 架构 | `x86_64` | 桌面端固定；APK 省略（架构由包内决定） |
| 版本 | `v3.0.121` | 与 `app_version` 一致，带 `v` |

**10 个产物的最终名称**

| 家族 | 平台 | 标准版 | yutomat |
|---|---|---|---|
| light | apk | `yy-desk-apk-v3.0.121.apk` | `yy-desk-apk-yutomat-v3.0.121.apk` |
| light | linux | `yy-desk-linux-x86_64-v3.0.121.tar.gz` | `yy-desk-linux-yutomat-x86_64-v3.0.121.tar.gz` |
| light | windows | `yy-desk-windows-x86_64-v3.0.121.zip` | `yy-desk-windows-yutomat-x86_64-v3.0.121.zip` |
| control | linux | `yy-control-linux-x86_64-v3.0.121.AppImage` | `yy-control-linux-yutomat-x86_64-v3.0.121.AppImage` |
| control | windows | `yy-control-windows-x86_64-v3.0.121.zip` | `yy-control-windows-yutomat-x86_64-v3.0.121.zip` |

APK 的 `yy-desk-apk` 是既定名，与新规则完全吻合（家族-平台-变体），不改。

**改动清单**

| # | 位置 | 改动 |
|---|---|---|
| 1 | `build-all.yml` 518 行 light 变体推导 | `ARTIFACT="yy-desk"`，新增 `"sfx":"-$VARIANT"`，删掉 `tr '_' '-'` 推导 |
| 2 | `build-all.yml` 579 行 control 变体推导 | `ARTIFACT="yy-control"`，新增 `"sfx":"-$VARIANT"`，删掉推导 |
| 3 | `build-all.yml` light Windows 循环（1227 行前） | **补 `$SFX = $v.sfx`**（详见下节，当前是未定义变量） |
| 4 | `build-all.yml` 1247 行 Windows 上传名 | 硬编码 `yy-desk-windows...` 改为 `${{ matrix.artifact }}-windows${{ matrix.sfx }}-x86_64` |
| 5 | `build-all.yml` release job | `TAG="release-$VERSION"` 改为 `v$VERSION`，与问题 1 的版本 tag 统一 |
| 6 | `build_light_pc_yutomat.sh` 24 行 | `YY_OUTPUT_NAME="yy_light-yutomat"` 改为 `yy-desk-yutomat`（仅本地构建目录名，CI 不读） |

改动 1、2 之后，主变体与变体走**同一条模板**，区别只在 `sfx` 是否为空。不再有第二套推导逻辑。

**两个实现细节必须同批处理**

**细节一：light Windows 的 `$SFX` 当前是未定义变量**

Linux 段有 `SFX="${{ matrix.sfx }}"`，Windows 段没有：

```powershell
$NAME = $v.artifact
$OUTPUT = "dist\$NAME-windows$SFX-x86_64-v$VERSION"   # $SFX 从未赋值 → 空串
```

现在之所以没暴露，是因为变体名靠 `artifact` 整串携带（`yy-light-yutomat-windows-...`），`$SFX` 为空正好不重复。改成 `artifact=yy-desk` + `sfx=-yutomat` 后，若不补这一行，两个变体会产出**同名 zip**，后一个覆盖前一个。

**细节二：`artifact` 同时是中间构建目录名**

light Linux 的中间目录取自同一个值：

```bash
NAME="${{ matrix.artifact }}"
BUNDLE="dist/$NAME-flutter-linux-x86_64"
```

同时 `YY_OUTPUT_NAME` 也传 `matrix.artifact`。因此 `artifact` 改成 `yy-desk` 后，构建脚本产出的目录与 workflow 查找的目录**同步变化**，仍然对得上，不会断链。但验证时必须确认 `dist/yy-desk-flutter-linux-x86_64/` 存在，不能只看最终包名。

各变体在独立 runner 或独立 job 内构建（light Linux、control Linux、control Windows 均为 matrix），中间目录同名不冲突；唯一串行跑多变体的是 light Windows，它用 `dist\<name>-windows...-v<版本>` 且已有版本段与后续 `sfx` 区分。

**`app_name` 不在统一范围（硬边界）**

| 字段 | 取值 | 是否改动 |
|---|---|---|
| `artifact` / `sfx` | 产物文件名 | **改**（见上表） |
| `app_name`（light） | `yy_light` / `yy_light_yutomat` | **不改** |
| `app_name`（control） | `yy_control` / `yy_control-yutomat` | **不改** |

`app_name` 决定配置目录 `~/.config/yy_light*`、`%APPDATA%\yy_light`、pipe 名、自启项、OTA 身份。改了等于老用户设置全部丢失，并造成 OTA 断代。产物名与身份名从此彻底分离：**包可以叫 `yy-desk-linux-yutomat-x86_64`，身份仍然是 `yy_light_yutomat`。**

mgmt 推送自更新时，`app_name` 按产物名规范填：

| 平台 | 标准版 | yutomat |
|---|---|---|
| Linux | `yy-desk-linux-x86_64` | `yy-desk-linux-yutomat-x86_64` |
| Windows | `yy-desk-windows-x86_64` | `yy-desk-windows-yutomat-x86_64` |

自启键名按问题 2 的映射规则：`yy_light` → `yy-desk`，`yy_light_yutomat` → `yy-desk-yutomat`。

**验证判据**

| # | 检查 | 预期 |
|---|---|---|
| 1 | Release 产物清单 | 与「10 个产物的最终名称」表逐字一致，全库无 `yy-light-*` |
| 2 | 产物名正则 | 全部匹配 `^yy-(desk\|control)-(linux\|windows\|apk)(-yutomat)?(-x86_64)?-v[0-9]+\.[A-Za-z.]+$` |
| 3 | `tar tzf yy-desk-linux-yutomat-x86_64-v3.0.121.tar.gz` | 顶层目录 `yy-desk-linux-yutomat-x86_64-v3.0.121/` |
| 4 | 包内二进制 | 名为 `yy-desk`，可直接执行 |
| 5 | `dist/` 中间目录 | 存在 `yy-desk-flutter-linux-x86_64/`（artifact 改名后构建脚本同步） |
| 6 | Windows yutomat zip | 只有一份 `yy-desk-windows-yutomat-x86_64-v3.0.121.zip`，未被标准版覆盖 |
| 7 | 运行 yutomat 包 | 配置目录仍是 `~/.config/yy_light_yutomat` |
| 8 | mgmt 推 yutomat 包 | 日志 `self=true`，装到 `~/yy-desk/yy-desk-linux-yutomat-x86_64-v3.0.121` |
| 9 | Release tag | `v3.0.121`，不再是 `release-3.0.121` |

第 9 条与问题 1 的触发链路绑定：tag 由发布脚本按 `v{版本}` 打，release job 直接沿用，不再自行拼 `release-` 前缀。

**护栏（CI 内建，防再次漂移）**

`release` job 上传前加一道命名校验：对 `dist/` 下每个文件跑上面的正则，任一不匹配直接 fail，产物不上传。这样以后有人新增变体脚本却忘了填 `sfx`，会在发布前被拦住，不会流到 mgmt。

**风险**

| 风险 | 说明 | 处置 |
|---|---|---|
| 变体段顺序写反 | 写成 `yy-desk-yutomat-linux-*`，OTA 判不出自身 | 规则固化为“平台在前”，判据 1、2 覆盖 |
| Windows `$SFX` 遗漏 | 两个变体产出同名 zip，后者覆盖前者 | 改动清单第 3 项必做，判据 6 验证 |
| 中间目录断链 | `artifact` 同时作目录名，改名后路径对不上 | 判据 5 专门验证 `dist/yy-desk-flutter-linux-x86_64/` |
| mgmt 上传白名单 | 若存在按旧名匹配的规则会拒收新包 | 发布前同步白名单，属配置项 |
| control 已分发包 | 包名变化，旧名不再产生 | 人工分发，无升级链路，无兼容问题 |

---

### 问题 5：Linux 两条线都无法运行（GLIBC_2.39），发布门禁形同虚设

**现象**

终端直接运行 control：

```
$ ./yy-control-linux-x86_64-v3.0.121.AppImage
Failed to load "librustdesk.so"
/lib/x86_64-linux-gnu/libc.so.6: version `GLIBC_2.39' not found
```

light 完全一样，只是它从桌面双击启动，看不到这两行报错。

**证据一：卡点是同一个文件、同一批符号**

| 包 | `librustdesk.so` 大小 | md5 | maxGLIBC |
|---|---|---|---|
| `yy-light-linux-x86_64-v1.0.79`（历史正常包） | — | — | **2.34** |
| `yy-desk-linux-x86_64-v3.0.121`（light 新包） | 46,737,504 | `09a294d8…` | **2.39** |
| `yy-control-linux-x86_64-v3.0.121` | 47,948,208 | `04833064…` | **2.39** |
| 本机 Deepin 25 | — | — | 2.38 |

同目录另外 12 个 `.so` 全部 ≤ 2.34，只有 `librustdesk.so` 被抬高。超基线符号只有 3 个：

```
__isoc23_strtol   GLIBC_2.38  强符号   ← glibc 2.38+ 头文件把 strtol 重定向
pidfd_spawnp      GLIBC_2.39  弱符号   ← Rust 标准库
pidfd_getpid      GLIBC_2.39  弱符号   ← Rust 标准库
```

**为什么弱符号也拦得住**：`readelf -V` 显示两个包的 `GLIBC_2.39` 版本节点 `Flags: none`。`ld.so` 校验的是**版本节点是否存在**，不是符号绑定强弱。只有 verneed 条目本身带 `VER_FLG_WEAK` 才放行，链接器不会因为符号是 weak 就自动打这个标记。

**证据二：light 是"静默失败"，所以看起来像能跑**

`yy_rustdesk/flutter/linux/main.cc`：

```cpp
void* librustdesk = dlopen(RUSTDESK_LIB_PATH, RTLD_LAZY);
if (!librustdesk) { fprintf(stderr, "Failed to load ...\n"); return false; }
int main(...) { if (!flutter_rustdesk_core_main()) { return 0; }   // 退出码 0
```

三个假象叠加：① 退出码 0，桌面环境不弹错；② 双击启动没有终端，stderr 没人看见；③ 老 `yy_light` 还在跑，托盘和窗口都是它的。所以看到的是"desk 能运行、control 不能"，实际两条线都进不到 GUI。

**证据三（最关键）：门禁从来没检查过任何东西**

`build-all.yml:1381`：

```yaml
- name: Verify no GLIBC_2.39 symbols
  run: |
    LIB="target/release/librustdesk.so"      # cargo 产物实际叫 liblibrustdesk.so
    if objdump -T "$LIB" | grep -q "GLIBC_2\.39"; then ... exit 1; fi
    echo "OK: no GLIBC_2.39 symbols"
```

文件不存在 → `objdump` 无输出 → grep 不匹配 → 打印 OK。本地复现，输出就是 `OK: no GLIBC_2.39 symbols`。**这道门禁从上线起就是绿的**，所以 2.39 一路发到 Release。

这就是你记的那次名称问题（`liblibrustdesk` 与 `librustdesk`）——只是这一次它没有卡在打包上，而是卡在门禁上。包内文件名是对的（`install(... RENAME librustdesk.so)`），错的是门禁读的路径。

**根因（三条独立缺陷，叠加成"发出去跑不了"）**

| # | 缺陷 | 后果 |
|---|---|---|
| 1 | Linux 编译跑在 `ubuntu-24.04`（glibc 2.39）：Rust std 在 2.39 上引用 `pidfd_*`，C 侧把 `strtol` 重定向到 `__isoc23_strtol` | 产物 `.gnu.version_r` 写入 2.39，低于 2.39 的系统全部拒绝加载 |
| 2 | 门禁路径写成 `librustdesk.so`（实际 `liblibrustdesk.so`），且没有 `test -f` | 永不报警，2.39 直达 Release |
| 3 | 门禁只在 control 有，light 完全没有 | light 也中招，且无人发现 |

**定案方案（四块，必须同批改，缺一块就不算解决）**

**块 A：编译基线回到 ≤ 2.34（容器，不换 runner）**

三个 job 各加一行：

```yaml
prepare-linux:        container: ubuntu:22.04
build-light-linux:    container: ubuntu:22.04
build-control-linux:  container: ubuntu:22.04
```

- 容器 glibc 2.35，产出**必然 ≤ 2.34**：`.gnu.version_r` 只记录实际引用的符号版本；历史包在 2.34 环境下编出 2.34，说明代码只用到 2.34 的符号；在 2.35 上编，只要不引用 2.35 新增 API，结果仍是 2.34。这一条由门禁实测把关，不靠推断。
- `runs-on` 保持 `ubuntu-24.04`；Android / Windows 一行不动。
- 容器内跑 JS action 需要 Node：GitHub 已于 2026-09-23 从托管 runner 移除 Node 20（改用 Node 24），仓库靠 `FORCE_JAVASCRIPT_ACTIONS_TO_NODE24` 兼容。Node 24 只要求 glibc ≥ 2.28，22.04 满足。

**块 B：容器适配清单（9 处，逐条对应现有代码）**

| # | 位置 | 现状 | 容器内必须 |
|---|---|---|---|
| 1 | `prepare-linux` cache path（266-268） | `/home/runner/.yy_rustdesk_env/...` | 改 `~/.yy_rustdesk_env/...` |
| 2 | `build-control-linux` cache path（1289-1291） | 同上 | 同上 |
| 3 | `build-light-linux` cache path（923-926） | 已是 `~` | 不改 |
| 4 | 缓存 key（三处 restore/save） | `build-env-linux-pc-v4-{run_id}` | `v5-{run_id}`，与 24.04 产物隔离 |
| 5 | apt 调用（279、1301） | `sudo apt-get install` | 容器内先装 `sudo` 包即可，脚本零改动 |
| 6 | 依赖包（275、1299） | 含 `libclang-17-dev` | 22.04 无此包 → 换 `libclang-14-dev`（bindgen 兼容） |
| 7 | `LIBRARY_PATH`（1396） | `/usr/lib/gcc/x86_64-linux-gnu/12` | 改 `.../11`（22.04 默认 gcc-11） |
| 8 | `CC/CXX=gcc-12`（284、1307） | 显式指定 | 删掉，用 22.04 默认 gcc-11；2.35 不含 `__isoc23_*`，不需要绕 |
| 9 | 默认 shell | runner 为 bash | 容器默认 sh → job 加 `defaults: run: shell: bash` |

第 1、2 项是"改完就冷启动"的隐性杀手：漏了就是每轮从零装，正是"每次都要安装"的成因。

**块 C：门禁重写（两道闸，都在 CI 内）**

第一道，各 build job 编译后（light 与 control 都必须有）：

```bash
BASE=2.34
SO="target/release/liblibrustdesk.so"        # cargo 真实产物名
test -f "$SO" || { echo "ERROR: 产物不存在：$SO"; exit 1; }
MAX=$(objdump -T "$SO" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -V | tail -1)
echo "maxGLIBC=$MAX（基线 $BASE）"
if [ "$(printf '%s\n%s\n' "$MAX" "$BASE" | sort -V | tail -1)" != "$BASE" ]; then
  echo "ERROR: maxGLIBC=$MAX 超过基线 $BASE"
  objdump -T "$SO" | grep -E 'GLIBC_2\.(3[5-9]|[4-9][0-9])'
  exit 1
fi
```

与旧门禁的三点差别：路径正确、`test -f` 兜底（文件不存在直接红）、阈值比较而非写死 2.39（以后 2.40 出现也拦得住）。

第二道，`release` job 对**最终上传的文件**复验（验的就是发出去的字节）：

```bash
for f in dist/*.tar.gz dist/*.zip; do
  d=$(mktemp -d)
  case "$f" in *.tar.gz) tar xzf "$f" -C "$d" ;; *.zip) unzip -q "$f" -d "$d" ;; esac
  so=$(find "$d" -name librustdesk.so | head -1)
  [ -n "$so" ] || { echo "ERROR: $f 内没有 librustdesk.so"; exit 1; }
  MAX=$(objdump -T "$so" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -V | tail -1)
  echo "$(basename "$f"): maxGLIBC=$MAX"
  [ "$(printf '%s\n2.34\n' "$MAX" | sort -V | tail -1)" = "2.34" ] || { echo "ERROR: $f maxGLIBC=$MAX"; exit 1; }
  rm -rf "$d"
done
```

AppImage 在 build job 内用 `--appimage-extract` 验一次（release job 不重复解）。

**块 D：明确不改**

- 不改 `hwcodec` 等 features：light 不带 `hwcodec` 同样是 2.39，已实测证明与 features 无关；control 需要它做解码。
- 不换 `runs-on`。
- 不动 Android / Windows 工具链。
- 不做 `patchelf` / `objcopy` 改版本节点这类后处理。

**为什么这次不会重犯历史五次失败**

| 历史失败 | 原因 | 本次为何不同 |
|---|---|---|
| `b0f6822` | 首次尝试 | — |
| `401a087` | `ubuntu-22.04` **runner 镜像**的 apt 源损坏 | 用 Docker 官方 `ubuntu:22.04` 镜像，apt 源干净 |
| `6d5c992` | 重试 | — |
| `edfc00d` | vcpkg 缓存 key 随 runner 变化 | 缓存 key 已固定前缀 v5，与 runner 无关 |
| `1a577af` | vcpkg 预编译包下载 curl 618 | 只影响首次拉取，bootstrap 已有 3 次重试；成功一次进缓存后不再拉 |

**验证判据**

| # | 检查 | 判据 |
|---|---|---|
| 1 | 容器生效 | 三个 job 日志中 `lsb_release -ds` 输出 `Ubuntu 22.04.x LTS` |
| 2 | 基线达标 | build 日志打印 `maxGLIBC=2.34（基线 2.34）` |
| 3 | 门禁真会红 | 把 `BASE` 临时改成 `2.30` 跑一次，必须 fail（证明不是空转） |
| 4 | light 可跑 | 本机 glibc 2.38 运行 `yy-desk`，进入 GUI |
| 5 | control 可跑 | 本机运行 AppImage，不报 `version not found` |
| 6 | 最终包复验 | release 日志逐包打印 `maxGLIBC=2.34` |
| 7 | 升级链路 | 推 v3.0.122，新进程存活且版本更新 |

第 3 条是这次的核心：**门禁必须能被证明会红**，否则又回到"永远是绿的"。

**风险与降级**

| 风险 | 触发条件 | 处置 |
|---|---|---|
| 22.04 容器内 vcpkg 编 ffmpeg 失败 | 依赖检测差异 | 降 `debian:bullseye-slim`（glibc 2.31，上游 `yy_rustdesk/Dockerfile` 现成），机制不变只换镜像名 |
| 产物实测 > 2.34 | 代码引用 2.35 新增 API | 门禁当场红，同样降 bullseye |
| 首次冷启动多花约 10 分钟 | v5 缓存为空 | 一次性，第二轮起走缓存 |

---

### 问题 6：Android 日志刷屏（INFO 级高频语句 + 级别钉死 Debug）

**现象**

一次鼠标移动输出 4 行：

```
[DEBUG] librustdesk::server::connection: MOUSE_EVENT received mask=0 x=823 y=137
[DEBUG] librustdesk::server::connection: MOUSE_EVENT: about to call call_main_service_pointer_input
[DEBUG] scrap::android::ffi: call_main_service_pointer_input kind=mouse mask=0 x=823 y=137
[INFO]  librustdesk::server::connection: on_message called
```

**证据（逐条定位）**

| 日志内容 | 级别 | 位置 | 触发频率 |
|---|---|---|---|
| `on_message called` | **INFO** | `src/server/connection.rs:2350` | 每收到一个网络消息一条 |
| `MOUSE_EVENT received` | DEBUG | `src/server/connection.rs:2650` | 每次鼠标事件 |
| `MOUSE_EVENT: about to call ...` | DEBUG | `src/server/connection.rs:2655` | 每次鼠标事件 |
| `call_main_service_pointer_input kind=` | DEBUG | `libs/scrap/src/android/ffi.rs:470` | 每次指针事件 |
| 级别钉死 | — | `src/flutter_ffi.rs:125` `set_max_level(Debug)` | 初始化时无条件设置 |

`on_message called` 是 2026-07-18 提交 `7d06093d`（“simplify on_message log to avoid potential Debug format issue”）临时加的调试语句，原本的 `on_message got msg type {:?}` 就在下一行被注释掉，排查完没有删。

**根因（两层，缺一层都不算解决）**

1. **级别**：`set_max_level(Debug)` 写死，没有分级、没有覆盖入口。
2. **语句**：`on_message called` 本身是 **INFO**。只把级别调到 Info，它仍然每条消息打一行——这是“只改级别没用”的关键。

**定案方案（三处同批改）**

**1. 级别可配，默认 Info（release）/ Debug（debug 构建）**

```rust
let lvl = std::env::var("RUST_LOG")
    .ok()
    .and_then(|v| v.parse::<log::LevelFilter>().ok())
    .unwrap_or(if cfg!(debug_assertions) {
        log::LevelFilter::Debug
    } else {
        log::LevelFilter::Info
    });
log::set_max_level(lvl);
```

同时把 `enabled()` 从无条件 `true` 改为按级别判断，与 `max_level` 保持一致：

```rust
fn enabled(&self, metadata: &log::Metadata) -> bool {
    metadata.level() <= log::max_level()
}
```

**2. 四条高频语句降到 trace（保留可追溯，不再默认输出）**

| 文件:行 | 现值 | 改为 |
|---|---|---|
| `src/server/connection.rs:2350` | `log::info!("on_message called")` | `log::trace!("on_message called")` |
| `src/server/connection.rs:2650` | `log::debug!("MOUSE_EVENT received ...")` | `log::trace!(...)` |
| `src/server/connection.rs:2655` | `log::debug!("MOUSE_EVENT: about to call ...")` | `log::trace!(...)` |
| `libs/scrap/src/android/ffi.rs:470` | `log::debug!("call_main_service_pointer_input ...")` | `log::trace!(...)` |

失败路径的三条（`connection.rs:2658`、`2721`、`2779`）保留 debug——只在出错时出现，是有效信息。

**3. 日志文件按体积轮转**

现有按天分文件（`yydesk_YYYY-MM-DD.log`），但单日可涨到上百 MB（`main_get_option` 的注释里已记录过这个量级）。改为：打开当天文件后检查大小，超过 32MB 就把当前文件改名为 `.1`（只保留一份），继续写新文件。

```rust
// open_today_file 内，open 成功后
if let Ok(meta) = f.metadata() {
    if meta.len() > 32 * 1024 * 1024 {
        drop(f);
        let _ = std::fs::rename(&path, path.with_extension("log.1"));
        // 重新 create + append 打开
    }
}
```

**为什么不能只改级别**

| 只做级别 | 结果 |
|---|---|
| `Info` | `on_message called` 仍每消息一行，刷屏不减 |
| `Warn` | 刷屏消失，但连接建立、权限变更等关键事件一起消失 |
| 级别 + 降级（本方案） | 刷屏消失，关键 info 保留 |

**Android 上如何临时开 Debug**

`RUST_LOG` 在 Android 进程里设不了（环境变量由 zygote 继承，应用无法修改）。因此 release 包固定 Info；需要抓完整日志时装 debug 构建的包（`cfg!(debug_assertions)` 自动为 Debug）。这一点写进排查手册，不引入配置文件或运行时开关。

**验证判据**

| # | 检查 | 判据 |
|---|---|---|
| 1 | logcat 默认 | `adb logcat -s <tag>` 连续拖动 1 分钟，无 `MOUSE_EVENT`、无 `on_message called` |
| 2 | 行数 | 同样操作下新增日志行数 < 20（原为数千行） |
| 3 | 关键事件仍在 | 连接建立 / 断开 / 权限变更的 info 照常输出 |
| 4 | 可复现 | debug 包下上述 4 条 trace 日志可见 |
| 5 | 文件体积 | 单文件超 32MB 时生成 `.1`，同日总量不超过两倍 |
| 6 | 桌面端一致 | 桌面日志同样不再出现 `on_message called`（同一处代码，两端同时生效） |

**风险**

- trace 级日志无法在现场开关，排查鼠标映射问题需装 debug 包。这是 Android 环境限制，不是实现取舍。
- 轮转只保留一份历史文件，极端情况下会丢更早的当日日志；按天分文件已覆盖绝大多数场景。

---

## 三、补充发现（未在你的清单内）

### A. OTA 假成功：重启后不校验新进程存活

**证据**
`yy_rustdesk/src/ota_install_pc.rs` 的 `relaunch_in_dir`：

```rust
#[cfg(target_os = "linux")]
{
    let _ = std::process::Command::new(&exe).spawn();
    log::info!("[ota-pc] relaunched {}", exe.display());
    Ok(())          // spawn 成功即返回 Ok，不检查进程是否存活
}
```

现象对应问题 3：新进程秒退成僵尸，队列仍记为 `done`。

**影响**
这是"升级看起来成功、实际没升"的直接原因。不修这条，以后任何一次失败都会被记录成成功，排查成本与这次相同。

**定案方案**
spawn 后等待 3 秒，用 `Child::try_wait()` 判断；已退出则返回 `Err`，队列如实报 failed 并带上退出原因。Windows 侧 `schtasks` 延迟启动同样需要在新进程启动后做一次身份/版本核对（现有 `pending_update.json` 机制已具备，补上超时判定即可）。

**验证**
人为放一个坏包，队列必须变 `failed`，而不再是 `done`。

---

### B. 存量老版本缺 `printer_driver_adapter.dll`（非新版本缺陷）

**证据**
`rustdesk_rCURRENT.log`：

```
WARN  [src\server\printer_service.rs:79] Failed to get lib name,
      C:\Users\jing\yy_light\yy-light-windows-x86_64-v1.0.84\printer_driver_adapter.dll not found
ERROR [src\server.rs:158] printer service init failed: Failed to load func init
```

**定性**
打印适配器是新版本引入的文件，v1.0.84 目录里本来就没有。这是**存量老版本的固有状态**，不是本次构建缺陷。升级到 `yy-desk` 新目录后会自然消失。

**结论**
不整改，等升级到位后复核一次即可。

---

### C. 托盘名仍为 `yy_light`（预期行为，不是缺陷）

**证据**

```
INFO [src\tray_sni.rs:366] yy tray: Windows 托盘已创建 (yy_light)
```

**定性**
托盘名取自 `app_name`，而本次明确不改 `app_name`（见问题 4 的「app_name 不在统一范围」）。因此托盘名保持 `yy_light` 是**设计一致的结果**，不是漏改。

**结论**
不整改。若将来要改显示名，应只改 UI 显示字符串，不动 `app_name` 标识。

---

### D. 推送 `app_name` 属人工配置，无校验

pc_install 的自/他判定完全依赖推送参数 `app_name`。填错不会报错，只会静默走 other-app 分支（问题 2 的表现）。

**定案方案**
本方案只在文档层面固定规范；如需强约束，后续在 mgmt 推送表单加白名单（`yy-desk-{linux,windows}-x86_64`、`yy_light*`），非白名单直接拒绝推送。

---

## 四、实施顺序

| 序 | 内容 | 改动文件 | 前置 | 验证方式 |
|---|---|---|---|---|
| 1 | 容器基线：三个 Linux job 加 `container: ubuntu:22.04`，同批完成 9 处容器适配（缓存路径统一 `~`、装 `sudo`、`libclang-14-dev`、`LIBRARY_PATH`→`gcc/11`、去掉 `CC/CXX=gcc-12`、`shell: bash`），缓存 key 前缀升 v5 | `build-all.yml` | 无 | 日志 `lsb_release -ds` = Ubuntu 22.04；产物 maxGLIBC = 2.34 |
| 2 | 门禁两道闸：build 内按阈值 2.34 校验（`liblibrustdesk.so` + `test -f`，light/control 都要）+ release 对最终压缩包解压复验 | `build-all.yml` | 第 1 项 | 把阈值临时改成 2.30 跑一次必须 fail |
| 3 | 重启存活校验 | `ota_install_pc.rs` | 第 1 项（否则无法验证） | 坏包必须报 failed |
| 4 | 产物命名全家族统一（light / control / APK）+ Windows `$SFX` 补齐 + Release tag 改 `v{版本}` + 发布前命名正则门禁 | `build-all.yml`、`build_light_pc_yutomat.sh` | 无 | Release 10 个产物名逐字匹配规则表 |
| 5 | Android 日志：级别可配（release=Info / debug 构建=Debug，`RUST_LOG` 可覆盖）+ 4 条高频语句降 trace + 日志文件 32MB 轮转 + `enabled()` 按级别判断 | `flutter_ffi.rs`、`server/connection.rs`、`libs/scrap/src/android/ffi.rs` | 无 | 拖动 1 分钟 logcat 无 `MOUSE_EVENT`、无 `on_message called` |
| 6 | 触发链路：`on` 改 `push: branches: [main]`、新增 guard、`bump-version` 去掉 push、新增 `VERSION` 文件、重写 `publish.sh` | `build-all.yml`、`VERSION`、`publish.sh` | 第 1 项（缓存 key 同批改） | 发布一次能出 run，guard 判定正确 |
| 7 | Windows 启动即替换 + 安装基准目录就地化 + 自启键改 `yy-desk` | `core_main.rs`、`ipc.rs`、`ota_install_pc.rs`、`platform/windows.rs`、`platform/linux.rs` | 无 | 手动运行后只剩一个进程，`Run\yy-desk` 存在且 `Run\yy_light` 消失，OTA 落到 `yy-desk` 目录 |

顺序说明：第 1 项必须先做，否则第 3 项无法验证（新进程起不来，存活校验永远失败，无法区分是校验写错还是基线没修）。第 7 项在 Linux 上同样必须排在第 1 项之后——替换旧进程后新版起不来，现场会变成“旧版没了、新版也没起”。

---

## 五、明确不做的事

1. 不把 `runs-on` 改成 `ubuntu-22.04`——降基线通过 `container` 实现，runner 保持 `ubuntu-24.04`。
2. 不改 `app_name`，不迁移 `~/.config` / `%APPDATA%` 配置目录；自启改名只发生在注册表与 autostart 文件层。
3. 不动 Android / Windows 的构建环境与工具链。
4. 不处理存量 `yy-light` 客户端的升级（手动处理）。
5. 不做 ELF 符号后处理（改 `.gnu.version_r`、伪造 `GLIBC_2.39` 版本节点）这类 hack。
6. 不引入 musl 静态链接方案（与 Flutter 桌面端不兼容）。
7. 不做 force 开关——同一版本不重复构建。
8. 不用 `docker run` 手工包装编译步骤——用 GitHub 原生 `container`，避免自建一套容器编排与路径映射。

---

## 六、验收清单

| # | 验收项 | 判据 | 结果 |
|---|---|---|---|
| 1 | 发布触发 | 跑一次 `publish.sh`，main 多一个 `release: vX` 提交 + 同名 tag，Actions 产生 1 个 run | ☐ |
| 2 | 幂等 | 普通提交（无 tag）推 main，run 出现但 guard 判 `should_build=false`，不构建 | ☐ |
| 3 | 已发布跳过 | 对已发版 commit 再推一次，guard 判跳过 | ☐ |
| 4 | 缓存命中 | 第二个版本发布时 `Restore cache` 命中，耗时降到约 2 分钟 | ☐ |
| 5 | 源码不被写 | 构建前后源码仓库 `main` 的 HEAD 不变 | ☐ |
| 6 | Linux 基线 | 三个 job 日志 `lsb_release -ds` = `Ubuntu 22.04.x LTS`；build 日志打印 `maxGLIBC=2.34（基线 2.34）` | ☐ |
| 7 | 门禁会红 | `BASE` 临时改 2.30 跑一次必须 fail；release 日志对每个包打印 `maxGLIBC=2.34` | ☐ |
| 8 | control 可运行 | 本机 glibc 2.38 运行 AppImage 进入 GUI，不报 `version not found` | ☐ |
| 9 | light 可运行 | 本机运行 `yy-desk` 进入 GUI（不是退出码 0 的静默退出） | ☐ |
| 10 | 产物命名 | 10 个产物全部符合 `{家族}-{平台}[-yutomat][-x86_64]-v{版本}.{扩展名}`，无任何 `yy-light-*` | ☐ |
| 10a | Windows 多变体 | `yy-desk-windows-yutomat-x86_64-v*.zip` 与标准版同时存在，未互相覆盖 | ☐ |
| 11 | app_name 未变 | 运行后配置目录仍为 `~/.config/yy_light*` | ☐ |
| 12 | 自更新识别 | 推新版本日志出现 `self=true` | ☐ |
| 13 | 存活校验 | 坏包时队列报 `failed`，好包时进程存活且版本更新 | ☐ |
| 14 | 自启迁移 | 重启后 `autostart` 与注册表自启指向新目录 | ☐ |
| 15 | Android 日志 | 拖动 1 分钟 logcat 无 `MOUSE_EVENT`、无 `on_message called`；连接/断开/权限 info 仍在；日志文件超 32MB 生成 `.1` | ☐ |
| 16 | Windows 替换实例 | 手动运行 yy-desk 后任务管理器只剩一个进程，旧 yy-light 消失 | ☐ |
| 17 | 自启键名 | `Run\yy-desk` 值 = yy-desk exe 路径，`Run\yy_light` 已删除 | ☐ |
| 18 | 安装落点 | 推新版本解压到 `C:\Users\jing\yy-desk\`，不再回 `yy_light` | ☐ |
| 19 | Linux 替换实例 | 手动运行 yy-desk 后只剩一个进程，旧 yy_light 消失 | ☐ |
| 20 | Linux 自启 | `yy-desk.desktop` 存在且 Exec 指向新目录，`yy_light.desktop` 已删除 | ☐ |
| 21 | Linux 安装落点 | 推新版本解压到 `~/yy-desk/`，不再回 `~/yy_light/` | ☐ |

---

## 七、实施记录

实施完成，与上面定案方案的落点逐项对照。**只有下面列出的偏差，其余按方案原文执行。**

### 7.1 落地文件

| 仓库 | 文件 | 内容 |
|---|---|---|
| `yy_rustdesk_build_public` | `.github/workflows/build-all.yml` | 触发链路、guard、容器基线、9 处适配、两道 GLIBC 门禁、命名门禁、命名统一 |
| `yy_rustdesk_build_public` | `scripts/publish.sh` | 重写：VERSION+1 → commit → tag → 一次 push |
| `yy_rustdesk_build_public` | `VERSION` | 新增，初值 `3.0.121` |
| `yy_rustdesk` | `src/ipc.rs` | `kill_old_instance` 重写（Linux 读 `/proc/pid/exe`，新增 Windows 实现） |
| `yy_rustdesk` | `src/core_main.rs` | 启动即替换的 cfg 去掉 windows |
| `yy_rustdesk` | `src/flutter_ffi.rs` | 日志级别可配 + `enabled()` 按级别 + 32MB 轮转 + 放开 Windows 的 kill |
| `yy_rustdesk` | `src/ota_install_pc.rs` | `self_update_base_dir` 就地化 + `relaunch_in_dir` 存活校验 |
| `yy_rustdesk` | `src/platform/{windows,linux}.rs` | 自启改名 `yy-desk` + 家族判定补 `yy-desk` |
| `yy_rustdesk` | `src/server/connection.rs`、`libs/scrap/src/android/ffi.rs` | 4 条高频日志降 trace |
| `yy_rustdesk` | `build_light_pc_yutomat.sh` | `YY_OUTPUT_NAME` 改 `yy-desk-yutomat` |

### 7.2 实施中的偏差与补充（9 条）

| # | 偏差 | 原因 |
|---|---|---|
| 1 | 容器内额外安装 `ninja-build`、`binutils`、`build-essential`，并把 light 构建脚本的全部自检依赖（含 `libxcb-randr0-dev`、`libunwind-dev`）提前到 bootstrap 一次装齐 | `ubuntu:22.04` 官方镜像不含这些；`build_light_pc_flutter.sh` 会检测 `gcc-12`/`libxcb-randr0-dev`，缺任何一项就触发一次全量 apt（每个 build job 都是新容器，等于每轮重来）。这一条直接对应"Linux 准备时间太长"的原始诉求。 |
| 2 | 三个 Linux job 增加 `/var/lib/apt/lists` + `/var/cache/apt/archives` 的 apt 缓存（key `apt-jammy-linux-pc-v1`） | 同上。容器每次全新，apt 索引与 deb 包不缓存就等于每轮重新下载。 |
| 3 | `dep_hash` 同时用于 Android / Windows 的缓存 key（方案只写了 Linux） | 两条链原来都用 `github.run_id` 做 key，命中率恒为 0，同样属于"每轮重新安装"。一并改掉，机制完全一致。 |
| 4 | `prepare-linux` 与 `build-control-linux` 的 apt 清单补 `build-essential`、`pkg-config`、`autoconf`/`automake`/`libtool` | 换容器后 apt 状态不再继承 runner 镜像。裸 `ubuntu:22.04` 没有 `make`：control 链要用 vcpkg 现编 ffmpeg（configure + make），prepare 链装 opus/libvpx/aom 的 portfile 也可能退回 Unix Makefiles。缺 make 是必挂，不是概率问题。 |
| 5 | `scripts/publish.sh`：分支判定比 `refs/heads/main`，fetch/merge/push/删 tag 全部用完整 refspec | 发布仓里存在 8 月遗留的 `refs/tags/main`（指向 `85acbdc`）。git 2.51 遇到 `main` 同时可指分支与 tag 时会消歧输出 `heads/main`，`symbolic-ref --short` 和 `rev-parse --abbrev-ref` 都返回这个加长名，短名比较必挂——且脚本在写 VERSION/打 tag/push 之前就 exit，表现为"跑两次、版本号不动、无 tag、无构建"。改完整 refspec 后与野 ref 无关。 |
| 6 | 三个容器 job 的 bootstrap 清单补 `zip` | `vcpkg bootstrap` 硬性要求 `curl zip unzip tar`。裸 `ubuntu:22.04` 只有 `unzip`，`zip` 缺 → bootstrap 报 `Could not find zip` 并连挂 3 次，`Prepare Linux env` 失败、两条 Linux 构建链 skipped。runner 镜像自带 `zip`，换容器后丢失。 |
| 7 | 同一清单补 `perl`（不是 `perl-base`），control 依赖补 `liblzma-dev`/`libblkid-dev` | `openssl` 在 Linux 上是 `vendored`（从源码编译），其 `Configure` 用 `use FindBin`；裸镜像只有 `perl-base`，`FindBin` 不在其中（实测 `Can't locate FindBin.pm`）。`liblzma-dev`/`libblkid-dev` 是 runner 镜像原有、control 清单漏掉的。 |
| 8 | job 名统一为 `{家族}-{平台}{-变体}`，变体名改为按脚本名动态生成；job name 加 `||` 兜底 | 原 job 名是 `linux-yy-desk` / `windows-yy-desk`（平台在家族前，与产物命名相反）。变体 job 名还写死了 `yutomat`，加第二个变体脚本会产出重名 job。另外 matrix job 被 skipped 时 GitHub 不求值 matrix，UI 直接显示 `matrix.job_name_linux` 原文，加 fallback 后显示家族名。 |
| 9 | 源码包改为加密传输：打包后 `openssl enc -aes-256-cbc -pbkdf2 -iter 200000` 立即加密、删明文、校验 `Salted__` 文件头；10 处取包（7 Linux + 3 Windows）统一解密，密码走 `ZIP_PWD` secret | 本仓 `private: false`：artifact 元数据匿名可列，内容任何登录账号可下，**不构成访问控制边界**。包里是私有源码 + 脚本硬编码的 `YY_MQTT_PASS`/`YY_SECRET_KEY` 明文。`.git` 一直排除，`SOURCE_TOKEN` 未泄漏；仓库内无 Android 签名文件。历史 `src-3.0.121`/`src-3.0.122` 已删除。 |

### 7.3 明确未做（与方案一致，不是遗漏）

| 项 | 状态 | 说明 |
|---|---|---|
| Windows OTA 重启后的版本核对 | 沿用现有 `pending_update.json` 机制 | Windows 走 `schtasks` 延迟启动，拿不到 `Child` 句柄，无法 `try_wait`。现有 pending 机制已具备身份/版本核对，本次未改动它，避免动一条线上没出过问题的链路。Linux 侧已改为 spawn 后等 3 秒 `try_wait`。 |

### 7.4 本地验证结果

| 检查 | 结果 |
|---|---|
| `cargo check --lib --features flutter,yy_light` | 通过，0 error |
| `cargo check --lib --features flutter,yy_control,unix-file-copy-paste,hwcodec` | 通过，0 error |
| Windows 分支 API 用法（`OpenProcess` / `QueryFullProcessImageNameW` / `TerminateProcess` / ToolHelp，`x86_64-pc-windows-gnu`） | 通过，0 error（独立最小工程验证，验完已清理） |
| `build-all.yml` YAML 解析 + 13 个 job 的 `needs`/`if`/`container` 逐项核对 | 通过 |
| `bash -n scripts/publish.sh` | 通过 |

**未验证（需 CI 实跑）**：容器内 vcpkg 编译 ffmpeg、`lsb_release` = 22.04、`maxGLIBC=2.34`、门禁阈值调低必须变红。这四项只能靠一次真实构建确认，见验收清单第 6、7 项。

### 7.5 仓库历史重建（2026-12-03）

仅把 yml 里的明文删掉不够：历史 run 的日志会回显变量值，历史 artifact 里也躺着含密钥的源码包，这些不随文件修改消失。因此整体重建仓库历史。

| 动作 | 结果 |
|---|---|
| 删除全部 workflow run | 450 → 0（删除后残留 311 个孤儿 artifact 记录，单独清除 → 0） |
| 删除全部 Release | 93 → 0 |
| 删除全部 tag | 309 → 0（Release 删除时顺带清 92 个，余 217 个逐个删） |
| orphan 重建 main | 远端仅剩 1 个 commit；旧 commit 按 SHA 查询返回 `No commit found` |
| 删除残留分支 `fix/gh-release-repo-flag` | 该分支仍指向旧历史，删除后旧对象彻底不可达 |
| 本地 reflog expire + gc | `.git` 6.7 MB → 288 KB |

凭据一律由 Secrets 注入（`ZIP_PWD` / `YY_SERVER_URL` / `YY_KEY`），缺失即 `exit 1`，不回落任何默认值。

Release 全部删除不影响 OTA：正式包由人工下载后上传至自有 OTA 管理系统分发，GitHub Release 只作构建中转。

---

---

## 附录 A：证据采集命令

```bash
# Linux 产物 glibc 基线检查（打包后文件，验的就是发出去的字节）
objdump -T lib/librustdesk.so | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -V | tail -1

# 超基线符号明细（含绑定类型）
objdump -T lib/librustdesk.so | grep -E 'GLIBC_2\.(3[5-9]|[4-9][0-9])'

# 版本需求节点标记（判断是否为弱版本节点）
readelf -V lib/librustdesk.so | sed -n '/Version needs section/,$p' | grep -A2 GLIBC_2.39

# 本机 glibc 版本
ldd --version | head -1

# 门禁自检：阈值故意调低必须变红（证明不是空转）
BASE=2.30; MAX=$(objdump -T lib/librustdesk.so | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -V | tail -1)
[ "$(printf '%s\n%s\n' "$MAX" "$BASE" | sort -V | tail -1)" = "$BASE" ] && echo "漏报！" || echo "门禁正常：$MAX > $BASE"

# 压缩包内基线复验
d=$(mktemp -d) && tar xzf yy-desk-linux-x86_64-v3.0.121.tar.gz -C "$d" \
  && objdump -T "$(find "$d" -name librustdesk.so | head -1)" | grep -o 'GLIBC_[0-9.]*' | sort -V | tail -1

# OTA 日志中的自/他判定
grep -E '\[ota-pc\]' ~/.yy_light/*.log

# 进程存活与自启指向
ps -eo pid,ppid,stat,cmd | grep -E 'yy-desk|yy_light' | grep -v grep
grep Exec ~/.config/autostart/*.desktop

# Windows 自启注册项
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Run" | findstr /i yy
```

---

## 附录 B：发布操作手册

**一次性准备**

```bash
# 1. 发布仓新增 VERSION 文件，初值对齐当前源码 app_version
echo "3.0.121" > VERSION && git add VERSION && git commit -m "chore: 引入发布版本记录"

# 2. 本机 gh 登录一次（脚本查 Release 用；CI 内用 GITHUB_TOKEN 不需要）
gh auth login
```

**每次发版**

```bash
bash scripts/publish.sh
```

脚本依次执行：读 `VERSION` → +1 → 写回 → 提交 `release: vX` → 打 tag `vX` → `git push origin main vX`。

**预期结果**

| 步骤 | 现象 |
|---|---|
| push | Actions 出现 1 个 run，`guard` 判 `should_build=true` |
| bump-version | 跨境 clone 一次，产出 `src-X` artifact，记录源码 sha |
| prepare-* | 缓存命中，几十秒完成 |
| build-* | 6 个产物 job 并行 |
| release | 创建 Release `vX`，9 个产物 |
| 总耗时 | 缓存命中后约 8~12 分钟（含 Android 最慢链） |

**失败处理**

| 情况 | 处理 |
|---|---|
| 编译失败，无 Release | `git commit --allow-empty -m "retry: vX" && git push origin main`，guard 判定未发布 → 重跑同一版本 |
| Release 已创建但产物缺失 | 手动删除该 Release，再用空提交重推 |
| 需要重发已成功的版本 | 不支持，必须发新版本 |
