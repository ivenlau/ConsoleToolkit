# ConsoleToolkit

Windows 控制台工具集：系统盘瘦身（TidySys）+ winc 编辑器 Java 语言服务器一键安装（WincJaveLsp），界面统一由 `ConsoleToolkit` 界面库驱动（真彩色日志徽章、信息框、中文全角宽度排版；脚本缺失时自动使用内置回退界面）。

| 脚本 | 作用 |
|---|---|
| `TidySys.ps1` | 系统盘瘦身：大目录迁移到数据盘 + NTFS 目录联接保持原路径可用 |
| `WincJaveLsp.ps1` | winc 编辑器 Java LSP 一键安装/重装：Eclipse JDT LS + JDK 25 运行时 + Lombok agent |
| `ConsoleToolkit/` | 界面库（PowerShell 模块，可选） |

---

# TidySys

Windows 系统盘瘦身工具：把用户主目录 / AppData 下占用大的目录迁移到数据盘，并用 **NTFS 目录联接（Junction）** 保持原路径继续可用——系统与应用仍访问 `C:\...` 原路径，数据实际存储在数据盘。

```
迁移前：  C:\Users\admin\.codex  （真实数据，占 C 盘）
迁移后：  C:\Users\admin\.codex  （目录联接，指向 D 盘）
          D:\Users\admin\.codex  （真实数据，占 D 盘）
```

## 功能特性

- **逐层选择扫描范围**：主目录 / `AppData\Local` / `AppData\Roaming` / `AppData\LocalLow` / `ProgramData` / `Program Files` / 自定义路径（含范围本身作为候选），只扫描选定范围，速度快
- **多数据盘支持**：启动选盘、运行中随时切换（`d`）；自动校验 NTFS 本地盘、排除源盘、可移动盘风险警告
- **对应用完全透明**：目录联接不改变路径，无需修改任何软件配置
- **安全迁移链**：`复制 → 校验 → 改名备份 → 建联接 → 穿透读写自检 → 可选删除备份`，任一步失败自动回滚，数据不丢
- **一键恢复**：菜单按 `u` 选择已关联目录即可恢复为真实目录（复制回 C 盘 → 校验 → 移除联接 → 改名就位），全程自动回滚——避免手动删联接时误删数据盘数据
- **系统目录自动排除**：AppData 本体、UWP `Packages`、系统缓存、`Temp`、开始菜单等保护目录不可选
- **兼容新老 PowerShell**：Windows PowerShell 5.1 与 PowerShell 7+ 双版本实测通过
- **内置自检**：7 项自动化用例覆盖路径映射、保护目录、扫描、迁移回滚、数据盘校验、选择解析、摘要渲染

## 运行环境

| 项 | 要求 |
|---|---|
| 系统 | Windows 10 / 11 |
| PowerShell | 5.1 或 7+（系统自带即可） |
| 目标盘 | NTFS 本地固定盘（目录联接的硬性要求） |
| 权限 | 迁移用户目录无需管理员；迁移 ProgramData / Program Files 需管理员 |

## 快速开始

```powershell
# 交互迁移
powershell -ExecutionPolicy Bypass -File .\TidySys.ps1

# 指定数据盘（跳过选盘询问）
powershell -ExecutionPolicy Bypass -File .\TidySys.ps1 -TargetDrive E

# 自检（建议首次使用前跑一次）
powershell -ExecutionPolicy Bypass -File .\TidySys.ps1 -SelfTest
```

交互流程：

```
环境检查 → 选择数据盘 → 选择扫描范围 → 扫描（按占用排序）→ 输入编号选择 → 迁移向导
```

候选列表菜单：

```
  序号        大小     文件数  分组                目录
  ────  ──────────  ─────────  ──────────────────  ──────────────────
  1        5.52 GB      14079  AppData\Local       JetBrains
  2        5.01 GB      14832  AppData\Local       Google
  3        4.45 GB      48140  主目录              .m2
  ...

  » 输入编号迁移（如 1,3,5-8 或 all）；u=恢复  s=换扫描范围  d=数据盘  r=重扫  q=退出
```

## 工作原理

1. **复制**：`robocopy` 全量复制到数据盘同路径（如 `D:\Users\admin\.codex`）；
2. **校验**：比对文件数与字节数；
3. **备份**：原目录改名 `<名>__TidySys_bak_<时间戳>`（可选立即删除以释放空间）；
4. **联接**：原路径创建 NTFS 目录联接指向数据盘目录；
5. **自检**：通过联接做读写穿透测试，失败自动回滚（恢复原目录名）。

## 安全设计

