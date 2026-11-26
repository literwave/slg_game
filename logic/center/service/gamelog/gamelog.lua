local skynet = require "skynet"
require "skynet.manager"

-- 行由调用方 logic/base/log.lua 拼好，这里只负责按级别分目录落文件
-- log/<level>/common_<yyyymmdd>.log：运行日志；log/flow/<kind>_<yyyymmdd>.log：资源流水

local LOG_PATH = skynet.getenv("logpath") or "../log"
local FLUSH_INTERVAL = 100	-- 1 秒
local CONSOLE_LEVEL_TBL = {
	info = true,
	warn = true,
	error = true,
}

local CMD = {}

-- [dir/name] = {fh = file, date = "yyyymmdd"}
local file_tbl = {}
local made_dirs = {}
-- 关服后改成每行直接落盘，关服期间其他服务的日志也不丢
local is_flush_each_line = false

local function ensure_dir(dir)
	if made_dirs[dir] then
		return
	end
	os.execute(string.format("mkdir -p %q", dir))
	made_dirs[dir] = true
end

local function get_file(dir_name, name)
	local date = os.date("%Y%m%d")
	local key = dir_name .. "/" .. name
	local f = file_tbl[key]
	if f and f.date == date then
		return f.fh
	end
	if f then
		f.fh:close()
		file_tbl[key] = nil
	end
	local dir = LOG_PATH .. "/" .. dir_name
	ensure_dir(dir)
	local file_name = string.format("%s/%s_%s.log", dir, name, date)
	local fh, err = io.open(file_name, "a")
	if not fh then
		skynet.error("gamelog open failed", file_name, err)
		return
	end
	fh:setvbuf("full")
	file_tbl[key] = {fh = fh, date = date}
	return fh
end

local function write_line(dir_name, name, line, is_flush)
	local fh = get_file(dir_name, name)
	if not fh then
		return
	end
	fh:write(line, "\n")
	if is_flush or is_flush_each_line then
		fh:flush()
	end
end

local function flush_all()
	for _, f in pairs(file_tbl) do
		f.fh:flush()
	end
end

function CMD.log(level, line)
	if CONSOLE_LEVEL_TBL[level] then
		print(line)
	end
	write_line(level, "common", line, level == "error")
end

function CMD.flow(kind, line)
	write_line("flow", kind, line)
end

function CMD.flush()
	flush_all()
end

-- 不退出：关服流程后面还会有日志，进程由 http_agent abort 结束
function CMD.shutdown()
	flush_all()
	is_flush_each_line = true
end

local function flush_loop()
	while true do
		skynet.sleep(FLUSH_INTERVAL)
		flush_all()
	end
end

skynet.start(function()
	os.execute(string.format("mkdir -p %q", LOG_PATH))
	skynet.dispatch("lua", function(session, _, cmd, ...)
		local f = CMD[cmd]
		if not f then
			skynet.error("gamelog unknown cmd", cmd)
			if session ~= 0 then
				skynet.ret(skynet.pack(nil))
			end
			return
		end
		f(...)
		if session ~= 0 then
			skynet.ret(skynet.pack(true))
		end
	end)
	skynet.fork(flush_loop)
	skynet.register(".gamelog")
end)
