-- 单元测试：验证纯 Lua SHA-256 / HMAC-SHA256、RFC3339 时间解析与全部 9 个 GM HTTP 接口

local T = {}

local hmac = dofile("logic/base/hmac_sha256.lua")

-- RFC 4231 Test Case 2: key = "Jefe", data = "what do ya want for nothing?"
function T.hmac_sha256_rfc4231_vectors()
	assert(
		hmac.sha256_hex("abc")
			== "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
		"sha256('abc') mismatch"
	)
	assert(
		hmac.hmac_sha256_hex("Jefe", "what do ya want for nothing?")
			== "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
		"RFC 4231 case 2 mismatch"
	)
	-- 长密钥（>64 字节）分支
	local long_key = string.rep("\xaa", 131)
	assert(
		hmac.hmac_sha256_hex(long_key, "Test Using Larger Than Block-Size Key - Hash Key First")
			== "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
		"RFC 4231 case 6 mismatch"
	)
	assert(hmac.secure_compare("abcd", "abcd") == true)
	assert(hmac.secure_compare("abcd", "abce") == false)
	assert(hmac.secure_compare("abcd", "abc") == false)
end

local function load_gm_api(opts)
	opts = opts or {}
	local calls = {}
	local written = {}
	local cjson_stub = require("cjson.safe")
	local agents = opts.agents or {1001, 1002}
	local env = setmetatable({
		require = function(name)
			if name == "skynet" then
				return {
					getenv = function(k) return (opts.env or {gm_sign_secret = "gm-sign-secret", host_id = "120", game = "a"})[k] end,
					error = function() end,
					call = function(target, proto, cmd, ...)
						calls[#calls + 1] = {target = target, cmd = cmd, args = {...}}
						if opts.on_call then
							return opts.on_call(target, cmd, ...)
						end
						if target == ".gated" and cmd == "get_agent_list" then
							return agents
						end
						if target == ".gated" and cmd == "online_count" then
							return opts.online_count or 3
						end
						if target == ".mongodb" and cmd == "find_all" then
							return opts.mongo_docs or {{_id = 10001201}, {_id = 10001202}}
						end
						return true
					end,
				}
			elseif name == "http.httpd" then
				return {
					write_response = function(_, status, body, header)
						written[#written + 1] = {status = status, body = body, header = header}
					end,
				}
			elseif name == "http.sockethelper" then
				return {writefunc = function(fd) return fd end}
			elseif name == "cjson.safe" then
				return cjson_stub
			end
			return require(name)
		end,
		Import = function(path)
			if path:find("hmac_sha256.lua", 1, true) then
				return hmac
			elseif path:find("const.lua", 1, true) then
				return {REWARD_TYPE_ITEM = 1, MAIL_ID = {NOTICE = 10}}
			elseif path:find("game.lua", 1, true) then
				return {
					get_server_id = function() return 120 end,
					get_data_base = function() return "a120" end,
				}
			end
			error("unexpected Import: " .. path)
		end,
	}, {__index = _G})
	assert(loadfile("logic/game/service/http_agent/gm_api.lua", "t", env))()
	return env, calls, written
end

function T.verify_signature_and_replay_window()
	local api = load_gm_api()
	local body = '{"keyword":"test"}'
	local now = 1795665000
	local ts = tostring(now)
	local sig = hmac.hmac_sha256_hex("gm-sign-secret", ts .. body)

	assert(api.verify_signature({["x-gm-timestamp"] = ts, ["x-gm-sign"] = sig}, body, now, "gm-sign-secret", 300) == true)
	-- 大写 Hex 同样接受
	assert(api.verify_signature({["x-gm-timestamp"] = ts, ["x-gm-sign"] = sig:upper()}, body, now, "gm-sign-secret", 300) == true)
	-- 篡改 body 拒绝
	local ok1, err1 = api.verify_signature({["x-gm-timestamp"] = ts, ["x-gm-sign"] = sig}, body .. " ", now, "gm-sign-secret", 300)
	assert(not ok1 and err1 == "signature mismatch")
	-- 过期时间戳拒绝（防重放）
	local ok2, err2 = api.verify_signature({["x-gm-timestamp"] = ts, ["x-gm-sign"] = sig}, body, now + 301, "gm-sign-secret", 300)
	assert(not ok2 and err2 == "timestamp expired")
	-- 缺失签名头拒绝
	local ok3, err3 = api.verify_signature({}, body, now, "gm-sign-secret", 300)
	assert(not ok3 and err3 == "missing signature headers")
end

function T.rfc3339_roundtrip_and_offsets()
	local api = load_gm_api()
	local ts_utc = api.parse_rfc3339("2026-11-26T04:00:00Z")
	local ts_bj = api.parse_rfc3339("2026-11-26T12:00:00+08:00")
	local ts_frac = api.parse_rfc3339("2026-11-26T04:00:00.123456Z")
	assert(ts_utc and ts_utc == ts_bj, "UTC and +08:00 should parse to identical epoch")
	assert(ts_utc == ts_frac, "fractional seconds should parse cleanly")
	assert(api.format_rfc3339(ts_utc) == "2026-11-26T04:00:00Z")
	assert(api.format_rfc3339(0) == "0001-01-01T00:00:00Z")
end

function T.dispatch_all_nine_gm_commands()
	local cjson = require("cjson.safe")
	local players = {
		[10001201] = {
			player_id = 10001201,
			server_id = 120,
			name = "主公一",
			level = 8,
			vip = 0,
			power = 3200,
			alliance = "桃园结义",
			online = true,
			banned = false,
			resources = {gold = 500, food = 10000, wood = 8000, stone = 6000, iron = 4000},
			last_login_at = 1795665000,
			created_at = 1795600000,
		},
	}
	local mail_calls = {}
	local api, calls, written = load_gm_api({
		on_call = function(target, cmd, ...)
			if target == ".gated" and cmd == "get_agent_list" then return {1001, 1002} end
			if target == ".gated" and cmd == "online_count" then return 1 end
			if target == ".mongodb" and cmd == "find_all" then return {{_id = 10001201}} end
			if cmd == "gm_match_online" then return {} end
			if cmd == "gm_get_player" then
				local uid = ...
				return players[uid]
			end
			if cmd == "gm_ban_player" then
				local uid, until_ts, reason = ...
				if not players[uid] then return false, "player not found" end
				players[uid].banned = true
				players[uid].ban_until = until_ts
				players[uid].ban_reason = reason
				return true
			end
			if cmd == "gm_unban_player" then
				local uid = ...
				if not players[uid] then return false, "player not found" end
				players[uid].banned = false
				players[uid].ban_until = 0
				players[uid].ban_reason = ""
				return true
			end
			if cmd == "gm_kick_player" then
				local uid = ...
				if not players[uid] then return false, "player not found" end
				players[uid].online = false
				return true
			end
			if cmd == "gm_modify_resources" then
				local uid, changes = ...
				if not players[uid] then return false, "player not found" end
				for k, v in pairs(changes) do
					players[uid].resources[k] = math.max(0, (players[uid].resources[k] or 0) + v)
				end
				return true
			end
			if cmd == "gm_broadcast_notice" then
				return 1
			end
			if target == ".mail" then
				mail_calls[#mail_calls + 1] = {cmd = cmd, args = {...}}
				return true
			end
		end,
	})

	-- 1. status
	local code, _, st = api.dispatch_cmd("status", {})
	assert(code == 0 and st.server_id == 120 and st.online == 1 and st.registered == 1)

	-- 2. player/search
	local sc, _, list = api.dispatch_cmd("player/search", {keyword = "主公"})
	assert(sc == 0 and #list == 1 and list[1].player_id == 10001201 and list[1].alliance == "桃园结义")
	-- 空搜索结果也必须是 JSON 数组 [] 而不是对象 {}
	local empty_api = load_gm_api({
		on_call = function(target, cmd)
			if target == ".gated" and cmd == "get_agent_list" then return {1001} end
			if target == ".mongodb" and cmd == "find_all" then return {} end
			if cmd == "gm_match_online" then return {} end
		end,
	})
	local ec, _, elist = empty_api.dispatch_cmd("player/search", {keyword = "nobody"})
	assert(ec == 0 and cjson.encode(elist) == "[]", "empty player list must serialize as JSON []")

	-- 3. player/get（存在 + 不存在 404）
	local gc, _, p = api.dispatch_cmd("player/get", {player_id = 10001201})
	assert(gc == 0 and p.name == "主公一" and p.resources.gold == 500)
	local nf = api.dispatch_cmd("player/get", {player_id = 99999999})
	assert(nf == 404)

	-- 4. player/ban（限时 + 永久）
	local bc = api.dispatch_cmd("player/ban", {player_id = 10001201, ["until"] = "2027-01-01T00:00:00Z", reason = "外挂"})
	assert(bc == 0 and players[10001201].banned and players[10001201].ban_reason == "外挂")
	local _, _, bp = api.dispatch_cmd("player/get", {player_id = 10001201})
	assert(bp.banned == true and bp.ban_until == "2027-01-01T00:00:00Z")

	-- 5. player/unban
	assert(api.dispatch_cmd("player/unban", {player_id = 10001201}) == 0 and not players[10001201].banned)

	-- 6. player/kick
	assert(api.dispatch_cmd("player/kick", {player_id = 10001201}) == 0 and not players[10001201].online)

	-- 7. player/resources
	assert(api.dispatch_cmd("player/resources", {player_id = 10001201, changes = {gold = 1000, food = -500}}) == 0)
	assert(players[10001201].resources.gold == 1500 and players[10001201].resources.food == 9500)

	-- 8. mail/send（单人 + 全服）
	assert(api.dispatch_cmd("mail/send", {
		player_ids = {10001201},
		title = "补偿",
		content = "测试附件",
		attachments = {{item_id = 1, count = 500}},
		expire_days = 7,
	}) == 0)
	assert(mail_calls[1].cmd == "send_group_mail" and mail_calls[1].args[5] == 7)
	assert(api.dispatch_cmd("mail/send", {
		player_ids = {},
		title = "全服福利",
		content = "祝游戏愉快",
		attachments = {},
		expire_days = 14,
	}) == 0)
	assert(mail_calls[2].cmd == "send_srv_mail" and mail_calls[2].args[4] == 14)

	-- 9. announcement/push
	local ac, _, ad = api.dispatch_cmd("announcement/push", {id = "a1", title = "维护", content = "即将维护"})
	assert(ac == 0 and ad.notified == 2)

	-- 完整 HTTP 入口校验：签名通过回 200 JSON，签名错误回 401
	local body = '{"player_id":10001201}'
	local ts = tostring(os.time())
	local sig = hmac.hmac_sha256_hex("gm-sign-secret", ts .. body)
	api.on_http_request(1, "/gm/player/get", {["x-gm-timestamp"] = ts, ["x-gm-sign"] = sig}, body)
	assert(written[1].status == 200)
	local resp = cjson.decode(written[1].body)
	assert(resp.code == 0 and resp.data.player_id == 10001201)

	api.on_http_request(2, "/gm/player/get", {["x-gm-timestamp"] = ts, ["x-gm-sign"] = "bad"}, body)
	assert(written[2].status == 401)
	assert(#calls > 0)
end

return T
