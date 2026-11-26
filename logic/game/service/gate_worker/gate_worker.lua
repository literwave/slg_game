local skynet = require "skynet"
local socket = require "skynet.socket"
local socketdriver = require "skynet.socketdriver"
local websocket = require "http.websocket"
local protobuf = require "protobuf"
local cjson = require "cjson.safe"
local PROTOCOL = skynet.getenv("protocol")
local HOST_ID = tonumber(skynet.getenv("host_id")) or 0
local TICKET_PREFIX = (skynet.getenv("login_ticket_prefix") or "login:ticket"):gsub(":+$", "")

-- 由 .gated 创建；.gated 只 accept，连接的读写、登录校验、转发都在这里
-- 玩家固定落到 user_id % agent 数 的 agent，换网关重连也是同一个 agent，不会双开

local CMD = {}

CONNECTION = {
	-- [fd] = {agent = *, userId = *}
}

local fd_to_addr = {}
local agent_list = {}
local is_closing = false

skynet.register_protocol {
	name = "client",
	id = skynet.PTYPE_CLIENT,
	pack = skynet.pack
}

local handle = {}

local function decode_verify_login_pack(msg)
	if #msg < 4 then
		return nil, "short pack"
	end
	local ok, _, pos = pcall(string.unpack, ">I4", msg)
	if not ok then
		return nil, _
	end
	local decoded, err
	ok, decoded, err = pcall(protobuf.decode, "Login.c2s_verify_login", msg:sub(pos))
	if not ok or not decoded then
		return nil, ok and err or decoded
	end
	return decoded
end

