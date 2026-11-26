local skynet = require "skynet"
local queue = require "skynet.queue"
require "skynet.manager"

-- 分片连接池 + 按 (collection, key) 路由队列：
-- * 同一文档的读写一定落入同一分片队列，严格保序（防旧整包覆盖新包、防重登读到未落盘旧档）
-- * 不同玩家/不同集合跨分片并发读写，不再被全局单连接串行阻塞
-- * 全表扫描 find_all 走独立读连接，避免拖慢在线玩家读档与后台刷盘

local POOL_SIZE = math.max(1, math.floor(tonumber(skynet.getenv("mongodb_pool_size")) or 4))
local SLOW_MS = math.max(1, math.floor(tonumber(skynet.getenv("mongodb_slow_ms")) or 50))

local shards = {}
local read_shard = nil
local CMD = {}

local metrics = {
	inflight = 0,
	ops = {},
}

local function get_op_stat(name)
	local st = metrics.ops[name]
	if not st then
		st = {count = 0, errors = 0, slow = 0, total_ms = 0, max_ms = 0, batch_ops = 0}
		metrics.ops[name] = st
	end
	return st
end

local function shard_index(col, key)
	if POOL_SIZE <= 1 then return 1 end
	local s = tostring(col or "") .. ":" .. tostring(key or "")
	local h = 2166136261
	for i = 1, #s do
		h = ((h ~ s:byte(i)) * 16777619) & 0xffffffff
	end
	return (h % POOL_SIZE) + 1
end

local function is_scalar_id(id)
	return id ~= nil and type(id) ~= "table"
end

local function run_on_shard(shard, fn, ...)
	return shard.cs(fn, shard.db, ...)
end

local function observe(name, col, batch_ops, fn)
	local st = get_op_stat(name)
	local t0 = skynet.now()
	metrics.inflight = metrics.inflight + 1
	local ok, ret = pcall(fn)
	metrics.inflight = metrics.inflight - 1
	local elapsed_ms = (skynet.now() - t0) * 10
	st.count = st.count + 1
	st.total_ms = st.total_ms + elapsed_ms
	if elapsed_ms > st.max_ms then st.max_ms = elapsed_ms end
	if batch_ops and batch_ops > 0 then st.batch_ops = st.batch_ops + batch_ops end
	if not ok then st.errors = st.errors + 1 end
	if elapsed_ms >= SLOW_MS then
		st.slow = st.slow + 1
		skynet.error(string.format("[mongo slow] op=%s col=%s ops=%d elapsed_ms=%d ok=%s",
			name, tostring(col or "*"), batch_ops or 1, elapsed_ms, tostring(ok)))
	end
	if not ok then error(ret, 0) end
	return ret
end

local function ensure_indexes()
	if not read_shard or not GAME or not GAME.get_data_base then return end
	local db_name = GAME.get_data_base()
	local specs = {
		{collection = "chat_history_col", keys = {["dat.updated_at"] = -1}, option = {background = true}},
	}
	for _, spec in ipairs(specs) do
		local ok, err = pcall(run_on_shard, read_shard, function(db)
			return db:create_index({database = db_name, collection = spec.collection, keys = spec.keys, option = spec.option})
		end)
		if not ok then
			skynet.error("ensure_index warning:", spec.collection, tostring(err))
		end
	end
end

function CMD.start()
	if #shards > 0 then return true end
	for i = 1, POOL_SIZE do
		shards[i] = {cs = queue(), db = MONGO_OBJ.cls_mongo_db:New()}
	end
	read_shard = {cs = queue(), db = MONGO_OBJ.cls_mongo_db:New()}
	ensure_indexes()
	return true
end

function CMD.shutdown()
	for i = 1, #shards do
		local s = shards[i]
		s.cs(function()
			s.db:disconnect()
		end)
	end
	if read_shard then
		read_shard.cs(function()
			read_shard.db:disconnect()
		end)
	end
	shards = {}
	read_shard = nil
	skynet.fork(skynet.exit)
	return true
end

function CMD.insert(args)
	local id = args and args.doc and args.doc._id
	local target = is_scalar_id(id) and shards[shard_index(args.collection, id)] or shards[1]
	return observe("insert", args and args.collection, 1, function()
		return run_on_shard(target, function(db) return db:insert(args) end)
	end)
end

