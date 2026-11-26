local skynet = require "skynet"
local httpd = require "http.httpd"
local sockethelper = require "http.sockethelper"
local cjson = require "cjson.safe"
local hmac = Import("../logic/base/hmac_sha256.lua")
local CONST = Import("../logic/define/const.lua")
local GAME = Import("../logic/game.lua")

-- GM 后台 HTTP 回调处理器：
-- 协议约定（见 slg_game_gm/server/internal/gameclient/http.go）：
--   POST /gm/{cmd}
--   Header: X-GM-Timestamp (Unix 秒), X-GM-Sign = hex(HMAC-SHA256(secret, timestamp .. body))
--   Response: HTTP 200 JSON {"code": 0, "msg": "", "data": ...}
--   code == 404 表示玩家不存在；其它非 0 表示业务失败

local CODE_OK = 0
local CODE_BAD_REQUEST = 400
local CODE_UNAUTHORIZED = 401
local CODE_NOT_FOUND = 404
local CODE_INTERNAL = 500

local MAX_SEARCH_LIMIT = 100
local DEFAULT_SKEW_SEC = 300

local function get_sign_secret()
	return skynet.getenv("gm_sign_secret") or ""
end

local function get_skew_sec()
	local v = tonumber(skynet.getenv("gm_sign_skew_sec"))
	if v and v > 0 then
		return math.floor(v)
	end
	return DEFAULT_SKEW_SEC
end

-- 解析 RFC3339 时间字符串（如 "2026-11-26T03:55:00Z" 或 "2026-11-26T11:55:00+08:00"）为 UTC Unix 秒
function parse_rfc3339(str)
	if type(str) ~= "string" or str == "" then
		return nil
	end
	local y, m, d, H, M, S, rest = str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
	if not y then
		return nil
	end
	-- 跳过可选小数秒
	rest = rest:gsub("^%.%d+", "")
	local tz_offset = 0
	if rest == "Z" or rest == "z" or rest == "" then
		tz_offset = 0
	else
		local sign, tzh, tzm = rest:match("^([%+%-])(%d%d):(%d%d)$")
		if not sign then
			return nil
		end
		tz_offset = (tonumber(tzh) * 3600 + tonumber(tzm) * 60) * (sign == "+" and 1 or -1)
	end
	-- 计算本地时区与 UTC 的固定差值，将给定日期当作 UTC 再减去时区偏移
	local ref_local = os.time({
		year = tonumber(y),
		month = tonumber(m),
		day = tonumber(d),
		hour = tonumber(H),
		min = tonumber(M),
		sec = tonumber(S),
		isdst = false,
	})
	local utc_as_local = os.time(os.date("!*t", ref_local))
	local local_offset = ref_local - utc_as_local
	return ref_local + local_offset - tz_offset
end

function format_rfc3339(ts)
	ts = tonumber(ts) or 0
	if ts <= 0 then
		return "0001-01-01T00:00:00Z"
	end
	return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(ts))
end

-- 校验 HMAC-SHA256 签名与时间戳防重放
function verify_signature(header, body, now, secret, skew_sec)
	secret = secret ~= nil and secret or get_sign_secret()
	if type(secret) ~= "string" or secret == "" then
		return false, "gm_sign_secret not configured"
	end
	header = header or {}
	local ts_str = header["x-gm-timestamp"] or header["X-GM-Timestamp"]
	local sign = header["x-gm-sign"] or header["X-GM-Sign"]
	if type(ts_str) ~= "string" or ts_str == "" or type(sign) ~= "string" or sign == "" then
		return false, "missing signature headers"
	end
	local ts = tonumber(ts_str)
	if not ts then
		return false, "invalid timestamp"
	end
	now = now or os.time()
	skew_sec = skew_sec or get_skew_sec()
	if math.abs(now - ts) > skew_sec then
		return false, "timestamp expired"
	end
	local expected = hmac.hmac_sha256_hex(secret, ts_str .. (body or ""))
	if not hmac.secure_compare(sign:lower(), expected) then
		return false, "signature mismatch"
	end
	return true
end

local function escape_regex(s)
	return (s:gsub("([%.%+%*%?%^%$%(%)%[%]%{%}|\\])", "\\%1"))
end

local function get_agents()
	local agents = skynet.call(".gated", "lua", "get_agent_list")
	if not agents or #agents == 0 then
		return nil, "agent pool unavailable"
	end
	return agents
end