local function encode_login_ok_pack(msg)
	local pack_name = "Login.s2c_user_login_ok"
	local pack_id = PACK_NAME_TO_ID[pack_name]
	if not pack_id then
		return nil, "pack id missing"
	end
	local ok, body = pcall(protobuf.encode, pack_name, msg)
	if not ok then
		return nil, body
	end
	local pack_data = string.pack(">I2", pack_id) .. body
	pack_data = string.pack(">I2", #pack_data) .. pack_data
	return pack_data
end

local function get_user_agent(user_id)
	return agent_list[user_id % #agent_list + 1]
end

local function resolve_or_alloc_user_id(account, server_id)
	local map_key = "account:uid:" .. tostring(server_id)
	local existing = tonumber(LREDIS.hget(map_key, account))
	if existing and existing > 0 then
		return existing
	end
	local new_uid = skynet.call(".game_sid", "lua", "fetch_user_id")
	local set_ok = LREDIS.hsetnx(map_key, account, tostring(new_uid))
	if set_ok == 0 or set_ok == false then
		local winner = tonumber(LREDIS.hget(map_key, account))
		if winner and winner > 0 then
			return winner
		end
	end
	return new_uid
end

local function verify_login_packet(packet)
	local token = packet.token
	if type(token) ~= "string" or token == "" then
		return nil, "empty token"
	end

	-- 只认独立登录服（login-server）签发的一次性票据：全局 Redis 原子消费，防重放、防串服
	local raw_ticket = LREDIS.consume_ticket(TICKET_PREFIX .. ":" .. token)
	if type(raw_ticket) ~= "string" or raw_ticket == "" then
		return nil, "ticket invalid or expired"
	end
	local payload = cjson.decode(raw_ticket)
	if type(payload) ~= "table" then
		return nil, "invalid ticket json"
	end
	local ticket_server_id = tonumber(payload.server_id)
	local account = payload.account
	if not ticket_server_id or (HOST_ID > 0 and ticket_server_id ~= HOST_ID) then
		return nil, string.format("server_id mismatch: ticket=%s host=%s", tostring(ticket_server_id), tostring(HOST_ID))
	end
	if type(account) ~= "string" or account == "" then
		return nil, "missing account in ticket"
	end
	local user_id = tonumber(payload.user_id)
	if not user_id or user_id <= 0 then
		user_id = resolve_or_alloc_user_id(account, ticket_server_id)
	end
	return {
		userId = user_id,
		serverId = ticket_server_id,
		account = account,
		token = token,
	}
end

local function first_login(packet, fd)
	local auth, auth_err = verify_login_packet(packet)
	if not auth then
		skynet.error("login verify failed:", auth_err, packet.userId)
		websocket.close(fd)
		return
	end
	local user_id = auth.userId
	local agent = get_user_agent(user_id)
	local addr = fd_to_addr[fd]
	local ok, login_err = skynet.call(agent, "lua", "login", skynet.self(), fd, user_id, addr, auth.account, auth.serverId, auth.token)
	if ok == false then
		skynet.error("agent login rejected:", user_id, login_err)
		websocket.close(fd)
		return
	end
	CONNECTION[fd] = {
		agent = agent,
		userId = user_id,
	}
	local send_packet, err = encode_login_ok_pack({
		userId = user_id,
		serverId = auth.serverId,
	})
	if not send_packet then
		skynet.error("login ok encode failed", fd, err)
		websocket.close(fd)
		return
	end
	websocket.write(fd, send_packet, "binary")
	LOG._debug("login ok", user_id, fd)
end

function handle.connect(id)
	print("gate ws connect from: " .. tostring(id))
end

function handle.handshake(id, header, url)
	print("gate ws handshake from: " .. tostring(id), "url", url, "addr:", fd_to_addr[id])
end

function handle.message(fd, msg)
	if is_closing then
		return
	end
	local function error_handler(err)
		skynet.error("handle.message mistake", err)
		skynet.error("stack", debug.traceback())
		return err
	end
	local ok, ret = xpcall(function ()
		local conn = CONNECTION[fd]
		if not conn then
			local packet, err = decode_verify_login_pack(msg)
			if not packet then
				skynet.error("verify login decode failed", fd, err)
				websocket.close(fd)
				return
			end
			first_login(packet, fd)
		else
			skynet.send(conn.agent, "client", fd, msg, conn.userId)
		end
	end, error_handler)
	if not ok then
		skynet.error("handle.message ", fd, "mistake：", ret)
		websocket.close(fd)
	end
end

local function on_conn_lost(id)
	local conn = CONNECTION[id]
	CONNECTION[id] = nil
	fd_to_addr[id] = nil
	if conn then
		skynet.send(conn.agent, "lua", "disconnect", id, conn.userId)
	end
end

function handle.close(id, code, reason)
	on_conn_lost(id)
	print("gate ws close from: " .. tostring(id), code, reason)
end

function handle.error(id)
	on_conn_lost(id)
	print("gate ws error from: " .. tostring(id))
end

function CMD.init(list)
	agent_list = list
end

-- 连接整个生命周期都在这里阻塞，.gated 必须用 send
function CMD.accept(fd, addr)
	if is_closing then
		socket.close_fd(fd)
		return
	end
	fd_to_addr[fd] = addr
	-- websocket 帧头和负载分两次 write，不关 Nagle 每个回包都要等对端 40ms 延迟 ACK
	socketdriver.nodelay(fd)
	websocket.accept(fd, handle, PROTOCOL, addr)
end

-- agent 在 login 过程中就会推包，此时 CONNECTION 还没登记，不能按它过滤。
-- 连接已关时 websocket.write 会断言，这里丢掉这一包，避免打崩 gate_worker
function CMD.send_client_pack(fd, packet)
	if is_closing then
		return
	end
	pcall(websocket.write, fd, packet, "binary")
end

function CMD.kick(fd)
	websocket.close(fd)
end

-- 关服第一步：不再转发新消息，agent 那边才能安心下线存盘
function CMD.stop_forward()
	is_closing = true
end

-- 关服最后一步：agent 已经都下线了，清掉连接表再断开，不会再给 agent 发 disconnect
function CMD.shutdown()
	is_closing = true
	local fd_list = {}
	for fd in pairs(CONNECTION) do
		fd_list[#fd_list + 1] = fd
	end
	CONNECTION = {}
	for _, fd in ipairs(fd_list) do
		websocket.close(fd)
	end
	skynet.fork(skynet.exit)
end

skynet.start(function()
	dofile "../logic/game/service/gated/preload.lua"
	skynet.dispatch("lua", function (session, address, cmd, ...)
		local f = CMD[cmd]
		if not f then
			skynet.error("gate_worker unknown cmd", cmd)
			return
		end
		if session ~= 0 then
			skynet.ret(skynet.pack(f(...)))
		else
			f(...)
		end
	end)
end)
