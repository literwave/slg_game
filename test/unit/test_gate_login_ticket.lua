-- 单元测试：验证 gate_worker 对独立登录服一次性票据（login:ticket:*）的原子消费、防串服、防重放与角色 ID 分配
local cjson = require "cjson.safe"

local function run_test()
	local env = {
		protocol = "ws",
		host_id = "120",
		login_ticket_prefix = "login:ticket",
	}

	local tickets = {}
	local uid_map = {}
	local legacy_tokens = {}
	local next_sid = 1000120001
	local closed_fds = {}
	local written_packets = {}
	local login_calls = {}
	local captured_handle = nil

	local mock_skynet = {
		PTYPE_CLIENT = 10,
		getenv = function(k) return env[k] end,
		register_protocol = function() end,
		dispatch = function() end,
		start = function(fn) fn() end,
		self = function() return 999 end,
		error = function() end,
		fork = function(fn) fn() end,
		exit = function() end,
		send = function() end,
		call = function(target, _, cmd, ...)
			if target == ".game_sid" and cmd == "fetch_user_id" then
				local id = next_sid
				next_sid = next_sid + 1
				return id
			end
			if cmd == "login" then
				table.insert(login_calls, { ... })
				return true
			end
		end,
	}

	local mock_ws = {
		accept = function(_, handle) captured_handle = handle end,
		close = function(fd) closed_fds[fd] = true end,
		write = function(fd, data) written_packets[fd] = data end,
	}

	local mock_pb = {
		decode = function(name, body)
			assert(name == "Login.c2s_verify_login")
			return cjson.decode(body)
		end,
		encode = function(name, msg)
			assert(name == "Login.s2c_user_login_ok")
			return cjson.encode(msg)
		end,
	}

	local orig_preload = {
		skynet = package.loaded["skynet"],
		socket = package.loaded["skynet.socket"],
		socketdriver = package.loaded["skynet.socketdriver"],
		websocket = package.loaded["http.websocket"],
		protobuf = package.loaded["protobuf"],
	}
	local orig_dofile = _G.dofile
	local orig_LREDIS = _G.LREDIS
	local orig_PACK = _G.PACK_NAME_TO_ID
	local orig_LOG = _G.LOG

	package.loaded["skynet"] = mock_skynet
	package.loaded["skynet.socket"] = {}
	package.loaded["skynet.socketdriver"] = { nodelay = function() end }
	package.loaded["http.websocket"] = mock_ws
	package.loaded["protobuf"] = mock_pb
	_G.dofile = function() end
	_G.PACK_NAME_TO_ID = { ["Login.s2c_user_login_ok"] = 1005 }
	_G.LOG = { _debug = function() end }
	_G.LREDIS = {
		consume_ticket = function(key)
			local v = tickets[key]
			tickets[key] = nil
			return v
		end,
		hget = function(key, field)
			return uid_map[key] and uid_map[key][field] or nil
		end,
		hsetnx = function(key, field, value)
			uid_map[key] = uid_map[key] or {}
			if uid_map[key][field] ~= nil then
				return 0
			end
			uid_map[key][field] = value
			return 1
		end,
		hgetall = function(key)
			return legacy_tokens[key] or {}
		end,
	}

	local cmd_dispatch = nil
	mock_skynet.dispatch = function(_, fn) cmd_dispatch = fn end
	mock_skynet.ret = function() end
	mock_skynet.pack = function(...) return ... end

	local chunk = assert(loadfile("logic/game/service/gate_worker/gate_worker.lua"))
	chunk()
	-- 初始化 agent_list 并触发 websocket.accept 捕获 handle
	cmd_dispatch(0, 0, "init", { 777 })
	cmd_dispatch(0, 0, "accept", 1, "127.0.0.1:50001")
	assert(captured_handle, "expected websocket handle")

	local function pack_verify(tbl)
		return string.pack(">I4", 1) .. cjson.encode(tbl)
	end

	-- 1. 正常一次性票据（新账号，user_id=0 -> 自动调用 .game_sid 分配并绑定）
	tickets["login:ticket:tk-1"] = cjson.encode({
		account_id = "acc-1",
		account = "alice",
		server_id = 120,
		user_id = 0,
	})
	captured_handle.message(1, pack_verify({ token = "tk-1", userId = 0, passwd = "" }))
	assert(not closed_fds[1], "valid ticket should not close fd")
	assert(written_packets[1], "should write s2c_user_login_ok")
	assert(#login_calls == 1, "should invoke agent login")
	assert(login_calls[1][3] == 1000120001, "expected allocated user_id 1000120001")
	assert(login_calls[1][5] == "alice" and login_calls[1][6] == 120)

	-- 2. 同一票据重放必须被拒绝
	captured_handle.message(2, pack_verify({ token = "tk-1", userId = 0, passwd = "" }))
	assert(closed_fds[2] == true, "replayed ticket must be rejected")

	-- 3. 同一账号再次用新票据登录，应复用已绑定的 user_id（不重复分配）
	tickets["login:ticket:tk-2"] = cjson.encode({
		account_id = "acc-1",
		account = "alice",
		server_id = 120,
		user_id = 0,
	})
	captured_handle.message(3, pack_verify({ token = "tk-2", userId = 0, passwd = "" }))
	assert(not closed_fds[3], "second login with new ticket should succeed")
	assert(login_calls[2][3] == 1000120001, "must reuse bound user_id for same account")

	-- 4. 串服票据（server_id=121 != host_id=120）必须被拒绝
	tickets["login:ticket:tk-wrong-srv"] = cjson.encode({
		account_id = "acc-2",
		account = "bob",
		server_id = 121,
		user_id = 0,
	})
	captured_handle.message(4, pack_verify({ token = "tk-wrong-srv", userId = 0, passwd = "" }))
	assert(closed_fds[4] == true, "cross-server ticket must be rejected")

	-- 5. 不再兼容旧版 logind 的哈希 token：即使 Redis 里有也必须拒绝
	legacy_tokens["legacy-tok"] = { userId = "8888", serverId = "120", passwd = "pw", account = "olduser" }
	captured_handle.message(5, pack_verify({ token = "legacy-tok", userId = 8888, passwd = "pw" }))
	assert(closed_fds[5] == true, "legacy hash token must be rejected")
	assert(#login_calls == 2, "legacy token must not reach agent login")

	-- 恢复全局环境
	for k, v in pairs(orig_preload) do package.loaded[k] = v end
	_G.dofile = orig_dofile
	_G.LREDIS = orig_LREDIS
	_G.PACK_NAME_TO_ID = orig_PACK
	_G.LOG = orig_LOG
end

return {
	["gate_worker atomic login ticket verification"] = run_test,
}