- 迁移前请**关闭相关应用**（浏览器、IDE、Docker、WSL 等），文件占用会导致改名失败（此时自动中止、数据完好）
- 系统关键目录自动排除，不允许迁移
- 删除联接使用 `rmdir`（只删联接本身）；清理大目录用 robocopy 镜像清空——**绝不对联接做递归删除**（否则会穿透删掉数据盘真实数据）
- 迁移记录与 robocopy 详情分别写入 `%TEMP%\TidySys-<时间戳>.log` 与 `%TEMP%\TidySys_robocopy_last.log`

## 恢复方法（推荐用内置功能）

把已迁移目录还原为 C 盘真实目录：

1. 运行 `TidySys.ps1`，在候选列表菜单按 **`u`**；
2. 勾选要恢复的目录（支持 `1,3`、`all`），确认后自动执行：
   `复制数据回 C 盘暂存 → 校验 → rmdir 移除联接（只删联接本身）→ 暂存区改名回原路径 → 读写自检`；
3. 完成后可选择是否删除数据盘副本（默认保留，更安全）。

> 为什么用内置恢复而不是手动操作：手动删除联接时如果用资源管理器"删除"，会**穿透联接删掉数据盘的真实数据**。内置恢复全程不让你碰联接，且任一步失败自动回滚。

如需手动恢复（应急）：

1. 删除 C 盘联接（**务必用 `rmdir`，不要用资源管理器递归删除**）：
   ```powershell
   cmd /c rmdir "C:\Users\admin\.codex"
   ```
2. 把数据盘目录复制（或改名）回原路径：
   ```powershell
   robocopy "D:\Users\admin\.codex" "C:\Users\admin\.codex" /E
   cmd /c rd /s /q "D:\Users\admin\.codex"
   ```

## 常见问题

**Q：哪些目录不能迁移？**
系统保护目录会自动排除：AppData 三个本体、UWP `Packages`、`Microsoft\Windows` 系统缓存、`Temp`、开始菜单/Recent/OneDrive 等。这些目录迁移会导致系统或应用异常。

**Q：为什么提示"可移动盘盘符可能漂移"？**
目录联接记录的是路径而非盘符卷标，U 盘/移动硬盘下次插入时盘符可能变化导致联接失效。建议使用固定硬盘分区。

**Q：迁移会影响正在运行的软件吗？**
迁移过程本身要求相关应用已关闭；迁移完成后应用无感知——它访问的路径没有变化，只是数据落在了数据盘。

---

# WincJaveLsp

