# ⚡ Antigravity TPS

**为 macOS 底层深度定制的超快 Codex & Antigravity 实时测速与历史洞察工具**

*Ultra-fast, kernel-native macOS TPS monitor for OpenAI Codex & Google Antigravity — zero subprocess polling, sub-millisecond SQLite analytics, 0.1% idle CPU.*

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111111?logo=apple)](https://www.apple.com/macos/)
[![Swift 5.9+](https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Idle CPU 0.1%](https://img.shields.io/badge/Idle%20CPU-0.1%25-0EA5E9)](#实测性能数据)
[![Query 0.009 ms](https://img.shields.io/badge/Summary%20Query-0.009%20ms-10B981)](#实测性能数据)
[![100% Local Read-Only](https://img.shields.io/badge/Privacy-100%25%20Local%20Read--Only-6366F1)](#隐私与安全保证)

---

## 为什么选 Antigravity TPS

大多数测速监控器要么靠反复拉起 `ps`、`lsof` 子进程把风扇转起来，要么每次切换日期就把几万条日志重新扫一遍。

**Antigravity TPS** 直接下沉到 **macOS Darwin 内核接口**，用纯原生 Swift + `libproc` + `sysctl` + `kqueue` + POSIX `pread()` + 字典归一化 SQLite 重构整条采集与渲染链路。打开即得实时生成速度（TPS），翻阅 **10 万+ 条历史请求**依然丝滑如初，而后台静置时几乎不消耗电量和内存。

---

## 实测性能数据

以下数据来自本机真实规模数据集（约 1,039 个 Antigravity SQLite 库 / 4.2 GB 与 823 份 Codex 日志 / 2.0 GB，含近 700 份 `.jsonl.zst` 压缩日志，总计约 10 万+ 条索引记录）：

| 核心指标 | 优化前 | **Antigravity TPS 3.x** | 提升幅度 |
| :--- | :---: | :---: | :---: |
| 进程与监听端口发现 | 28.35 ms（`ps` 子进程） | **1.63 ms（`libproc` + `sysctl`）** | **快 17.3×** |
| 后台空转 CPU | 8.1% | **0.1%** | **降低 98.8%** |
| 常驻内存 RSS | 395.9 MB | **138.8–144 MB** | **降低 63%+** |
| 本地索引库体积 | 70.86 MB | **38.06 MB**（字典归一化） | **缩小 46.3%** |
| 历史看板汇总查询 | 全表聚合 | **0.009–0.010 ms**（`WITHOUT ROWID`） | **亚毫秒级** |

> 所有核心模块均配有回归单元测试（`17/17` 通过）与独立性能基准工具 `TPSBench`。

---

## 核心技术亮点

### 1. 零子进程 macOS 内核级探测
- **进程内直读内核表**：彻底抛弃 `/bin/ps` 与 `/usr/sbin/lsof`，直接调用 `proc_listpids`、`proc_name`、`sysctl(KERN_PROCARGS2)`、`proc_pidinfo` 与 `proc_pidfdinfo` 获取本地服务进程与 TCP 监听端口。
- **`kqueue` 退出秒感知与防 PID 复用**：通过 `EVFILT_PROC` + `NOTE_EXIT` 零轮询监听目标进程生命周期，结合内核 `p_starttime` 校验防止 PID 复用导致误连。
- **三信号活跃投票 + 指数退避状态机**：融合本地服务状态、摘要库与近 15 秒 `.db-wal` 写入三路信号精准判定生成中会话，内置 `disconnected` / `discovering` / `probing` / `connected` / `degraded` 连接状态机。

### 2. 为续航而生的能效调度器
- **真正的 App Nap 友好设计**：监听窗口遮挡、最小化、低电量模式与系统 `thermalState`，窗口不可见时直接停掉 1 Hz UI 时钟。
- **合并唤醒定时器**：采用带容差（`leeway`）的动态 `DispatchSourceTimer`，告别无意义的后台空转。

### 3. 亚毫秒级存储与流式解析
- **字典归一化 SQLite（`index-v3.sqlite`）**：将长路径、模型名与账号拆入独立字典表，主表与 B-tree 索引全部使用整数外键 ID，大幅降低磁盘与内存映射压力。
- **差量预聚合汇总表**：基于 `WITHOUT ROWID` 的每日模型统计表在文件事务内做「减旧加新」，看板查询只需 **0.009 ms**。
- **POSIX `pread()` 增量尾读 + 单通道 Zstd 流式解压**：追加写入的 `.jsonl` 日志只读新增字节，静态链接 `libzstd` 单通道解压 `.jsonl.zst`，告别整文件反复 `mmap`。
- **历史库自动兼容兜底**：针对已关闭且无 `-wal` 文件的 WAL 标记历史库，在惰性 `SQLITE_CANTOPEN` 时自动以 `?mode=ro&immutable=1` 安全只读恢复，找回被其他工具遗漏的历史记录。

### 4. 克制极简的原生界面与 120fps 虚拟表格
- **一眼看清上游节点与真实速度**：Antigravity 视图聚焦最核心信息，请求表保留时间、聊天会话、上游节点与请求 TPS。
- **智能后缀识别**：上游节点默认展示真实响应模型，普通型号与多字母后缀（如 `-high`、`-medium`、`-helium`、`-trial`、`-tiered`）以及 `-n` 保持清爽黑色，其余横杠加单字母变体后缀自动标红提示。
- **精细化 TPS 散点图**：0–400 TPS 区间按 50 TPS 精细分格（整百实线、半百虚线），超出 400 时上限按整百紧凑自适应，绝不裁切峰值点。
- **原生 `NSTableView` 分页预取**：支持 10 万+ 行记录流畅滚动与后台邻页预取。
- **完整支持多级子智能体**：实时追踪主会话与子智能体生成速度，无数量上限截断。
- **规则热重载与漂移审计**：支持通过 `model-rules.override.json` 热更新模型映射规则，并自动记录服务端枚举变化。

---

## 隐私与安全保证

- **100% 本地只读运行**：严格以只读方式读取本地历史数据，**绝不修改** `~/.gemini` 或 `~/.codex` 中的任何用户文件。
- **零遥测零上传**：不含任何第三方统计、广告或云端回传逻辑。
- **本地服务安全连接**：探测本地回环端口时启用严格证书校验与进程身份核验。

---

## 快速构建与运行

### 环境要求
- macOS 14.0+（推荐 Apple Silicon）
- Xcode Command Line Tools（Swift 5.9+）
- Homebrew `zstd`（用于静态链接高速 Zstd 解压）

```bash
brew install zstd
```

### 运行测试与基准

```bash
# 运行全部单元测试
swift test

# 运行底层性能基准测试
swift run -c release TPSBench
```

### 打包为 `.app` 应用

```bash
# 默认输出到 ./dist/Antigravity TPS.app
./scripts/build-app.sh

# 或指定输出目录
./scripts/build-app.sh "/path/to/output"
```

---

## 项目结构

```text
AntigravityTPS/
├── Package.swift
├── VERSION
├── CHANGELOG.md
├── Resources/
│   ├── AppIcon.icns
│   ├── ThirdParty-LICENSE.txt
│   └── Zstd-LICENSE.txt
├── Sources/
│   ├── AntigravityTPS/          # SwiftUI + AppKit 原生界面、EnergyScheduler、虚拟表格
│   ├── TPSCollectors/           # libproc/sysctl 探测、kqueue 监控、Codex/AGY 采集器
│   ├── TPSCore/                 # 字典归一化 SQLite、零拷贝字节扫描、Protobuf、Zstd、模型目录
│   └── TPSBench/                # 自动化性能基准工具
├── Tests/
│   └── TPSTests/                # 17 项单元与回归测试
└── scripts/
    └── build-app.sh             # 一键 Release 编译、签名与打包脚本
```

---

## 许可与致谢

- 第三方组件许可详见 [Resources/ThirdParty-LICENSE.txt](Resources/ThirdParty-LICENSE.txt) 与 [Resources/Zstd-LICENSE.txt](Resources/Zstd-LICENSE.txt)。
- 历史版本演进与全部优化细节详见 [CHANGELOG.md](CHANGELOG.md)。
