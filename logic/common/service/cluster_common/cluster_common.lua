local skynet = require "skynet"
require "skynet.manager"
local queue = require "skynet.queue"
local cluster = require "skynet.cluster"
local redis = require "skynet.db.redis"
local cjson = require "cjson.safe"

-- 基于全局共享 Redis 的集群服务发现（Lease 租约 + Pub/Sub 实时通知 + 周期全量对账）：
--   1. 存活租约：SADD <prefix>:nodes <nodename> + SET <prefix>:live:<nodename> <json> EX <ttl>
--      周期续租用 SET ... EX <ttl> XX，仅在首次上线、过期重连、元数据变更或关服下线时 PUBLISH 事件
--   2. 近实时感知：redis.watch 订阅 <prefix>:events，毫秒级感知上下线并自动 cluster.reload 路由
--   3. 兜底对账：定时 SMEMBERS + MGET 全量比对，兜底进程强杀（TTL 自然过期）与闪断漏包

local role_arg = ...
local ROLE = (role_arg and role_arg ~= "") and role_arg or (skynet.getenv("nodename") or "game")

local HEARTBEAT_INTERVAL_CS = math.max(10, math.floor(tonumber(skynet.getenv("cluster_heartbeat_cs")) or 500))
local RECONCILE_INTERVAL_CS = math.max(20, math.floor(tonumber(skynet.getenv("cluster_reconcile_cs")) or 1000))
local RETRY_INTERVAL_CS = math.max(10, math.floor(tonumber(skynet.getenv("cluster_retry_cs")) or 200))
local LEASE_TTL_SEC = math.max(2, math.ceil(tonumber(skynet.getenv("cluster_ttl_sec")) or 15))
local SHUTDOWN_TIMEOUT_CS = math.max(10, math.floor(tonumber(skynet.getenv("cluster_shutdown_timeout_cs")) or 100))

local KEY_PREFIX = skynet.getenv("sd_prefix") or "sd"
local NODES_SET_KEY = KEY_PREFIX .. ":nodes"
local LIVE_KEY_PREFIX = KEY_PREFIX .. ":live:"
local EVENTS_CHANNEL = KEY_PREFIX .. ":events"
local LOCAL_NAME = ".cluster_common"

local CMD = {}
local is_closing = false
local conn_lock = queue()

local pub_conn = nil
local sub_conn = nil
local pub_connected = nil
local watch_connected = nil

-- 本地实时镜像：[nodename] = { nodename, role, server_id, cluster_addr, gate_addr, open_time, updated_at }
local live_nodes = {}
-- 已同步给 clusterd 的节点地址镜像：[nodename] = cluster_addr | false
local synced_cluster_addrs = {}

local self_nodename = nil
local node_meta = nil
local heartbeat_started = false
local registered_once = false
local last_published_sig = nil

-- ==================== 工具函数 ====================

local function get_redis_conf()
	local host = skynet.getenv("global_redis_host")
	local port = skynet.getenv("global_redis_port")
	local password = skynet.getenv("global_redis_password")
	local db = skynet.getenv("global_redis_db")
	if not host or host == "" then
		host = skynet.getenv("redis_host") or "127.0.0.1"
		port = skynet.getenv("redis_port") or 6379
		password = skynet.getenv("redis_password")
		db = skynet.getenv("redis_db")
	end
	local conf = {
		host = host,
		port = tonumber(port) or 6379,
	}
	if password and password ~= "" then
		conf.auth = password
	end
	if db and tostring(db) ~= "" then
		conf.db = tonumber(db)
	end
	return conf
end

local function lookup_cluster_addr_from_file(nodename, cluster_path)
	local path = cluster_path or skynet.getenv("cluster")
	if not path or path == "" then
		return nil
	end
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local source = f:read("*a")
	f:close()
	local conf = {}
	local fn = load(source, "@" .. path, "t", conf)
	if not fn or not pcall(fn) then
		return nil
	end
	local addr = conf[nodename]
	return type(addr) == "string" and addr or nil
end

local function safe_json_decode(raw)
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local tbl = cjson.decode(raw)
	if type(tbl) ~= "table" then
		return nil
	end
	return tbl
