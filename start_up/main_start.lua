local skynet = require "skynet"
local cluster = require "skynet.cluster"

skynet.start(function()
	skynet.newservice("gamelog") -- save file not save db
	LOG._debug("server start")
	local nodename = (skynet.getenv("nodename") or "game") .. skynet.getenv("host_id")
	local c_addr, c_port = cluster.open(nodename)
	LOG._debug("cluster open", nodename)
	skynet.newservice("cluster_common", "game")

	skynet.newservice("debug_console", skynet.getenv("console_port") or 8000)
	skynet.newservice("load_xls") -- 配置进 sharedata，须先于业务服务
	skynet.newservice("main_mongodb")
	skynet.call(".mongodb", "lua", "start")
	skynet.newservice("game_sid")
	local gate = skynet.newservice("gated")
	skynet.call(gate, "lua", "open", {
		serverId = tonumber(skynet.getenv("host_id")),
		address = skynet.getenv("gate_address"),
		port = skynet.getenv("gate_port"),
	})
	-- -- control hot update or stop srv
	skynet.newservice("mcs")     -- http服务
	skynet.newservice("gameserver") -- gameserver can get all userId
	skynet.newservice("mail")
	skynet.newservice("world")
	skynet.newservice("activity")
	skynet.newservice("union") -- 联盟
	for i = 1, tonumber(skynet.getenv("battle_cnt")) or 1 do
		skynet.newservice("battle", i)
	end
	skynet.call(".mcs", "lua", "set_ready")
	-- 对外公布给登录服/客户端的网关主机：测试/正式环境请配置 gate_public_host（公网 IP 或域名），
	-- 未配置时回退到 gate_address（本地联调）
	local gate_host = skynet.getenv("gate_public_host") or skynet.getenv("gate_address") or "127.0.0.1"
	skynet.call(".cluster_common", "lua", "start_heartbeat", {
		nodename = nodename,
		role = skynet.getenv("nodename") or "game",
		server_id = tonumber(skynet.getenv("host_id")),
		cluster_addr = c_addr and c_port and string.format("%s:%s", c_addr, c_port) or nil,
		gate_addr = string.format("%s:%s", gate_host, skynet.getenv("gate_port") or ""),
		gm_addr = skynet.getenv("gm_addr") or
			string.format("http://%s:%s", gate_host == "0.0.0.0" and "127.0.0.1" or gate_host,
				skynet.getenv("http_port") or "33023"),
		open_time = skynet.getenv("open_time"),
	})
	skynet.exit()
end)