local function agent_for(agents, user_id)
	return agents[user_id % #agents + 1]
end

local function to_gm_player(p)
	if not p then
		return nil
	end
	local out = {
		player_id = p.player_id,
		server_id = p.server_id or GAME.get_server_id() or 0,
		name = p.name or "",
		level = p.level or 0,
		vip = p.vip or 0,
		power = p.power or 0,
		alliance = p.alliance or "",
		online = p.online == true,
		banned = p.banned == true,
		resources = p.resources or {gold = 0, food = 0, wood = 0, stone = 0, iron = 0},
		last_login_at = format_rfc3339(p.last_login_at),
		created_at = format_rfc3339(p.created_at),
	}
	if p.banned and p.ban_until and p.ban_until > 0 then
		out.ban_until = format_rfc3339(p.ban_until)
	end
	if p.banned and p.ban_reason and p.ban_reason ~= "" then
		out.ban_reason = p.ban_reason
	end
	return out
end

local function query_player_from_agent(agents, user_id)
	local agent = agent_for(agents, user_id)
	local p = skynet.call(agent, "lua", "gm_get_player", user_id)
	if not p then
		return nil
	end
	return to_gm_player(p)
end

-- ---------- 9 个 GM 命令 ----------

local HANDLERS = {}

-- 1. POST /gm/status
function HANDLERS.status()
	local online = skynet.call(".gated", "lua", "online_count") or 0
	local db = GAME.get_data_base()
	local docs = skynet.call(".mongodb", "lua", "find_all", {
		database = db,
		collection = "user_info_col",
		query = {},
		selector = {_id = 1},
	}) or {}
	return CODE_OK, "", {
		server_id = GAME.get_server_id() or 0,
		online = online,
		registered = #docs,
	}
end

-- 2. POST /gm/player/search
HANDLERS["player/search"] = function(req)
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local kw = type(req.keyword) == "string" and req.keyword:match("^%s*(.-)%s*$") or ""
	local query = {}
	if kw ~= "" then
		local regex = {["$regex"] = escape_regex(kw), ["$options"] = "i"}
		local num_id = math.tointeger(kw)
		if num_id and num_id > 0 then
			query = {["$or"] = {{_id = num_id}, {["dat._name"] = regex}}}
		else
			query = {["dat._name"] = regex}
		end
	end
	local docs = skynet.call(".mongodb", "lua", "find_all", {
		database = GAME.get_data_base(),
		collection = "user_info_col",
		query = query,
		selector = {_id = 1},
		sort = {["dat._login_time"] = -1},
		limit = MAX_SEARCH_LIMIT,
	}) or {}

	local seen = {}
	local uid_list = {}
	for _, doc in ipairs(docs) do
		local uid = tonumber(doc._id)
		if uid and uid > 0 and not seen[uid] then
			seen[uid] = true
			uid_list[#uid_list + 1] = uid
		end
	end

	-- 补充刚建号尚未刷盘的在线玩家，保证实时可搜
	for _, agent in ipairs(agents) do
		local ok, online_list = pcall(skynet.call, agent, "lua", "gm_match_online", kw)
		if ok and type(online_list) == "table" then
			for _, uid in ipairs(online_list) do
				if not seen[uid] and #uid_list < MAX_SEARCH_LIMIT then
					seen[uid] = true
					uid_list[#uid_list + 1] = uid
				end
			end
		end
	end

	local result = setmetatable({}, cjson.empty_array_mt)
	for _, uid in ipairs(uid_list) do
		local p = query_player_from_agent(agents, uid)
		if p then
			result[#result + 1] = p
		end
	end
	return CODE_OK, "", result
end

-- 3. POST /gm/player/get
HANDLERS["player/get"] = function(req)
	local uid = math.tointeger(req.player_id)
	if not uid or uid <= 0 then
		return CODE_BAD_REQUEST, "invalid player_id"
	end
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local p = query_player_from_agent(agents, uid)
	if not p then
		return CODE_NOT_FOUND, "player not found"
	end
	return CODE_OK, "", p
end

-- 4. POST /gm/player/ban
HANDLERS["player/ban"] = function(req)
	local uid = math.tointeger(req.player_id)
	if not uid or uid <= 0 then
		return CODE_BAD_REQUEST, "invalid player_id"
	end
	local until_ts = -1 -- 省略 until 表示永久封禁
	local raw_until = req["until"]
	if raw_until ~= nil and raw_until ~= cjson.null and raw_until ~= "" then
		local parsed = parse_rfc3339(raw_until)
		if not parsed then
			return CODE_BAD_REQUEST, "invalid until timestamp"
		end
		until_ts = parsed
	end
	local reason = type(req.reason) == "string" and req.reason or ""
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local ok, msg = skynet.call(agent_for(agents, uid), "lua", "gm_ban_player", uid, until_ts, reason)
	if not ok then
		return msg == "player not found" and CODE_NOT_FOUND or CODE_INTERNAL, msg or "ban failed"
	end
	return CODE_OK, ""
end

-- 5. POST /gm/player/unban
HANDLERS["player/unban"] = function(req)
	local uid = math.tointeger(req.player_id)
	if not uid or uid <= 0 then
		return CODE_BAD_REQUEST, "invalid player_id"
	end
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local ok, msg = skynet.call(agent_for(agents, uid), "lua", "gm_unban_player", uid)
	if not ok then
		return msg == "player not found" and CODE_NOT_FOUND or CODE_INTERNAL, msg or "unban failed"
	end
	return CODE_OK, ""
end

-- 6. POST /gm/player/kick
HANDLERS["player/kick"] = function(req)
	local uid = math.tointeger(req.player_id)
	if not uid or uid <= 0 then
		return CODE_BAD_REQUEST, "invalid player_id"
	end
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local ok, msg = skynet.call(agent_for(agents, uid), "lua", "gm_kick_player", uid)
	if not ok then
		return msg == "player not found" and CODE_NOT_FOUND or CODE_INTERNAL, msg or "kick failed"
	end
	return CODE_OK, ""
end

-- 7. POST /gm/player/resources
HANDLERS["player/resources"] = function(req)
	local uid = math.tointeger(req.player_id)
	if not uid or uid <= 0 then
		return CODE_BAD_REQUEST, "invalid player_id"
	end
	if type(req.changes) ~= "table" or not next(req.changes) then
		return CODE_BAD_REQUEST, "empty changes"
	end
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local ok, msg = skynet.call(agent_for(agents, uid), "lua", "gm_modify_resources", uid, req.changes)
	if not ok then
		return msg == "player not found" and CODE_NOT_FOUND or CODE_BAD_REQUEST, msg or "modify resources failed"
	end
	return CODE_OK, ""
end

-- 8. POST /gm/mail/send
HANDLERS["mail/send"] = function(req)
	local title = type(req.title) == "string" and req.title or ""
	local content = type(req.content) == "string" and req.content or ""
	if title == "" or content == "" then
		return CODE_BAD_REQUEST, "title and content required"
	end
	local reward_list = {}
	if type(req.attachments) == "table" then
		for _, att in ipairs(req.attachments) do
			local item_id = math.tointeger(att.item_id)
			local count = math.tointeger(att.count)
			if item_id and item_id > 0 and count and count > 0 then
				reward_list[#reward_list + 1] = {
					reward_type = CONST.REWARD_TYPE_ITEM,
					item_id = item_id,
					item_count = count,
				}
			end
		end
	end
	local expire_days = math.tointeger(req.expire_days) or 0
	local details = {title, content}
	local player_ids = type(req.player_ids) == "table" and req.player_ids or {}
	if #player_ids > 0 then
		local uids = {}
		for _, id in ipairs(player_ids) do
			local uid = math.tointeger(id)
			if uid and uid > 0 then
				uids[#uids + 1] = uid
			end
		end
		if #uids == 0 then
			return CODE_BAD_REQUEST, "invalid player_ids"
		end
		skynet.call(".mail", "lua", "send_group_mail", uids, CONST.MAIL_ID.NOTICE, details, reward_list, expire_days)
	else
		skynet.call(".mail", "lua", "send_srv_mail", CONST.MAIL_ID.NOTICE, details, reward_list, expire_days)
	end
	return CODE_OK, ""
end

-- 9. POST /gm/announcement/push
HANDLERS["announcement/push"] = function(req)
	local title = type(req.title) == "string" and req.title or ""
	local content = type(req.content) == "string" and req.content or ""
	if content == "" then
		return CODE_BAD_REQUEST, "content required"
	end
	local agents, err = get_agents()
	if not agents then
		return CODE_INTERNAL, err
	end
	local notified = 0
	for _, agent in ipairs(agents) do
		local ok, cnt = pcall(skynet.call, agent, "lua", "gm_broadcast_notice", title, content)
		if ok and type(cnt) == "number" then
			notified = notified + cnt
		end
	end
	skynet.error(string.format("[gm] announcement pushed id=%s title=%s online_notified=%d",
		tostring(req.id or ""), title, notified))
	return CODE_OK, "", {notified = notified}
end

function dispatch_cmd(cmd, req)
	local fn = HANDLERS[cmd]
	if not fn then
		return CODE_NOT_FOUND, "unknown gm cmd: " .. tostring(cmd)
	end
	local ok, code, msg, data = pcall(fn, req or {})
	if not ok then
		skynet.error("gm cmd error:", cmd, code)
		return CODE_INTERNAL, tostring(code)
	end
	return code, msg or "", data
end

local function write_json(fd, http_status, code, msg, data)
	local payload = {code = code, msg = msg or ""}
	if data ~= nil then
		payload.data = data
	end
	local encoded = cjson.encode(payload) or '{"code":500,"msg":"json encode failed"}'
	httpd.write_response(sockethelper.writefunc(fd), http_status, encoded, {
		["Content-Type"] = "application/json; charset=utf-8",
	})
end

function on_http_request(fd, path, header, body)
	local ok_sig, sig_err = verify_signature(header, body)
	if not ok_sig then
		skynet.error("[gm] auth failed:", path, sig_err)
		write_json(fd, 401, CODE_UNAUTHORIZED, sig_err)
		return
	end
	local cmd = path:sub(5) -- strip "/gm/"
	local req = {}
	if body and body ~= "" then
		local decoded, derr = cjson.decode(body)
		if type(decoded) ~= "table" then
			write_json(fd, 200, CODE_BAD_REQUEST, "invalid json: " .. tostring(derr))
			return
		end
		req = decoded
	end
	local code, msg, data = dispatch_cmd(cmd, req)
	write_json(fd, 200, code, msg, data)
end