end

local function clean_null(v)
	if v == cjson.null then
		return nil
	end
	return v
end

local function copy_node_info(entry)
	return {
		nodename = entry.nodename,
		role = entry.role,
		server_id = entry.server_id,
		cluster_addr = entry.cluster_addr,
		gate_addr = entry.gate_addr,
		gm_addr = entry.gm_addr,
		open_time = entry.open_time,
		online = entry.online,
		updated_at = entry.updated_at,
	}
end

local function call_with_timeout(timeout_cs, fn, ...)
	local co = coroutine.running()
	if not co then
		return pcall(fn, ...)
	end
	local finished = false
	local ok, ret
	skynet.fork(function(...)
		local call_ok, call_ret = pcall(fn, ...)
		if not finished then
			finished = true
			ok, ret = call_ok, call_ret
			skynet.wakeup(co)
		end
	end, ...)
	if not finished then
		skynet.timeout(timeout_cs, function()
			if not finished then
				finished = true
				ok, ret = false, "redis op timeout"
				skynet.wakeup(co)
			end
		end)
		skynet.wait(co)
	end
	return ok, ret
end

local function close_conn_quietly(conn)
	if conn then
		pcall(conn.disconnect, conn)
	end
end

local function ensure_pub_conn()
	if pub_conn then
		return pub_conn
	end
	return conn_lock(function()
		if pub_conn or is_closing then
			return pub_conn
		end
		local conf = get_redis_conf()
		local ok, conn = pcall(redis.connect, conf)
		if not ok or not conn then
			if pub_connected ~= false then
				pub_connected = false
				LOG._warn("global redis connect failed (%s:%s): %s", conf.host, tostring(conf.port), tostring(conn))
			end
			return nil
		end
		pub_conn = conn
		if pub_connected ~= true then
			pub_connected = true
			LOG._info("global redis connected (%s:%s)", conf.host, tostring(conf.port))
		end
		return pub_conn
	end)
end

local function reset_pub_conn(failed_conn, err)
	if pub_conn == failed_conn then
		pub_conn = nil
		close_conn_quietly(failed_conn)
	end
	registered_once = false
	if pub_connected ~= false and not is_closing then
		pub_connected = false
		LOG._warn("global redis pub disconnected: %s", tostring(err))
	end
end

-- ==================== 路由同步与本地镜像维护 ====================

local function normalize_entry(raw_tbl)
	if type(raw_tbl) ~= "table" or type(raw_tbl.nodename) ~= "string" or raw_tbl.nodename == "" then
		return nil
	end
	local server_id = clean_null(raw_tbl.server_id)
	local cluster_addr = clean_null(raw_tbl.cluster_addr)
	local gate_addr = clean_null(raw_tbl.gate_addr)
	local gm_addr = clean_null(raw_tbl.gm_addr)
	local open_time = clean_null(raw_tbl.open_time)
	local online = clean_null(raw_tbl.online)
	local updated_at = clean_null(raw_tbl.updated_at)
	return {
		nodename = raw_tbl.nodename,
		role = clean_null(raw_tbl.role) or "game",
		server_id = tonumber(server_id) or server_id,
		cluster_addr = type(cluster_addr) == "string" and cluster_addr ~= "" and cluster_addr or nil,
		gate_addr = type(gate_addr) == "string" and gate_addr or nil,
		gm_addr = type(gm_addr) == "string" and gm_addr ~= "" and gm_addr or nil,
		open_time = open_time,
		online = tonumber(online) or 0,
		updated_at = tonumber(updated_at) or math.floor(skynet.time()),
	}
end

local function sync_cluster_routes(changes)
	if not next(changes) then
		return
	end
	local reload_Patch = {}
	local has_patch = false
	for name, addr in pairs(changes) do
		if name ~= self_nodename and synced_cluster_addrs[name] ~= addr then
			-- 从未同步过的离线节点不用特意 reload false
			if addr ~= false or synced_cluster_addrs[name] ~= nil then
				synced_cluster_addrs[name] = addr
				reload_Patch[name] = addr
				has_patch = true
			end
		end
	end
	if has_patch then
		local ok, err = pcall(cluster.reload, reload_Patch)
		if not ok then
			LOG._warn("cluster.reload failed: %s", tostring(err))
		end
	end
