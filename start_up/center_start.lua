local skynet = require "skynet"
local cluster = require "skynet.cluster"

skynet.start(function()
	skynet.newservice("gamelog")
	LOG._debug("center server start")
	local nodename = (skynet.getenv("nodename") or "center") .. skynet.getenv("host_id")
	local c_addr, c_port = cluster.open(nodename)
	LOG._debug("cluster open", nodename)
	skynet.newservice("cluster_common", "center")

	skynet.newservice("debug_console", skynet.getenv("console_port") or 8001)
	skynet.newservice("center")
	-- 运维 HTTP：就绪检测 / 关服。玩法服务后续再往这里挪
	skynet.newservice("mcs")
	skynet.call(".mcs", "lua", "set_ready")
	skynet.call(".cluster_common", "lua", "start_heartbeat", {
		nodename = nodename,
		role = "center",
		cluster_addr = c_addr and c_port and string.format("%s:%s", c_addr, c_port) or nil,
	})
	skynet.exit()
end)
