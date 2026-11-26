local cjson = require "cjson.safe"

local T = {}

-- 共享内存假 Redis：支持 SADD / SMEMBERS / SET(EX,XX) / MGET(含稀疏 nil) / DEL / PUBLISH / SUBSCRIBE / pipeline
local function new_fake_redis_bus()
	local bus = {
		available = true,
		now_sec = 1700000000,
		sets = {},
		strings = {}, -- [key] = { val = str, expire_at = num }
		subscribers = {}, -- [watcher] = { [channel] = true, queue = {}, waiting_co = nil, scheduler_wake = fn }
		publish_count = 0,
		set_xx_count = 0,
	}

	local function is_alive(key)
		local entry = bus.strings[key]
		if not entry then
			return false
		end
		if entry.expire_at and bus.now_sec >= entry.expire_at then
			bus.strings[key] = nil
			return false
		end
		return true
	end

	local function push_event(channel, payload)
		bus.publish_count = bus.publish_count + 1
		for w, sub in pairs(bus.subscribers) do
			if not w.closed and sub.channels[channel] then
				sub.queue[#sub.queue + 1] = {data = tostring(payload), channel = channel}
				if sub.waiting_co then
					local co = sub.waiting_co
					sub.waiting_co = nil
					sub.wake(co)
				end
			end
		end
	end

	local function exec_cmd(cmd, args)
		assert(bus.available, "redis connection refused")
		cmd = string.upper(cmd)
		if cmd == "SADD" then
			local key, member = args[1], tostring(args[2])
			bus.sets[key] = bus.sets[key] or {}
			local added = bus.sets[key][member] and 0 or 1
			bus.sets[key][member] = true
			return added
		elseif cmd == "SMEMBERS" then
			local out = {}
			for member in pairs(bus.sets[args[1]] or {}) do
				out[#out + 1] = member
			end
			table.sort(out)
			return out
		elseif cmd == "SET" then
			local key, val = args[1], tostring(args[2])
			local ttl, only_xx = nil, false
			local i = 3
			while i <= #args do
				local opt = string.upper(tostring(args[i]))
				if opt == "EX" then
					ttl = tonumber(args[i + 1])
					i = i + 2
				elseif opt == "XX" then
					only_xx = true
					bus.set_xx_count = bus.set_xx_count + 1
					i = i + 1
				else
					i = i + 1
				end
			end
			if only_xx and not is_alive(key) then
				return nil
			end
			bus.strings[key] = {
				val = val,
				expire_at = ttl and (bus.now_sec + ttl) or nil,
			}
			return "OK"
		elseif cmd == "MGET" then
			local keys = type(args[1]) == "table" and args[1] or args
			local out = {}
			-- 与真实 skynet/db/redis.lua 一致：过期项赋 nil（产生稀疏数组）
			for i = 1, #keys do
				local k = keys[i]
				if is_alive(k) then
					out[i] = bus.strings[k].val
				else
					out[i] = nil
				end
			end
			return out
		elseif cmd == "DEL" then
			local key = args[1]
			local existed = is_alive(key) and 1 or 0
			bus.strings[key] = nil
			return existed
		elseif cmd == "PUBLISH" then
			push_event(args[1], args[2])
			return 1
		end
		error("unsupported fake redis cmd: " .. tostring(cmd))
	end

	function bus.make_driver(scheduler)
		local driver = {}
		function driver.connect(_conf)
			assert(bus.available, "redis connect refused")
			local conn = {closed = false}
			function conn:disconnect()
				self.closed = true
			end
			function conn:pipeline(ops)
				assert(not self.closed and bus.available, "redis socket closed")
				local last
				for _, op in ipairs(ops) do
					local args = {}
					for i = 2, #op do args[#args + 1] = op[i] end
					last = exec_cmd(op[1], args)
				end
				return last
			end
			setmetatable(conn, {
				__index = function(_, k)
					return function(self, ...)
						assert(not self.closed and bus.available, "redis socket closed")
						return exec_cmd(k, {...})
					end
				end,
			})
			return conn
		end

		function driver.watch(_conf)
			assert(bus.available, "redis watch connect refused")
			local w = {closed = false}
			local state = {
				channels = {},
				queue = {},
				waiting_co = nil,
				wake = scheduler.wakeup,
			}
			bus.subscribers[w] = state
			function w:subscribe(ch)
				assert(not self.closed and bus.available, "watch socket closed")
				state.channels[ch] = true
			end
			function w:message()
				while true do
					if self.closed or not bus.available then
						error("watch socket closed")
					end
					if #state.queue > 0 then
						local item = table.remove(state.queue, 1)
						return item.data, item.channel
					end
					state.waiting_co = coroutine.running()
					scheduler.wait(state.waiting_co)
				end
			end
			function w:disconnect()
				self.closed = true
				bus.subscribers[w] = nil
				if state.waiting_co then
					local co = state.waiting_co
					state.waiting_co = nil
					scheduler.wakeup(co)
				end
			end
			return w
		end
		return driver
	end

	function bus.drop_all_watchers()
		for w, state in pairs(bus.subscribers) do
			if state.waiting_co then
				local co = state.waiting_co
				state.waiting_co = nil
				state.wake(co)
			end
		end
	end

	return bus
end

-- 多节点协程调度台（同一虚拟时钟驱动 center + 多个 game 实例）
local function new_cluster_sim(bus)
	local sim = {
		now_cs = 1000,
		timers = {},
		ready_queue = {},
		waiting = {},
	}

	function sim.flush_ready()
		while #sim.ready_queue > 0 do
			local item = table.remove(sim.ready_queue, 1)
			if coroutine.status(item.co) == "suspended" then
				local ok, err = coroutine.resume(item.co, table.unpack(item.args, 1, item.args.n))
				if not ok then
					error(err, 0)
				end
			end
		end
	end

	function sim.wait(co)
		local target = co or coroutine.running()
		sim.waiting[target] = true
		coroutine.yield()
	end

	function sim.wakeup(co)
		if sim.waiting[co] then
			sim.waiting[co] = nil
			sim.ready_queue[#sim.ready_queue + 1] = {co = co, args = table.pack()}
		end
	end

	function sim.advance(delta_cs)
		local target_cs = sim.now_cs + delta_cs
		while true do
			local next_idx = nil
			for i, t in ipairs(sim.timers) do
				if t.at <= target_cs and (not next_idx or t.at < sim.timers[next_idx].at) then
					next_idx = i
				end
			end
			if not next_idx then
				break
			end
			local item = table.remove(sim.timers, next_idx)
			local step_cs = item.at - sim.now_cs
			sim.now_cs = item.at
			bus.now_sec = bus.now_sec + (step_cs / 100)
			local co = coroutine.create(item.fn)
			sim.ready_queue[#sim.ready_queue + 1] = {co = co, args = table.pack()}
			sim.flush_ready()
		end
		local rem_cs = target_cs - sim.now_cs
		sim.now_cs = target_cs
		bus.now_sec = bus.now_sec + (rem_cs / 100)
		sim.flush_ready()
	end

	function sim.spawn_node(role, env_overrides)
		local logs = {}
		local reloads = {}
		local exits = 0
		local dispatch = nil
		local response = nil
		local redis_driver = bus.make_driver(sim)

		local skynet
		skynet = {
			getenv = function(name)
				if env_overrides and env_overrides[name] ~= nil then
					return env_overrides[name]
				end
				if name == "cluster_heartbeat_cs" then return "500" end
				if name == "cluster_reconcile_cs" then return "1000" end
				if name == "cluster_retry_cs" then return "200" end
				if name == "cluster_ttl_sec" then return "15" end
				if name == "nodename" then return role end
				if name == "host_id" then return role == "center" and "0" or "120" end
				if name == "open_time" then return "2026-10-01 00:00:00" end
				return nil
			end,
			now = function() return sim.now_cs end,
			time = function() return math.floor(bus.now_sec) end,
			start = function(fn)
				local co = coroutine.create(fn)
				sim.ready_queue[#sim.ready_queue + 1] = {co = co, args = table.pack()}
				sim.flush_ready()
			end,
			dispatch = function(_, fn) dispatch = fn end,
			register = function() end,
			self = function() return 1 end,
			pack = function(...) return {...} end,
			ret = function(r) response = r end,
			error = function(...) end,
			fork = function(fn, ...)
				local co = coroutine.create(fn)
				sim.ready_queue[#sim.ready_queue + 1] = {co = co, args = table.pack(...)}
			end,
			timeout = function(cs, fn)
				sim.timers[#sim.timers + 1] = {at = sim.now_cs + cs, fn = fn}
			end,
			wait = sim.wait,
			wakeup = sim.wakeup,
			sleep = function(cs)
				local co = coroutine.running()
				skynet.timeout(cs, function() sim.wakeup(co) end)
				sim.wait(co)
			end,
			exit = function() exits = exits + 1 end,
		}

		local cluster = {
			reload = function(patch)
				reloads[#reloads + 1] = patch
			end,
		}

		local env = setmetatable({
			require = function(name)
				if name == "skynet" then return skynet end
				if name == "skynet.manager" then return {} end
				if name == "skynet.queue" then return function() return function(fn, ...) return fn(...) end end end
				if name == "skynet.cluster" then return cluster end
				if name == "skynet.db.redis" then return redis_driver end
				if name == "cjson.safe" then return cjson end
				return require(name)
			end,
			LOG = {
				_debug = function(...) logs[#logs + 1] = {level = "debug", args = {...}} end,
				_info = function(...) logs[#logs + 1] = {level = "info", args = {...}} end,
				_warn = function(...) logs[#logs + 1] = {level = "warn", args = {...}} end,
				_error = function(...) logs[#logs + 1] = {level = "error", args = {...}} end,
			},
			hot_update = function(paths) return {ok = true, updated = paths} end,
		}, {__index = _G})

		local chunk = assert(loadfile("logic/common/service/cluster_common/cluster_common.lua", "t", env))
		chunk(role)

		local function cmd(name, ...)
			response = nil
			local args = table.pack(...)
			local co = coroutine.create(function()
				dispatch(1, 0, name, table.unpack(args, 1, args.n))
			end)
			sim.ready_queue[#sim.ready_queue + 1] = {co = co, args = table.pack()}
			sim.flush_ready()
			return response and table.unpack(response)
		end

		return {
			cmd = cmd,
			logs = logs,
			reloads = reloads,
			exits = function() return exits end,
		}
	end

	return sim
end

function T.pubsub_realtime_discovery_silent_xx_renewal_and_graceful_shutdown()
	local bus = new_fake_redis_bus()
	local sim = new_cluster_sim(bus)

	local center = sim.spawn_node("center", {host_id = "0"})
	center.cmd("start_heartbeat", {
		nodename = "center0",
		role = "center",
		cluster_addr = "127.0.0.1:2527",
	})

	local game1 = sim.spawn_node("game", {host_id = "120"})
	local game2 = sim.spawn_node("game", {host_id = "121"})

	game1.cmd("start_heartbeat", {
		nodename = "game120",
		role = "game",
		server_id = 120,
		cluster_addr = "127.0.0.1:2528",
		gate_addr = "127.0.0.1:33022",
	})
	game2.cmd("start_heartbeat", {
		nodename = "game121",
		role = "game",
		server_id = 121,
		cluster_addr = "127.0.0.1:2529",
		gate_addr = "127.0.0.1:33025",
	})

	-- 不推进时间（0ms），center 已通过 Pub/Sub 实时收到 game120 和 game121，且 get_nodes 默认过滤掉 center0
	local nodes = center.cmd("get_nodes")
	assert(nodes.center0 == nil, "default get_nodes must exclude center node")
	assert(nodes.game120 and nodes.game120.server_id == 120 and nodes.game120.gate_addr == "127.0.0.1:33022")
	assert(nodes.game121 and nodes.game121.server_id == 121 and nodes.game121.cluster_addr == "127.0.0.1:2529")
	assert(center.cmd("get_nodes", true).center0 ~= nil)

	-- 验证动态 cluster.reload：game1 自动收到了 center0 和 game121 的路由，但不会 reload 自己
	local reloaded_on_g1 = {}
	for _, patch in ipairs(game1.reloads) do
		for k, v in pairs(patch) do reloaded_on_g1[k] = v end
	end
	assert(reloaded_on_g1.center0 == "127.0.0.1:2527")
	assert(reloaded_on_g1.game121 == "127.0.0.1:2529")
	assert(reloaded_on_g1.game120 == nil)

	-- 推进 10s（2 轮心跳）：全部走 SET ... XX 静默续期，不额外产生 PUBLISH 广播风暴
	local pub_before = bus.publish_count
	local xx_before = bus.set_xx_count
	sim.advance(1000)
	assert(bus.set_xx_count > xx_before, "renewals must use SET XX")
	assert(bus.publish_count == pub_before, "normal renewals must not spam PUBLISH")
	assert(center.cmd("is_node_online", "game120") == true)

	-- game120 优雅关服：立即 DEL + PUBLISH down，无需等 TTL 过期，同时测试稀疏 MGET（game120=nil, game121=alive）
	game1.cmd("shutdown")
	assert(center.cmd("is_node_online", "game120") == false)
	assert(center.cmd("is_node_online", "game121") == true)

	-- 再跑一轮全量 reconcile，确认第一个元素 nil 不会截断后面的 game121
	local rec = center.cmd("reconcile")
	assert(rec.ok and rec.nodes.game120 == nil and rec.nodes.game121 ~= nil)

	game2.cmd("shutdown")
	center.cmd("shutdown")
	assert(game1.exits() == 1 and game2.exits() == 1 and center.exits() == 1)
end

function T.crash_ttl_expiry_reconcile_and_redis_outage_self_healing()
	local bus = new_fake_redis_bus()
	bus.available = false -- 启动时全局 Redis 不可用，验证不阻塞启动
	local sim = new_cluster_sim(bus)

	local center = sim.spawn_node("center", {host_id = "0"})
	local game1 = sim.spawn_node("game", {host_id = "120"})
	game1.cmd("start_heartbeat", {
		nodename = "game120",
		role = "game",
		server_id = 120,
		cluster_addr = "127.0.0.1:2528",
		gate_addr = "127.0.0.1:33022",
	})
	assert(game1.cmd("is_connected") == false)

	-- Redis 恢复上线：自动重连订阅并注册上线
	bus.available = true
	sim.advance(600)
	assert(game1.cmd("is_connected") == true)
	assert(center.cmd("is_node_online", "game120") == true)

	-- 模拟 Redis 重启清空内存：game120 下次心跳 XX 返回 nil 后自动重走完整注册并补发 "up"
	bus.strings = {}
	bus.sets = {}
	sim.advance(500)
	assert(center.cmd("is_node_online", "game120") == true)

	-- 模拟某个外部节点 game999 被 kill -9（写入过租约但不再续期、也没发 down）
	bus.sets["sd:nodes"]["game999"] = true
	bus.strings["sd:live:game999"] = {
		val = cjson.encode({nodename = "game999", role = "game", server_id = 999}),
		expire_at = bus.now_sec + 6,
	}
	center.cmd("reconcile")
	assert(center.cmd("is_node_online", "game999") == true)

	-- 推进 10s：game999 租约过期，center 定时对账自动剔除，而持续续期的 game120 保持在线
	sim.advance(1000)
	assert(center.cmd("is_node_online", "game999") == false)
	assert(center.cmd("is_node_online", "game120") == true)

	-- 关闭期间 Redis 断网，shutdown 也能安全退出不卡死
	bus.available = false
	bus.drop_all_watchers()
	game1.cmd("shutdown")
	center.cmd("shutdown")
	assert(game1.exits() == 1 and center.exits() == 1)
end

return T