end

local function apply_node_upsert(raw_tbl, source)
	local entry = normalize_entry(raw_tbl)
	if not entry then
		return
	end
	local name = entry.nodename
	local prev = live_nodes[name]
	live_nodes[name] = entry
	if not prev then
		LOG._info("sd node online (%s): %s role=%s server_id=%s gate=%s",
			source, name, tostring(entry.role), tostring(entry.server_id), tostring(entry.gate_addr))
	end
	if entry.cluster_addr then
		sync_cluster_routes({ [name] = entry.cluster_addr })
	end
end

local function apply_node_down(nodename, source)
	if type(nodename) ~= "string" or nodename == "" then
		return
	end
	if live_nodes[nodename] then
		live_nodes[nodename] = nil
		LOG._info("sd node offline (%s): %s", source, nodename)
	end
	sync_cluster_routes({ [nodename] = false })
end

-- 全量对账：SMEMBERS + MGET（按索引遍历，避免 Lua 稀疏数组 ipairs 中断）
local function reconcile_once()
	if is_closing then
		return false
	end
	local conn = ensure_pub_conn()
	if not conn then
		return false
	end
	local ok, members = pcall(conn.smembers, conn, NODES_SET_KEY)
	if not ok then
		reset_pub_conn(conn, members)
		return false
	end
	local snapshot = {}
	if type(members) == "table" and #members > 0 then
		local keys = {}
		for i = 1, #members do
			keys[i] = LIVE_KEY_PREFIX .. tostring(members[i])
		end
		local mget_ok, values = pcall(conn.mget, conn, keys)
		if not mget_ok then
			reset_pub_conn(conn, values)
			return false
		end
		for i = 1, #members do
			local raw = type(values) == "table" and values[i] or nil
			local decoded = safe_json_decode(raw)
			local entry = normalize_entry(decoded)
			if entry then
				snapshot[entry.nodename] = entry
			end
		end
	end

	local route_changes = {}
	for name, entry in pairs(snapshot) do
		if not live_nodes[name] then
			LOG._info("sd node online (reconcile): %s role=%s server_id=%s",
				name, tostring(entry.role), tostring(entry.server_id))
		end
		live_nodes[name] = entry
		if entry.cluster_addr then
			route_changes[name] = entry.cluster_addr
		end
	end
	for name in pairs(live_nodes) do
		if not snapshot[name] then
			live_nodes[name] = nil
			route_changes[name] = false
			LOG._warn("sd node expired/offline (reconcile): %s", name)
		end
	end
	sync_cluster_routes(route_changes)
	return true
end

-- ==================== Watch 实时订阅循环 ====================

local function handle_pubsub_message(raw_msg)
	local ev = safe_json_decode(raw_msg)
	if not ev or type(ev.node) ~= "string" then
		return
	end
	if ev.ev == "up" or ev.ev == "update" then
		if type(ev.data) == "table" then
			apply_node_upsert(ev.data, "pubsub")
		else
			reconcile_once()
		end
	elseif ev.ev == "down" then
		apply_node_down(ev.node, "pubsub")
	end
end