function CMD.insert_batch(args)
	local count = args and args.docs and #args.docs or 0
	return observe("insert_batch", args and args.collection, count, function()
		return run_on_shard(shards[1], function(db) return db:insert_batch(args) end)
	end)
end

function CMD.delete(args)
	local id = args and args.selector and args.selector._id
	local target = is_scalar_id(id) and shards[shard_index(args.collection, id)] or shards[1]
	return observe("delete", args and args.collection, 1, function()
		return run_on_shard(target, function(db) return db:delete(args) end)
	end)
end

function CMD.find_one(args)
	local id = args and args.query and args.query._id
	local target = is_scalar_id(id) and shards[shard_index(args.collection, id)] or read_shard
	return observe("find_one", args and args.collection, 1, function()
		return run_on_shard(target, function(db) return db:find_one(args) end)
	end)
end

function CMD.find_all(args)
	return observe("find_all", args and args.collection, 1, function()
		return run_on_shard(read_shard, function(db) return db:find_all(args) end)
	end)
end

function CMD.update(args)
	local id = args and args.selector and args.selector._id
	local target = is_scalar_id(id) and shards[shard_index(args.collection, id)] or shards[1]
	return observe("update", args and args.collection, 1, function()
		return run_on_shard(target, function(db) return db:update(args) end)
	end)
end

function CMD.save_data(all_cmd_tbl)
	local db_name = GAME.get_data_base()
	local buckets, bucket_ids = {}, {}
	local total_ops = 0
	local single_col, col_count = nil, 0
	for col, commands in pairs(all_cmd_tbl or {}) do
		col_count = col_count + 1
		single_col = col
		for _, cmd in ipairs(commands) do
			total_ops = total_ops + 1
			local idx = shard_index(col, cmd.key)
			local b = buckets[idx]
			if not b then
				b = {}
				buckets[idx] = b
				bucket_ids[#bucket_ids + 1] = idx
			end
			local list = b[col]
			if not list then
				list = {}
				b[col] = list
			end
			list[#list + 1] = cmd
		end
	end
	if total_ops == 0 then return true end
	local col_label = col_count == 1 and single_col or ("multi:" .. col_count)
	return observe("save_data", col_label, total_ops, function()
		if #bucket_ids == 1 then
			local idx = bucket_ids[1]
			return run_on_shard(shards[idx], function(db)
				return db:save_data(db_name, buckets[idx])
			end)
		end
		local remaining = #bucket_ids
		local waiter = coroutine.running()
		local first_err = nil
		for _, idx in ipairs(bucket_ids) do
			local b = buckets[idx]
			skynet.fork(function()
				local ok, err = pcall(run_on_shard, shards[idx], function(db)
					return db:save_data(db_name, b)
				end)
				if not ok and not first_err then
					first_err = err
				end
				remaining = remaining - 1
				if remaining == 0 then
					skynet.wakeup(waiter)
				end
			end)
		end
		if remaining > 0 then
			skynet.wait(waiter)
		end
		if first_err then error(first_err, 0) end
		return true
	end)
end

function CMD.chat_append(args)
	local target = shards[shard_index(args and args.collection, "sequence")]
	return observe("chat_append", args and args.collection, 1, function()
		return run_on_shard(target, function(db) return db:chat_append(args) end)
	end)
end

function CMD.create_index(args)
	return observe("create_index", args and args.collection, 1, function()
		return run_on_shard(read_shard, function(db) return db:create_index(args) end)
	end)
end

function CMD.stats()
	local ops_copy = {}
	for k, st in pairs(metrics.ops) do
		ops_copy[k] = {
			count = st.count,
			errors = st.errors,
			slow = st.slow,
			total_ms = st.total_ms,
			max_ms = st.max_ms,
			avg_ms = st.count > 0 and (st.total_ms / st.count) or 0,
			batch_ops = st.batch_ops,
		}
	end
	return {
		pool_size = POOL_SIZE,
		slow_ms = SLOW_MS,
		inflight = metrics.inflight,
		ops = ops_copy,
	}
end

skynet.start(function()
	dofile "../logic/game/service/main_mongodb/preload.lua"
	skynet.dispatch("lua", function(session, _, cmd, ...)
		local f = CMD[cmd]
		if not f then
			error(string.format("Unknown command %s", tostring(cmd)))
		end
		local ret = f(...)
		if session ~= 0 then
			skynet.ret(skynet.pack(ret))
		end
	end)
	skynet.register ".mongodb"
end)
