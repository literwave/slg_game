-- 单元测试：验证 .mongodb 分片连接池并发路由、读写分离、慢查询统计、安全关服，以及登录单次读档
local T = {}

local function setup_main_mongodb(opts)
	opts = opts or {}
	local now_ticks = 0
	local logs = {}
	local created_dbs = {}
	local dispatch_fn = nil
	local exited = false

	local skynet = {
		getenv = function(name)
			if name == "mongodb_pool_size" then return tostring(opts.pool_size or 4) end
			if name == "mongodb_slow_ms" then return tostring(opts.slow_ms or 50) end
			return nil
		end,
		now = function() return now_ticks end,
		error = function(...)
			local parts = {}
			for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
			logs[#logs + 1] = table.concat(parts, " ")
		end,
		start = function(fn) fn() end,
		dispatch = function(_, fn) dispatch_fn = fn end,
		register = function() end,
		pack = function(...) return {...} end,
		ret = function() end,
		fork = function(fn) fn() end,
		wait = function() end,
		wakeup = function() end,
		exit = function() exited = true end,
	}

	local function fake_queue()
		return function(fn, ...)
			return fn(...)
		end
	end

	local fake_mongo_obj = {
		cls_mongo_db = {
			New = function()
				local id = #created_dbs + 1
				local inst = {id = id, calls = {}, disconnected = false}
				function inst:find_one(args)
					if opts.on_op then opts.on_op(id, "find_one", args, function(dt) now_ticks = now_ticks + dt end) end
					self.calls[#self.calls + 1] = {op = "find_one", args = args}
					return {_id = args.query and args.query._id, dat = {from_db = id}}
				end
				function inst:find_all(args)
					if opts.on_op then opts.on_op(id, "find_all", args, function(dt) now_ticks = now_ticks + dt end) end
					self.calls[#self.calls + 1] = {op = "find_all", args = args}
					return {}
				end
				function inst:save_data(database, tbl)
					if opts.on_op then opts.on_op(id, "save_data", tbl, function(dt) now_ticks = now_ticks + dt end) end
					self.calls[#self.calls + 1] = {op = "save_data", database = database, tbl = tbl}
					return true
				end
				function inst:create_index(args)
					self.calls[#self.calls + 1] = {op = "create_index", args = args}
					return true
				end
				function inst:disconnect()
					self.disconnected = true
				end
				created_dbs[id] = inst
				return inst
			end,
		},
	}

	local response = nil
	skynet.ret = function(r) response = r end
	local env = setmetatable({
		require = function(name)
			if name == "skynet" then return skynet end
			if name == "skynet.queue" then return fake_queue end
			if name == "skynet.manager" then return {} end
			return require(name)
		end,
		dofile = function() end,
		MONGO_OBJ = fake_mongo_obj,
		GAME = {get_data_base = function() return "slg_test" end},
	}, {__index = _G})

	assert(loadfile("logic/game/service/main_mongodb/main_mongodb.lua", "t", env))()
	local function call_cmd(cmd, ...)
		response = nil
		dispatch_fn(1, 0, cmd, ...)
		return response and table.unpack(response)
	end
	return call_cmd, created_dbs, logs, function() return exited end
end

function T.sharded_pool_routes_same_doc_together_and_isolates_find_all()
	local call_cmd, dbs, logs, is_exited = setup_main_mongodb({
		pool_size = 4,
		slow_ms = 50,
		on_op = function(_, op, _, advance)
			if op == "find_all" then advance(6) end -- 60ms -> slow
		end,
	})
	assert(call_cmd("start") == true)
	assert(#dbs == 5, "expected 4 shard connections + 1 dedicated read connection")

	-- 同一文档 (user_info_col, 1001) 的写和读必须落在同一个分片连接上
	assert(call_cmd("save_data", {
		user_info_col = {
			{key = 1001, op_type = "$set", field_str = "dat", value = {hp = 1}},
			{key = 1002, op_type = "$set", field_str = "dat", value = {hp = 2}},
			{key = 1003, op_type = "$set", field_str = "dat", value = {hp = 3}},
			{key = 1004, op_type = "$set", field_str = "dat", value = {hp = 4}},
			{key = 1005, op_type = "$set", field_str = "dat", value = {hp = 5}},
		},
	}) == true)

	local r1 = call_cmd("find_one", {database = "slg_test", collection = "user_info_col", query = {_id = 1001}})
	local write_shard_for_1001 = nil
	local active_write_shards = 0
	for i = 1, 4 do
		local wrote = false
		for _, c in ipairs(dbs[i].calls) do
			if c.op == "save_data" then
				wrote = true
				for _, cmd in ipairs(c.tbl.user_info_col or {}) do
					if cmd.key == 1001 then write_shard_for_1001 = i end
				end
			end
		end
		if wrote then active_write_shards = active_write_shards + 1 end
	end
	assert(write_shard_for_1001 == r1.dat.from_db, "find_one must route to same shard as save_data for same doc")
	assert(active_write_shards >= 2, "multi-doc save_data should fan out across multiple shards")

	-- find_all 走独立读连接（第 5 号），并触发慢操作告警日志
	call_cmd("find_all", {database = "slg_test", collection = "land_col"})
	local read_db_saw_find_all = false
	for _, c in ipairs(dbs[5].calls) do
		if c.op == "find_all" then read_db_saw_find_all = true end
	end
	assert(read_db_saw_find_all, "find_all must use dedicated read connection")
	assert(#logs == 1 and logs[1]:find("mongo slow", 1, true), "slow find_all should emit slow log")

	local st = call_cmd("stats")
	assert(st.pool_size == 4 and st.ops.save_data.batch_ops == 5 and st.ops.find_all.slow == 1)

	-- 安全关服断开所有分片连接
	assert(call_cmd("shutdown") == true and is_exited())
	for i = 1, 5 do
		assert(dbs[i].disconnected == true, "all pool connections must disconnect on shutdown")
	end
end

function T.existing_user_login_only_reads_user_info_once()
	local load_count = 0
	local bound_persisted = nil
	local env = setmetatable({
		require = function(name)
			if name == "skynet" then return {localname = function() return nil end} end
			return require(name)
		end,
		table = setmetatable({
			is_empty = function(t) return next(t) == nil end,
		}, {__index = table}),
		MONGO_SLAVE = {
			COL = {USER_INFO = "user_info_col"},
			common_load_single = function()
				load_count = load_count + 1
				return {_user_id = 42, _name = "hero"}
			end,
		},
		USER_BASE = {
			cls_user = {
				New = function(_, save_tbl, persisted)
					bound_persisted = persisted
					return {_data = save_tbl}
				end,
			},
		},
	}, {__index = _G})
	assert(loadfile("logic/game/service/agent/module/user/mgr.lua", "t", env))()
	assert(env.is_new_user(42) == false)
	local u = env.try_init_user(42)
	assert(u._data._name == "hero")
	assert(load_count == 1, "is_new_user + try_init_user must only read MongoDB once, got " .. tostring(load_count))
	assert(bound_persisted == true, "loaded existing user must be bound with persisted=true")
end

return T