local function start_watch_loops()
	-- 1. Pub/Sub 实时监听协程
	skynet.fork(function()
		while not is_closing do
			local conf = get_redis_conf()
			local ok, w = pcall(redis.watch, conf)
			if not ok or not w then
				if watch_connected ~= false and not is_closing then
					watch_connected = false
					LOG._warn("global redis watch connect failed (%s:%s): %s", conf.host, tostring(conf.port),
						tostring(w))
				end
				skynet.sleep(RETRY_INTERVAL_CS)
			else
				sub_conn = w
				local sub_ok, sub_err = pcall(w.subscribe, w, EVENTS_CHANNEL)
				if not sub_ok then
					sub_conn = nil
					close_conn_quietly(w)
					if not is_closing then
						LOG._warn("global redis subscribe failed: %s", tostring(sub_err))
						skynet.sleep(RETRY_INTERVAL_CS)
					end
				else
					if watch_connected ~= true then
						watch_connected = true
						LOG._info("global redis watch subscribed: %s", EVENTS_CHANNEL)
					end
					-- 先完成订阅再拉一次全量快照，消除启动与闪断期间的事件空窗
					skynet.fork(reconcile_once)
					while not is_closing do
						local msg_ok, data = pcall(w.message, w)
						if not msg_ok then
							if not is_closing then
								watch_connected = false
								LOG._warn("global redis watch stream lost: %s", tostring(data))
							end
							break
						end
						handle_pubsub_message(data)
					end
					if sub_conn == w then
						sub_conn = nil
					end
					close_conn_quietly(w)
					if not is_closing then
						skynet.sleep(RETRY_INTERVAL_CS)
					end
				end
			end
		end
	end)

	-- 2. 低频全量对账兜底协程（处理 kill -9 自然 TTL 过期与断流补齐）
	skynet.fork(function()
		while not is_closing do
			skynet.sleep(RECONCILE_INTERVAL_CS)
			if is_closing then
				break
			end
			reconcile_once()
		end
	end)
end

-- ==================== Lease 租约上报与续期 ====================

local function query_local_online()
	if node_meta.role == "center" or not skynet.localname then
		return 0
	end
	local gated = skynet.localname(".gated")
	if not gated then
		return 0
	end
	local ok, cnt = pcall(skynet.call, gated, "lua", "online_count")
	return (ok and type(cnt) == "number") and cnt or 0
end

local function build_lease_payload()
	local open_time = node_meta.open_time
	if node_meta.role ~= "center" and GAME and GAME.get_open_time then
		local ok, t = pcall(GAME.get_open_time)
		if ok and t then
			open_time = t
		end
	end
	local payload = {
		nodename = node_meta.nodename,
		role = node_meta.role,
		server_id = node_meta.server_id,
		cluster_addr = node_meta.cluster_addr,
		gate_addr = node_meta.gate_addr,
		gm_addr = node_meta.gm_addr,
		open_time = open_time,
		online = query_local_online(),
		updated_at = math.floor(skynet.time()),
	}
	-- online 和 updated_at 随常规 XX 静默续期刷入 Redis，不纳入 sig 以免每次人数波动触发 PUBLISH 风暴
	local sig = table.concat({
		tostring(payload.nodename),
		tostring(payload.role),
		tostring(payload.server_id or ""),
		tostring(payload.cluster_addr or ""),
		tostring(payload.gate_addr or ""),
		tostring(payload.gm_addr or ""),
		tostring(payload.open_time or ""),
	}, "|")
	return payload, sig
end

local function do_heartbeat_once()
	if is_closing or not heartbeat_started then
		return
	end
	local conn = ensure_pub_conn()
	if not conn then
		return
	end
	local payload, sig = build_lease_payload()
	local live_key = LIVE_KEY_PREFIX .. payload.nodename
	local payload_json = assert(cjson.encode(payload))

	-- 已注册且元数据未变化时：优先用 XX 静默续期，不产生无效 PUBLISH 广播
	if registered_once and sig == last_published_sig then
		local ok, res = pcall(conn.set, conn, live_key, payload_json, "EX", LEASE_TTL_SEC, "XX")
		if not ok then
			reset_pub_conn(conn, res)
			return
		end
		if res == "OK" then
			live_nodes[payload.nodename] = normalize_entry(payload)
			return
		end
		-- 返回 nil 说明 Key 曾过期或 Redis 重启，自动退回完整注册并补发 "up"
		registered_once = false
	end

	local ev_type = registered_once and "update" or "up"
	local event_json = assert(cjson.encode({
		ev = ev_type,
		node = payload.nodename,
		data = payload,
	}))
	local ok, err = pcall(conn.pipeline, conn, {
		{ "SADD",    NODES_SET_KEY,  payload.nodename },
		{ "SET",     live_key,       payload_json,    "EX", LEASE_TTL_SEC },
		{ "PUBLISH", EVENTS_CHANNEL, event_json },
	})
	if not ok then
		reset_pub_conn(conn, err)
		return
	end
	registered_once = true
	last_published_sig = sig
	live_nodes[payload.nodename] = normalize_entry(payload)
	LOG._info("sd lease published (%s): %s ttl=%ds", ev_type, payload.nodename, LEASE_TTL_SEC)