[winc](https://winc.si)（DEEIX-AI 开源的 Rust 编辑器）没有内置 Java 语言服务器，需要在 `%APPDATA%\winc\config.json` 的 `lsp.commands` 中配置自定义启动命令。WincJaveLsp 一键完成全部安装与配置：**Eclipse JDT LS + JDK 25 运行时 + Lombok agent**，并自动验证。

```
装前：  Java 文件只有基础高亮，@Data 生成的 getter 一片报红
装后：  补全 / 跳转 / 重命名 / 诊断开箱即用；项目照旧按 1.8 编译
```

## 功能特性

- **一键安装/重装**：下载（带缓存）→ SHA256/SHA1 校验 → 部署 → 写配置 → 自动验证，全流程幂等、随时重跑
- **Lombok 支持**：`-javaagent` 挂载 lombok，`@Data`/`@Builder`/`@Slf4j` 等生成的 getter/setter/log 对补全、跳转、诊断可见（agent 版本与项目依赖版本相互独立）
- **Java 1.8 项目友好**：自动探测本机 JDK 1.8 并注册为 `JavaSE-1.8` 运行时映射（老项目 `javax.*` 从 rt.jar 解析，不误报）；语言服务器运行时（JDK 25）与项目编译目标互不影响
- **winc 配置自动合并**：写前备份 `config.json.bak-<时间戳>`，只动 `lsp` 相关键，其余设置原样保留，写后回读校验、失败自动还原
- **自动验证**：LSP 握手 + Lombok 生成成员解析（内嵌迷你 Maven 探针项目），装完即测
- **单文件分发**：诊断脚本与探针项目内嵌在脚本中，安装时写出
- **内置自检**：`-SelfTest` 随时体检现有安装；诊断脚本可用于排查（见下文）

## 运行环境

| 项 | 要求 |
|---|---|
| 系统 | Windows 10 / 11 |
| PowerShell | 5.1 或 7+ |
| Python | 3.x（jdtls 的 `bin\jdtls` 启动脚本依赖它） |
| winc | 已安装并至少启动过一次（生成配置目录） |
| 磁盘 | 安装盘约 1 GB（默认装到 `D:\tools`，不占 C 盘） |

## 快速开始

```powershell
# 一键安装/重装
powershell -NoProfile -File .\WincJaveLsp.ps1

# 自检（只验证现有安装，不做改动）
powershell -NoProfile -File .\WincJaveLsp.ps1 -SelfTest

# 强制重新下载并覆盖
powershell -NoProfile -File .\WincJaveLsp.ps1 -Force

# 自定义安装目录 / 显式指定 JDK 1.8
powershell -NoProfile -File .\WincJaveLsp.ps1 -ToolsRoot E:\tools -Java8Home "D:\Program Files\Java\jdk1.8.0_92"
```

装完后**重启 winc**（或在其 LSP 面板重启服务器）即生效。首次打开 Maven 多模块项目时导入索引较慢，之后热启动即可。

交互流程：

```
环境检查 → 组件下载与校验 → 安装部署 → winc 配置合并 → 自动验证 → 安装摘要
```

## 安装内容（默认 `D:\tools`）

| 目录 | 内容 |
|---|---|
| `jdtls\` | Eclipse JDT Language Server（启动入口 `bin\jdtls`） |
| `jdk-25\` | Temurin 25 LTS——**只跑语言服务器**；项目编译目标不受影响 |
| `lombok\` | lombok agent（`-javaagent` 让生成成员对 LSP 可见） |
| `lsp-bin\` | `jdtls.cmd` 启动器 + 诊断脚本 |
| `lsp-probe\` | 验证用迷你 Maven 项目（`@Data`/`@Builder` 探针） |
| `downloads\` | 下载缓存（重装提速；`-Force` 清空重下） |

写入 winc 配置（`%APPDATA%\winc\config.json`，写前自动备份）：

- `lsp.commands.java` → 启动器 `jdtls.cmd`
- `lsp.servers.jdtls.settings` → `JavaSE-1.8` 运行时映射（自动探测本机 JDK 1.8）
- `lsp.initializeTimeout: 300`（winc 默认 15 秒，Maven 项目冷启动会被误杀成 `Language server lifecycle timed out`）

## winc 的 LSP 机制（背景）

winc 的自定义 LSP 通过 `config.json` 的 `lsp.commands` 配置：键是**语言名**，值是启动命令（字符串 / `{command, args, env}` 对象 / 数组）；`lsp.servers.<名>` 补充服务器设置，键是**启动程序名去掉扩展名**（`jdtls.cmd` → `jdtls`）。winc 以**项目根目录为工作目录**启动服务器，jdtls 启动脚本据此自动按项目隔离 `-data` 工作区。

## 排查

```powershell
# LSP 握手是否正常（应答 initialize 并给出 capabilities）
python -I D:\tools\lsp-bin\smoke_test.py <项目根>

# Lombok 生成成员是否解析（对探针项目或指定文件）
python -I D:\tools\lsp-bin\lombok_test.py <项目根> [相对文件路径]

# initialize 应答耗时（校准 lsp.initializeTimeout）
python -I D:\tools\lsp-bin\init_latency.py <项目根>
```

非默认 `-ToolsRoot` 时先 `set JDTLS_LAUNCHER=<ToolsRoot>\lsp-bin\jdtls.cmd`。

## 已知坑（脚本已处理，修改时勿踩回去）

1. **jdtls 1.64 的 bundle 要求 osgi.ee=JavaSE 25** 才能启动——其自带版本检查仍写 21，已过时；换 jdtls 版本先查它对运行 JDK 的要求。
2. **启动入口是 `bin\jdtls`**——`bin\jdtls.py` 是库模块没有 `__main__`，直接调用会静默退出 0。
3. **`.cmd` 必须 CRLF 换行**——LF 换行的批处理在 cmd.exe 下会静默失灵。
4. **`initializeTimeout` 默认 15 秒不够**——Maven 多模块项目冷启动实测 ~15.3 秒，正好被判超时杀掉。
5. **Lombok 必须挂 `-javaagent`**——挂在服务器 JVM 上（不是项目编译器），agent 版本与项目依赖版本无关。
6. **解压用系统自带 `System32\tar.exe`**——Git 的 GNU tar 会把盘符路径误判成远程主机语法（"Cannot execute remote shell"）。
7. **哈希用 .NET 加密类而非 `Get-FileHash`**——部分机器 PowerShell 模块路径被锁死、该 cmdlet 不可用。

## 卸载

删掉 `<ToolsRoot>` 下 `jdtls`、`jdk-25`、`lombok`、`lsp-bin`、`lsp-probe`、`downloads` 六个目录，
再从 `%APPDATA%\winc\config.json` 删掉 `lsp.commands.java` 与 `lsp.servers.jdtls`（或整个 `lsp` 段；备份文件可直接覆盖回去）。

---

## 目录结构

```
TidySys.ps1            # 系统盘瘦身主脚本
WincJaveLsp.ps1        # winc Java LSP 安装主脚本（内嵌诊断脚本与探针项目）
ConsoleToolkit/        # 界面库（可选；缺失时脚本自动使用内置回退界面）
```
