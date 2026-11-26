local skynet = require "skynet"
require "skynet.manager"

-- 中心协调业务服务；集群节点心跳与存活注册表统一由 .cluster_common 维护

local CMD = {}

function CMD.shutdown()
	skynet.fork(skynet.exit)
end

function CMD.hot_update(path_list)
	return hot_update(path_list)
end

function CMD.get_nodes()
	return skynet.call(".cluster_common", "lua", "get_nodes")
end

skynet.start(function()
	skynet.dispatch("lua", function(session, _, cmd, ...)
		local f = CMD[cmd]
		if not f then
			skynet.error("center no callback", cmd)
			return
		end
		if session ~= 0 then
			skynet.ret(skynet.pack(f(...)))
		else
			f(...)
		end
	end)
	skynet.register(".center")
	LOG._debug("boot center success")
end)