end

-- ==================== 对外命令 ====================

function CMD.start_heartbeat(meta)
	assert(not is_closing, "cluster_common is closing")
	if heartbeat_started then
		return { ok = true, nodename = self_nodename }
	end
	meta = meta or {}
	local nodename = meta.nodename or ((skynet.getenv("nodename") or ROLE) .. tostring(skynet.getenv("host_id") or ""))
	assert(type(nodename) == "string" and nodename ~= "", "nodename missing")
	self_nodename = nodename
	local role = meta.role or ROLE
	node_meta = {
		nodename = nodename,
		role = role,
		server_id = tonumber(meta.server_id) or (role ~= "center" and tonumber(skynet.getenv("host_id")) or nil),
		cluster_addr = meta.cluster_addr or lookup_cluster_addr_from_file(nodename, meta.cluster_path),
		gate_addr = meta.gate_addr,
		gm_addr = meta.gm_addr or skynet.getenv("gm_addr"),
		open_time = meta.open_time or (role ~= "center" and skynet.getenv("open_time") or nil),
	}
	heartbeat_started = true
	skynet.fork(function()
		while not is_closing do
			do_heartbeat_once()
			if is_closing then
				break
			end
			skynet.sleep(HEARTBEAT_INTERVAL_CS)
		end
	end)
	return { ok = true, nodename = self_nodename }
end

-- 默认只返回非 center 业务服（供 .center / GM 查询游戏服列表）；传 true 返回包含 center 的全部在线节点
function CMD.get_nodes(include_center)
	local out = {}
	for name, entry in pairs(live_nodes) do
		if include_center or entry.role ~= "center" then
			out[name] = copy_node_info(entry)
		end
	end
	return out
end

function CMD.is_node_online(nodename)
	return live_nodes[nodename] ~= nil
end

function CMD.reconcile()
	local ok = reconcile_once()
	return { ok = ok, nodes = CMD.get_nodes(false) }
end

function CMD.is_connected()
	if heartbeat_started then
		return pub_connected == true and registered_once
	end
	return watch_connected == true or pub_connected == true
end

function CMD.hot_update(path_list)
	return hot_update(path_list)
end

function CMD.shutdown()
	if not is_closing then
		is_closing = true
		if heartbeat_started and self_nodename and pub_conn then
			local live_key = LIVE_KEY_PREFIX .. self_nodename
			local down_json = assert(cjson.encode({ ev = "down", node = self_nodename }))
			local conn = pub_conn
			call_with_timeout(SHUTDOWN_TIMEOUT_CS, function()
				conn:pipeline({
					{ "DEL",     live_key },
					{ "PUBLISH", EVENTS_CHANNEL, down_json },
				})
			end)
		end
		local s_conn, p_conn = sub_conn, pub_conn
		sub_conn, pub_conn = nil, nil
		close_conn_quietly(s_conn)
		close_conn_quietly(p_conn)
	end
	skynet.fork(skynet.exit)
end

skynet.start(function()
	local default_prefix = skynet.getenv("nodename")
	local default_host_id = skynet.getenv("host_id")
	if default_prefix and default_host_id then
		self_nodename = tostring(default_prefix) .. tostring(default_host_id)
	end
	skynet.dispatch("lua", function(session, _, cmd, ...)
		local f = CMD[cmd]
		if not f then
			skynet.error("cluster_common unknown cmd", cmd)
			return
		end
		if session ~= 0 then
			skynet.ret(skynet.pack(f(...)))
		else
			f(...)
		end
	end)
	skynet.register(LOCAL_NAME)
	start_watch_loops()
	LOG._debug("boot cluster_common (%s) redis service discovery success", ROLE)
end)
