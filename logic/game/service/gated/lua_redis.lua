local skynet = require "skynet"
local redis = require "skynet.db.redis"

-- 登录信息应该用redis的，而不是mongo, 因为登录是高并发的操作
redis_client = nil
global_redis_client = nil

local function build_redis_config(host, port, password, db)
	local config = {
		host = host,
		port = tonumber(port) or 6379,
	}
	if password and password ~= "" then
		config.auth = password
	end
	if db and tonumber(db) and tonumber(db) > 0 then
		config.db = tonumber(db)
	end
	return config
end

local function get_redis_client()
	if not redis_client then
		redis_client = redis.connect(build_redis_config(
			skynet.getenv("redis_host") or "127.0.0.1",
			skynet.getenv("redis_port") or 6379,
			skynet.getenv("redis_password"),
			skynet.getenv("redis_db")
		))
	end
	return redis_client
end

local function get_global_redis_client()
	if not global_redis_client then
		local host = skynet.getenv("global_redis_host") or skynet.getenv("redis_host") or "127.0.0.1"
		local port = skynet.getenv("global_redis_port") or skynet.getenv("redis_port") or 6379
		local password = skynet.getenv("global_redis_password")
		if not password or password == "" then
			password = skynet.getenv("redis_password")
		end
		local db = skynet.getenv("global_redis_db") or skynet.getenv("redis_db") or 0
		global_redis_client = redis.connect(build_redis_config(host, port, password, db))
	end
	return global_redis_client
end

function set_lock_login_nx(val)
	-- 这里要锁账号么？
	redis_client = get_redis_client()
	local lock_key = GAME.get_login_lock_key()
	local ok, err = redis_client:set(lock_key, val, "NX", "PX", CONST.LOCK_TIME)
	if not ok then
		skynet.error("set lock failed", err)
	end
end

function unlock_login_nx(val)
	redis_client = get_redis_client()
	local lock_key = GAME.get_login_lock_key()
	if redis_client:get(lock_key) == val then
		redis_client:del(lock_key)
	end
end

local function to_map(list)
	local map = {}
	if not list then
		return map
	end
	for i = 1, #list, 2 do
		map[list[i]] = list[i + 1]
	end
	return map
end

function hgetall(key)
	redis_client = get_redis_client()
	return to_map(redis_client:hgetall(key))
end

function hget(key, field)
	redis_client = get_redis_client()
	return redis_client:hget(key, field)
end

function hset(key, field, value)
	redis_client = get_redis_client()
	redis_client:hset(key, field, value)
end

function hsetnx(key, field, value)
	redis_client = get_redis_client()
	return redis_client:hsetnx(key, field, value)
end

-- 原子读取并删除一次性登录票据（优先 GETDEL，低版本 Redis 回退到 Lua 脚本原子执行）
local CONSUME_TICKET_SCRIPT = "local v = redis.call('GET', KEYS[1]); if v then redis.call('DEL', KEYS[1]); end; return v"
function consume_ticket(key)
	local client = get_global_redis_client()
	local ok, val = pcall(function()
		return client:getdel(key)
	end)
	if ok then
		return val
	end
	local ok2, val2 = pcall(function()
		return client:eval(CONSUME_TICKET_SCRIPT, 1, key)
	end)
	if ok2 then
		return val2
	end
	skynet.error("consume_ticket failed:", tostring(val), tostring(val2))
	return nil
end

function hmset(key, map, expire)
	redis_client = get_redis_client()
	local args = { key }
	for field, value in pairs(map) do
		args[#args + 1] = field
		args[#args + 1] = value
	end
	redis_client:hmset(args)
	if expire then
		redis_client:expire(key, expire)
	end
end

function system_start_up()
	get_redis_client()
	assert(redis_client, "redis connect failed")
end