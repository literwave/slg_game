local skynet = require "skynet"
require "skynet.manager"

-- 联盟 + 聊天。客户端协议由 agent 带上玩家名片转过来，这里处理完直接回包

local CMD = {}

function CMD.shutdown()
	MONGO_SLAVE.flush_sync()
	skynet.fork(skynet.exit)
end

function CMD.hot_update(path_list)
	return hot_update(path_list)
end

-- brief = {uid, name, head_icon, level, power}；packet 是解码后的协议，默认值字段可能为 nil
function CMD.client(pto_name, brief, packet)
	USER_MGR.update_brief(brief)
	local handler = for_maker[pto_name]
	if not handler then
		skynet.error("union no handler", pto_name)
		return
	end
	handler(brief.uid, packet)
end

function CMD.update_brief(brief)
	USER_MGR.update_brief(brief)
	ALLIANCE_MGR.on_brief_change(brief)
end

function CMD.public_user_alliance(user_id)
	local doc = ALLIANCE_MGR.get_user_alliance(user_id)
	return doc and {id = doc._alliance_id, name = doc._name} or {id = 0, name = ""}
end

-- 仅返回城池归属/参战联盟的成员，在线筛选仍由各 agent 执行。
function CMD.city_audience(alliance_ids)
	local users = {}
	for id in pairs(alliance_ids) do
		local doc = ALLIANCE_MGR.alliance_tbl[tonumber(id)]
		if doc then for uid in pairs(doc._members) do users[#users + 1] = uid end end
	end
	return users
end

skynet.start(function()
	dofile "../logic/game/service/union/preload.lua"
	skynet.dispatch("lua", function(session, _, cmd, ...)
		local f = CMD[cmd]
		if not f then
			skynet.error("union no callback", cmd)
			return
		end
		if session ~= 0 then
			skynet.ret(skynet.pack(f(...)))
		else
			f(...)
		end
	end)
	skynet.register(".union")
	LOG._debug("boot union success")
end)
