-- 单元测试：验证 GM 指令安全开关、白名单限制与 code 执行隔离

local T = {}

local function load_gm(env_vars, accounts)
	local tells, errors_logged, makers = {}, {}, {}
	local executed_code = false
	local env = setmetatable({
		require = function(name)
			if name == "skynet" then
				return {
					getenv = function(k) return env_vars[k] end,
					error = function(...) errors_logged[#errors_logged + 1] = table.concat({...}, " ") end,
					self = function() return 1 end,
				}
			end
			return require(name)
		end,
		for_maker = makers,
		for_caller = {s2c_gm_command_help = function() end},
		LOG = {_debug = function() end},
		__G__TRACKBACK__ = function(e) return e end,
		_G_CODE_HOOK = function() executed_code = true end,
		string = setmetatable({
			split = function(s, sep)
				local out = {}
				for part in string.gmatch(s, "[^" .. sep .. "]+") do out[#out + 1] = part end
				return out
			end,
		}, {__index = string}),
		USER_MGR = {
			get_user_id_by_vfd = function(fd) return fd end,
			get_user_by_id = function(uid)
				return {get_account = function() return accounts and accounts[uid] or "" end}
			end,
			tell_me = function(uid, msg) tells[#tells + 1] = {uid = uid, msg = msg} end,
		},
	}, {__index = _G})
	assert(loadfile("logic/game/service/agent/module/gm/gm.lua", "t", env))()
	env.__init__()
	return makers.c2s_gm_command, tells, errors_logged, function() return executed_code end
end

function T.gm_disabled_by_default_blocks_all_commands()
	local handle, tells = load_gm({})
	handle(101, {cmd = "help"})
	assert(#tells == 1 and tells[1].msg == "GM 指令未开启")
end

function T.gm_enabled_blocks_code_unless_explicitly_allowed()
	local handle, tells = load_gm({gm_enabled = "1"})
	handle(101, {cmd = "help help"})
	assert(tells[#tells].msg == "指令使用成功")

	local prev = #tells
	handle(101, {cmd = "code local x = 1"})
	assert(#tells == prev + 1 and tells[#tells].msg == "禁止执行 code 指令")
end

function T.gm_whitelist_restricts_by_user_id_and_account()
	local handle, tells = load_gm(
		{gm_enabled = "1", gm_whitelist = "gm_admin, 202"},
		{[101] = "normal_player", [102] = "gm_admin", [202] = "other"}
	)
	handle(101, {cmd = "help help"})
	assert(tells[#tells].msg == "无 GM 权限")

	handle(102, {cmd = "help help"})
	assert(tells[#tells].msg == "指令使用成功")

	handle(202, {cmd = "help help"})
	assert(tells[#tells].msg == "指令使用成功")
end

return T
