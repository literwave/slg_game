local skynet = require "skynet"
require "skynet.manager"
local socket = require "skynet.socket"

-- 中心节点运维 HTTP。只关本节点的服务，不包含游戏服。

local CMD = {}
local STOP_SERVICE_LIST = {
	".cluster_common",
	".center",
	".gamelog",
}
local is_stopping = false
local is_updating = false
local is_ready = false
local stopped_services = {}
local stop_error = nil

function CMD.set_ready()
	is_ready = true
end

function CMD.status()
	if is_stopping then
		return "stopping"
	end
	if stop_error then
		return "stop_failed"
	end
	return is_ready and "ready" or "starting"
end

local HTTP_AGENT_CNT = tonumber(skynet.getenv("http_agent_cnt")) or 1
local http_agent_pools = {}
local LISTEN_FD = nil

local CAN_OP_ADDR_TBL = {
	["127.0.0.1"] = true,
}

function CMD.shutdown()
	socket.close(LISTEN_FD)
	skynet.exit()
end

function CMD.stop()
	if is_stopping then
		return "already stopping"
	end
	if is_updating then
		return "hot updating, try later"
	end
	is_stopping = true
	is_ready = false
	stop_error = nil
	for _, service_name in ipairs(STOP_SERVICE_LIST) do
		if stopped_services[service_name] then
			LOG._debug("shutdown skip done", service_name)
		else
			LOG._debug("shutdown step", service_name)
			local ok, err = pcall(skynet.call, service_name, "lua", "shutdown")
			if not ok then
				skynet.error("shutdown step failed", service_name, err)
				stop_error = service_name
				is_stopping = false
				return "stop failed: " .. service_name
			end
			stopped_services[service_name] = true
		end
	end
	return "stopped"
end

function CMD.hot_update(path_list)
	if not is_ready or is_stopping or is_updating then
		return {ok = false, err = "server is starting, stopping or updating"}
	end
	is_updating = true
	local ok, ret = pcall(function()
		skynet.cache.clear()
		for _, path in ipairs(path_list) do
			local func, err = loadfile(path)
			if not func then
				return {ok = false, err = err}
			end
		end
		local done_list = {}
		for _, name in ipairs({".cluster_common", ".center"}) do
			local result = skynet.call(name, "lua", "hot_update", path_list)
			if not result.ok then
				return {ok = false, err = name .. ": " .. result.err, done_list = done_list}
			end
			table.insert(done_list, name)
		end
		return {ok = true, done_list = done_list}
	end)
	is_updating = false
	if not ok then
		return {ok = false, err = tostring(ret)}
	end
	return ret
end

skynet.start(function()
	for _ = 1, HTTP_AGENT_CNT do
		table.insert(http_agent_pools, skynet.newservice("http_agent"))
	end
	local balance = 1
	LISTEN_FD = socket.listen("0.0.0.0", skynet.getenv("http_port"))
	socket.start(LISTEN_FD, function(fd, addr)
		addr = string.split(addr, ":")[1]
		LOG._debug("mcs op addr", addr)
		if not CAN_OP_ADDR_TBL[addr] then
			socket.close_fd(fd)
			return
		end
		local http_agent = http_agent_pools[balance]
		skynet.send(http_agent, "lua", fd)
		balance = balance + 1
		if balance > #http_agent_pools then
			balance = 1
		end
	end)
	skynet.dispatch("lua", function(session, _, cmd, ...)
		local f = CMD[cmd]
		if not f then
			return
		end
		if session ~= 0 then
			skynet.ret(skynet.pack(f(...)))
		else
			f(...)
		end
	end)
	skynet.register(".mcs")
end)
