<div align="center">

<img src="docs/assets/logo.svg" width="128" height="128" alt="SLG Game Server Logo" />

# SLG Game Server

**基于 Skynet + Lua 5.4 的中大型实时策略国战（SLG）游戏服务端架构**

[![Skynet](https://img.shields.io/badge/Skynet-v1.6.0-blue.svg)](https://github.com/cloudwu/skynet)
[![Lua](https://img.shields.io/badge/Lua-5.4.5-2C2D72.svg)](https://www.lua.org/)
[![MongoDB](https://img.shields.io/badge/MongoDB-3.6+-47A248.svg)](https://www.mongodb.com/)
[![Redis](https://img.shields.io/badge/Redis-Service%20Discovery-DC382D.svg)](https://redis.io/)
[![Protocol](https://img.shields.io/badge/Protocol-WebSocket%20%2B%20Protobuf-orange.svg)](#)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](#license)

[核心玩法](#核心玩法模块) · [系统架构](#系统架构) · [快速开始](#快速开始) · [配置与安全](#配置与上线安全) · [数据与 ORM](#数据持久化与-orm) · [开发指南](#开发指南)

</div>

---

## 项目生态

本项目是一套完整的 **SLG 策略国战游戏全栈方案** 中的游戏服务端核心，各仓库职责解耦、共享同一份协议与数据约定：

| 仓库 | 技术栈 | 职责 |
| :--- | :--- | :--- |
| **`slg_game`**（本仓库） | Skynet (C) + Lua 5.4 + CJSON + PBC | 游戏服（`game`）与中心服（`center`）：网关、玩家逻辑、大世界、战斗、联盟、ORM 持久化 |
| **[`slg_game_client`](https://github.com/literwave/slg_game_client)** | Cocos Creator 3.8.8 + TypeScript | 游戏客户端：登录选服、大世界沙盘、内城建设、行军攻城与战报回放 |
| **[`slg_game_gm`](https://github.com/literwave/slg_game_gm)** | Go + Gin + Vue 3 + MongoDB | 同仓双进程：内网 **GM 管理后台**（`:8080`）与公网无状态 **独立登录服**（`:8081`） |
| **[`game_common`](https://github.com/literwave/game_common)** | Protobuf + 策划导表（Submodule） | 客户端与服务端共享的协议定义（`.proto` / `.pb`）及配置表 |

---

## 核心玩法模块

| 领域 | 模块 | 能力概述 |
| :--- | :--- | :--- |
| **大世界与行军** | `world` / `march` / `land` / `mark` | 1000×1000 沙盘、JPS 寻路（C 扩展）、AOI 九宫格视野（C 扩展）、出征/召回/采集、资源地首占、大地图标记 |
| **城池与国战** | `city` / `encounter` / `battle` / `report` | 联盟城池攻城、城墙/守军多轮结算、同格遭遇战、独立 `.battle` 战斗结算服务、结构化战报与回放 |
| **内城与养成** | `user` / `build` / `hero` / `skill` / `item` / `troop` / `lottery` | 主城建筑升级与迁城、武将/技能/装备、道具背包、多编队与伤兵机制、抽卡保底与资源流水 |
| **社交与运营** | `union` / `chat` / `mail` / `task` / `activity` / `rank` / `system_open` | 联盟管理、世界/联盟/私聊历史记录、个人与全服邮件、任务/活动、多维度排行榜、功能开启控制 |

---

## 系统架构

### 全局拓扑

```mermaid
flowchart TB
    Client["Cocos Creator 客户端"]
    Proxy["Nginx / SLB 接入层<br/>TLS 终结 · 限流 · 反代"]

    subgraph Platform["平台服务 · slg_game_gm"]
        direction TB
        LoginSrv["login-server :8081<br/>账号鉴权 · 选服 · 签票"]
        GMSrv["gm-server :8080 · 内网<br/>运营后台 · 状态 · 公告"]
    end

    subgraph Game["游戏服 · game120"]
        direction TB
        Gated["gated :33022 + Worker<br/>WS 读写 · 原子验票"]
        Agents["agent 池 + 业务服务<br/>world · battle · union · mail"]
        MongoSvc[".mongodb 分片连接池<br/>多写分片 + 独立读连接"]
        Gated --> Agents --> MongoSvc
    end

    subgraph CenterSub["中心服 · center"]
        direction TB
        Center["center 协调节点<br/>跨服路由 · 集群拓扑"]
    end

    subgraph Data["共享数据层"]
        direction LR
        Redis[("全局 Redis<br/>服务发现 · 一次性票据")]
        Mongo[("MongoDB<br/>角色存档 · 账号 · 配置")]
    end

    Client --> Proxy
    Proxy -->|HTTPS| LoginSrv
    Proxy -->|WSS| Gated

    LoginSrv --> Redis
    LoginSrv --> Mongo
    GMSrv --> Redis
    GMSrv --> Mongo

    Gated -.->|原子验票| Redis
    Center -.->|心跳发现| Redis
    MongoSvc --> Mongo

    classDef client fill:#1E293B,stroke:#E2B86B,stroke-width:2px,color:#F8FAFC
    classDef edge fill:#1F2937,stroke:#F59E0B,stroke-width:1.5px,color:#FEF3C7
    classDef svc fill:#0F172A,stroke:#60A5FA,stroke-width:1.5px,color:#E2E8F0
    classDef data fill:#14261C,stroke:#34D399,stroke-width:1.5px,color:#D1FAE5

    class Client client
    class Proxy edge
    class LoginSrv,GMSrv,Gated,Agents,MongoSvc,Center svc
    class Redis,Mongo data
```

### 玩家登录与进服流程

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant L as login-server (:8081)
    participant R as 全局 Redis
    participant G as game gated (:33022)
    participant A as agent + MongoDB

    C->>L: 账号密码 / 游客登录
    L-->>C: 返回玩家 JWT 与区服列表
    C->>L: 选服请求 /api/v1/login/enter
    L->>R: SET login:ticket:<tk> (EX 30s)
    L-->>C: 返回 gate_addr + 一次性 ticket
    C->>G: WebSocket 直连，首包携带 ticket
    G->>R: GETDEL 原子消费并校验 server_id
    G->>A: 按 user_id % N 路由，顶号并单次读档
    A-->>C: 返回登录成功，进入游戏
```

---

## 核心工程特性

- **多节点自动组网**：基于全局 Redis 租约与 Pub/Sub 实时同步 `center` 和各 `game` 节点拓扑，自动触发 `cluster.reload`，GM 后台与登录服实时可见区服在线状态和人数。
- **高并发数据管线**：
  - `.mongodb` 按 `(集合, 主键)` 哈希分片并发读写（同文档严格保序，不同玩家互不阻塞），全表扫描走独立读连接；
  - Schema 驱动 ORM 自动追踪脏字段，已落库文档只更新变更字段（`user_data` 单字段写入体积减少 **93%+**），后台 500ms 合批写入并自动启用 `ordered = false`；
  - 内置慢查询告警（`[mongo slow]`）和 `CMD.stats()` / `MONGO_SLAVE.stats()` 运行时统计。
- **确定性并发与唯一 ID**：玩家固定落点 + 独立串行队列，杜绝双开与竞态；对象 ID 采用 53 位 JS 安全雪花算法（[unique_id.lua](logic/base/unique_id.lua)），多 agent 无冲突、防时钟回拨、前端不丢精度。
- **安全热更与优雅关服**：热更先整批编译再原子生效（`shell/hot_update.sh`）；关服严格按「摘除发现 → 停接入 → 下线落盘 → 关数据库」顺序执行（`shell/stop.sh`）。
- **生产安全护栏**：游戏内 GM 指令默认关闭（`gm_enabled`、`gm_allow_code`、`gm_whitelist` 三重隔离），配套提供 Nginx `HTTPS + WSS` 反代模板（[deploy/nginx-wss.conf.example](deploy/nginx-wss.conf.example)）。

---

## 性能参考

> 测试环境：本机 WSL2（i7-12650H / 16 线程 / 7.6 GB 内存），单服 `thread = 8`、`gate_cnt = 3`、`agent_init_cnt = 4`，同机运行游戏服、MongoDB、Redis 与机器人。详细数据见 [PERFORMANCE_ANALYSIS.md](PERFORMANCE_ANALYSIS.md) 与 [docs/BACKEND_CAPACITY.md](docs/BACKEND_CAPACITY.md)。

| 场景 | 活跃 / 在线 | 稳定吞吐 | 关键延迟 | 失败率 |
| :--- | :---: | :---: | :---: | :---: |
| **混合读写（180s 长稳，含行军 + 十连抽卡 + 核库）** | **1,500** | 3,000 动作/秒（54 万次） | 总 P99 **35.9 ms** / 世界帧 **≤20 ms** | 0% |
| **纯读在线（心跳 + 查档案/武将/编队）** | **2,500** | ~12,800 req/s | P50 **2.3 ms** / P99 **16.0 ms** | 0% |
| **极限零间隔突发（协议吞吐上限）** | **180** | ~22,000 req/s | P50 **5.6 ms** / P99 **60.0 ms** | 0% |
| **世界帧 AOI + 行军（10 万实体 + 100 行军）** | — | 400 帧采样 | P50 **0.25 ms** / P99 **0.98 ms** | 0% |
| **ORM 字段增量写（`user_data` / `alliance_data`）** | — | BSON 体积对比 | 写入体积减少 **93.5% – 97.0%** | — |

---

## 快速开始

### 1. 环境准备

- **系统**：Linux（推荐 Ubuntu 22.04）或 macOS；Windows 请在 WSL2 Ubuntu 22.04 中运行
- **编译工具**：`gcc`、`make`、`autoconf`
- **基础服务**：Redis、MongoDB 3.6+

```bash
# Ubuntu / Debian / WSL2
sudo apt update && sudo apt install -y git build-essential autoconf redis-server
sudo systemctl enable --now redis-server
# 确保本机 MongoDB 27017 已启动（mongosh --eval 'db.runCommand({ping:1})'）
```

### 2. 拉取代码与编译

```bash
git clone --recurse-submodules git@github.com:literwave/slg_game.git
cd slg_game

# game_common 仅检出服务端所需的协议与导表
git -C game_common sparse-checkout init
git -C game_common sparse-checkout set '/pb/' '/pb/**' '/proto/' '/proto/**' '/server/' '/server/**'

# 一键编译 Skynet、cjson.so、protobuf.so、navigation/c.so、aoi/c.so
make
```

### 3. 启动 / 停止 / 重启集群

`shell/start.sh`、`shell/stop.sh`、`shell/restart.sh` 统一支持目标参数 `[all|game|center]`（默认 `all`）：

```bash
# 同时启动中心服（center）与游戏服（game120）
./shell/start.sh all --no-tail

# 单独操作游戏服或中心服
./shell/restart.sh game --no-tail
./shell/start.sh center -f          # 前台调试模式
./shell/stop.sh all                 # 按依赖顺序安全落盘关服（切勿 kill -9）
```

### 4. 联动平台服务与客户端

1. 在配套仓库 [`slg_game_gm`](https://github.com/literwave/slg_game_gm) 中启动 **GM 后台**（`:8080`）与 **独立登录服**（`:8081`），连接同一个本地 Redis（`127.0.0.1:6379`）与 MongoDB（`127.0.0.1:27017`）。
2. 打开 [`slg_game_client`](https://github.com/literwave/slg_game_client)（Cocos Creator 3.8.8），预览默认走 `local` 环境（连接 `http://127.0.0.1:8081`），登录即可自动发现 `game120` 并进入游戏。

<details>
<summary><strong>Windows WSL2 完整环境搭建指南</strong></summary>

1. 管理员 PowerShell 安装 Ubuntu 22.04：`wsl --install -d Ubuntu-22.04`（确认 `wsl -l -v` 为 WSL2）。
2. 如需 `systemctl`，确保 `/etc/wsl.conf` 包含 `[boot]\nsystemd=true`，执行 `wsl --shutdown` 后重进。
3. **代码务必放在 Linux 磁盘（如 `~/slg_game`）**，切勿放 `/mnt/c` 或 `/mnt/d`，避免 DrvFS 编译极慢与权限问题。
4. 在 WSL 内生成 SSH key（`ssh-keygen -t ed25519`）并添加到 GitHub，以拉取子模块。
5. Windows 侧 Cocos 客户端默认可直接访问 `127.0.0.1:8081`（登录服）与 `127.0.0.1:33022`（网关）；如连不上可用 `hostname -I` 获取 WSL IP。

</details>

<details>
<summary><strong>子模块更新与协议同步规范（game_common / skynet）</strong></summary>

- **更新协议与导表**（务必带上 `game_common` 路径，**禁止**不带路径执行 `git submodule update --remote`，以免破坏钉住的 Skynet v1.6.0）：
  ```bash
  git submodule update --init --remote game_common
  bash shell/test.sh
  ```
- 协议文件（`.proto` / `.pb` / `net_pb.lua`）只在 `game_common` 仓库修改，本仓库只拉取不直接编辑。
- 更新协议或 `orm/schema/*.td` 后需正常关服重启，不可仅热更 Lua。

</details>

---

## 目录结构

```text
slg_game/
├── start_up/                 # 节点启动入口：main_start.lua (game) / center_start.lua (center)
├── config/                   # 节点配置：main_node / center_node / test_node / bench_node / clustername.lua
├── deploy/                   # 生产部署模板（nginx-wss.conf.example）
├── shell/                    # 启停、编译、热更、测试、压测、控制台脚本
├── logic/
│   ├── common/service/       # 跨节点公共服务（cluster_common 全局 Redis 服务发现）
│   ├── center/service/       # 中心服服务（center / mcs / http_agent / gamelog）
│   ├── game/service/         # 游戏服服务
│   │   ├── gated/            # 网关监听、连接分发与关服协调
│   │   ├── gate_worker/      # WebSocket 读写、一次性票据原子验签与转发
│   │   ├── agent/            # 玩家 Actor（module/* 挂载全部玩法模块）
│   │   ├── world/            # 大地图、AOI、寻路、城池攻城、土地与遭遇
│   │   ├── battle/           # 独立战斗计算服务
│   │   ├── main_mongodb/     # MongoDB 并发分片池、批量写入与慢查询统计
│   │   └── mail / union / activity / gameserver / game_sid / mcs / gamelog / load_xls
│   ├── base/                 # OOP 基类、Import 热更、mongo_slave、unique_id、分级日志
│   └── define/               # 常量与配置表封装
├── orm/                      # 游戏侧 ORM 入口与 orm/schema/*.td 持久化定义
├── lualib/                   # ORM 核心、mongo_batch、protobuf、aoi 等 Lua 库
├── vendor/                   # 第三方 C 扩展子模块（lua-cjson / slg-navigation / aoi / pbc）
├── skynet/                   # Submodule：cloudwu/skynet (v1.6.0)
├── game_common/              # Submodule：共享协议与策划表
├── test/                     # 单元测试（test/unit）与压测机器人（test/bench）
└── docs/                     # 专题架构与设计文档
```

---

## 配置与上线安全

主节点配置文件：[config/main_node](config/main_node)，中心节点配置：[config/center_node](config/center_node)。

| 配置项 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `host_id` / `nodename` | `120` / `game` | 区服号与节点前缀，拼出集群节点名 `game120` |
| `gate_address` / `gate_port` | `127.0.0.1` / `33022` | 网关监听地址与端口；公网部署需配 `gate_public_host` |
| `gate_cnt` / `agent_init_cnt` | `3` / `4` | 网关 worker 数与固定 agent 池大小（改 `agent_init_cnt` 需重启） |
| `global_redis_*` / `redis_*` | `127.0.0.1:6379` | 全局服务发现 & 票据校验 Redis（多机部署时指定 `global_redis_*`） |
| `mongodb_pool_size` / `mongodb_slow_ms` | `4` / `50` | `.mongodb` 分片写连接数（另加 1 条独立读连接）与慢操作日志阈值（ms） |
| `mongo_flush_delay` / `mongo_batch_limit` | `50` / `128` | 后台刷盘合批窗口（tick，50=500ms）与单轮上限 |
| `gm_enabled` / `gm_allow_code` / `gm_whitelist` | `1` / `0` / `""` | **上线前务必置 `gm_enabled = 0`**；测试服可配白名单并禁用 `code` |

### 生产上线检查清单

- [ ] 游戏服 `config/main_node` 设置 `gm_enabled = 0`、`gm_allow_code = 0`，并配置公网 `gate_public_host`
- [ ] 修改 `slg_game_gm` 中的 `jwt.secret`、`login.jwt_secret` 与 `game.sign_secret`
- [ ] 配置前置 Nginx / SLB 做 `HTTPS`（`:8081`）与 `WSS`（`:33022`）终结（模板见 [deploy/nginx-wss.conf.example](deploy/nginx-wss.conf.example)）
- [ ] 防火墙限制 `gm-server :8080`、`mcs :33023`、`console :8000`、`cluster :2528`、MongoDB、Redis 仅内网可达

---

## 数据持久化与 ORM

采用 **OOP 行为与 ORM 数据分离** 设计（详见 [lualib/orm/init.lua](lualib/orm/init.lua) 与 [mongo_slave.lua](logic/base/mongo_slave.lua)）：

- **Schema 驱动**：`orm/schema/*.td` 声明持久化结构，加载与赋值自动类型校验；`map<number, ...>` 落库自动转字符串键、加载还原数字键，路径禁止出现纯数字段与 `@` 前缀。
- **增量落盘**：已落库的 struct 文档仅修改少量顶层字段时自动生成单条原子 `patch`（`$set`/`$unset`），新文档或改动过半自动写整包 `dat`；同一文档连续 `patch` 自动合并。
- **可靠关服与重试**：普通写操作在 500ms 窗口内合批异步落盘，下线与跨服关键点走 `flush_snapshot()`，关服走 `flush_sync()` 全量排空；失败保留待写队列并按原序重试。

---

## 开发指南

### 新增 Agent 玩法模块
1. 在 `orm/schema/` 新增 `.td` schema，并在 [orm/init.lua](orm/init.lua) 注册 `SCHEMA_FILES` 与 `CLS_*` 常量。
2. 在 `logic/game/service/agent/module/<mod>/` 实现 `base.lua`（`self._data = ORM.new(...)`）与 `mgr.lua`（`ORM.load(...)`）。
3. 在 `logic/game/service/agent/global.lua` 通过 `Import(...)` 挂载模块全局名，下线时在 `on_user_logout` 中调用 `ORM.unbind`。

### IDE 代码跳转（LuaLS / Import）
项目使用自定义 `Import("../...")`（`setfenv`）支持无状态中断热更。已内置 [.luarc.json](.luarc.json) 与 `.vscode/luals_import_plugin.lua`（纯内存虚拟映射，零修改业务代码）：
1. 在 VS Code / Antigravity / Cursor 安装 **Lua (`sumneko.lua`)** 扩展；
2. 首次加载时点击弹窗 **`Trust and load this plugin`**（未生效时执行 `Lua: Restart Lua Language Server`）；
3. 即可对 `ACCOUNT.sdk_login_ok`、`HERO_MGR.*` 等全局 `Import` 模块直接 `Ctrl+点击` / `F12` 跳转到实现行。

---

## 常用脚本与测试

| 脚本 | 说明 |
| :--- | :--- |
| `make` / `sh shell/build.sh` | 编译 Skynet 及全部 C 扩展（`cjson` / `protobuf` / `navigation` / `aoi`） |
| `./shell/start.sh [all\|game\|center] [-f] [--no-tail]` | 启动集群或单个节点（默认后台启动并等待就绪） |
| `./shell/stop.sh [all\|game\|center]` | 安全关服（摘节点 → 下线落盘 → 关库退出） |
| `./shell/restart.sh [all\|game\|center]` | 先安全停服再启动 |
| `./shell/hot_update.sh <file...> [-c]` | 原子编译并热更 Lua 文件，`-c` 同步重载导表 |
| `./shell/test.sh` | Lua / Shell 语法检查 + 全部单元测试（无需起服） |
| `./shell/test_db.sh` | 连接本机 MongoDB 跑独立测试库持久化集成测试 |
| `./shell/bench.sh [-u 人数] [-d 秒数] [--relogin]` | 压测机器人与顶号验证 |
| `./shell/console.sh` | 连接 Debug Console（默认 `127.0.0.1:8000`） |

---

## 专题文档

- [FRAMEWORK_REVIEW.md](FRAMEWORK_REVIEW.md) — 框架架构评审与演进路线
- [PERFORMANCE_ANALYSIS.md](PERFORMANCE_ANALYSIS.md) — 并发压测数据与容量水位分析
- [docs/BACKEND_CAPACITY.md](docs/BACKEND_CAPACITY.md) — 后端容量评估与瓶颈定位
- [docs/GATE_SCALING.md](docs/GATE_SCALING.md) — 网关多 Worker 与跨进程扩展方案
- [docs/地图构建流程.md](docs/地图构建流程.md) — 大世界地图生成、校验与版本锁定
- [docs/联盟城池攻城.md](docs/联盟城池攻城.md) — 联盟攻城状态机与跨服务一致性设计

---

## License

本仓库业务代码采用 **MIT License**；[Skynet](https://github.com/cloudwu/skynet) 及 `vendor/` 下第三方组件遵循其各自开源协议。
