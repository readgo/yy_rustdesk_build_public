# PC 端升级到 yy-desk（原 yy-light）

从旧版（`yy-light-windows-x86_64-v1.0.84` 等带版本目录）升级到新版固定结构，
**只需做一次**，之后每次更新只需解压覆盖，快捷方式不再失效。

> **必须注意**：rustdesk 是单实例机制，**新进程启动时会自己退出、旧进程继续运行**——
> 所以升级前**必须显式停止旧进程**，否则文件被占用（Windows 文件锁）导致覆盖失败，
> 且用户以为升级了实际还在跑旧版。

## 推荐：用包内自带的升级脚本（会自动停旧进程）

**Windows**（管理员 PowerShell）：
```powershell
powershell -ExecutionPolicy Bypass -File upgrade-windows.ps1 -Package .\yy-desk-windows-x86_64-v<版本>.zip
```

**Linux**：
```bash
./upgrade-linux.sh ~/下载/yy-desk-linux-x86_64-v<版本>.tar.gz
```

脚本流程：**停止旧进程（含服务与残留）→ 等待退出确认 → 备份旧目录为 .bak → 解压覆盖 → 启动新版**。
旧目录备份保留，确认新版正常后手动删除即可。

下面的手工步骤供参考或脚本不可用时使用。

---

## Windows

### 1. 退出旧版

任务栏右键旧图标 → 退出；或任务管理器结束 `rustdesk.exe`。
**确认无残留**：任务管理器里搜 `rustdesk` 应无任何进程（含后台/服务），否则删除目录或覆盖会失败。

### 2. 删除旧目录

```
%USERPROFILE%\yy_light\
```

（旧版是 `yy_light\yy-light-windows-x86_64-v<版本>\rustdesk.exe` 的带版本结构，
每次更新目录名都会变，快捷方式因此失效。）

### 3. 解压新包到家目录

把 `yy-desk-windows-x86_64-v<版本>.zip` 解压到 `%USERPROFILE%`（即 `C:\Users\你的用户名\`），
得到：

```
%USERPROFILE%\yy-desk\yy-desk-windows\rustdesk.exe
```

### 4. 重建快捷方式与自启

- 桌面快捷方式 → 指向 `%USERPROFILE%\yy-desk\yy-desk-windows\rustdesk.exe`
- 开机自启：在软件设置里重新勾选「开机启动」（旧注册项指向已删除的旧路径）

### 5. 之后的更新

新包解压**覆盖** `%USERPROFILE%\yy-desk\yy-desk-windows\` 即可，爽快方式、自启均无需再动。

---

## Linux

### 1. 退出旧版

```bash
pkill -f yy-desk/yy-desk-linux   # 新版路径
pkill -f yy_light                # 旧版（若还在跑）
pgrep -af yy-desk || echo "确认无残留进程"
```

### 2. 删除旧目录

```bash
rm -rf ~/yy_light
```

### 3. 解压新包到家目录

```bash
tar xzf yy-desk-linux-x86_64-v<版本>.tar.gz -C ~
```

得到：

```
~/yy-desk/yy-desk-linux/yy-desk
```

### 4. 重建快捷方式

桌面快捷方式（.desktop 文件）的 `Exec` 改为：

```
/home/你的用户名/yy-desk/yy-desk-linux/yy-desk
```

### 5. 之后的更新

```bash
tar xzf 新包.tar.gz -C ~   # 覆盖同名目录
```

快捷方式无需再改。

---

## 常见问题

**会不会同时启动两个？**
不会。rustdesk 用系统级单实例互斥，即使新旧两个目录都在，第二个进程会直接激活已运行的实例。

**为什么旧快捷方式打不开了？**
旧快捷方式指向带版本号的旧目录，该目录已被删除。按上面步骤 4 重建一次即可。

**变体怎么选？**
- 普通用户：`yy-desk-windows` / `yy-desk-linux`（不带 `-yutomat`）
- yutomat 变体：`yy-desk-windows-yutomat` / `yy-desk-linux-yutomat`

**控制端（yy-control）路径不受影响**，仍按原有方式部署。
