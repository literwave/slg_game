# 网关扩展

## 已实现：进程内多个 worker

`.gated` 监听 `gate_port`，只做 `accept`。连接轮流交给 `gate_cnt` 个 `gate_worker`，每个 worker 是独立的 skynet 服务，各自做 WebSocket 读写、token 校验和转发。客户端仍连接同一个地址，登录服不感知 worker。

agent 池由 `.gated` 统一创建，所有 worker 共用。玩家按 `userId % agent 数` 固定分配，所以同一次在线期间换 worker（重连被分到另一个 worker）仍然进同一个 agent，不会两份数据同时在内存里。

同一玩家再登录时，agent 踢掉旧连接再接受新的。旧连接可能在另一个 worker 上，踢人和随后到达的断线通知都按 fd 区分，不会把新会话登出。

配置在 `config/main_node`：

| 项 | 作用 |
|----|------|
| `gate_cnt` | worker 数量，默认 3 |
| `agent_init_cnt` | agent 数量，默认 4。改它会改变玩家落点，必须重启，不能在运行中改 |

关服顺序：停掉监听，worker 停止转发，agent 逐个下线落盘，worker 再断开客户端连接。

验证过的范围：单独起网关，3 个 worker、2 个 agent、两个 WebSocket 客户端。两条连接分到不同 worker，两个玩家落到各自固定的 agent，登录过程中 agent 推的包能到达客户端，关服按上面的顺序执行。顶号和完整登录流程还没在这个测试里覆盖。

## 还没做：跨进程、跨机器

当前登录选服由独立 `login-server`（`slg_game_gm`）通过全局共享 Redis 服务发现（`sd:live:*`）获取各区服的 `gate_addr` 并签发一次性 `ticket`；每个游戏服节点（如 `game120`）只启动一个 `.gated`，因此客户端直连对应区服唯一的网关地址。

如果未来单个区服需要跨进程部署多个网关节点（多 `.gated` 进程）：
- 登录服可将同一 `server_id` 下的多个网关地址按负载均衡下发，或前置 Nginx/SLB 转发；
- **关键前提**：跨进程后 `agent` 池不再共享内存，若同一玩家两次登录落到不同进程的 `agent` 会导致双份数据并发写冲突。因此扩展跨进程网关前，必须先将 `gated` 拆为无状态纯转发网关，并通过 Skynet Cluster 按 `userId` 固定路由到后端统一的 `agent` 节点。
