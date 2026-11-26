-- 进程内唯一 ID 生成器（雪花思路，整体控制在 53 位以内，客户端 JS number 不丢精度）
--
--   | 31 位 秒级时间（距 EPOCH） | 8 位 worker | 14 位 序列号 |
--
-- * 同一节点内不同服务（如多个 agent）靠 worker 区分，互不冲突
-- * 同一秒内序列号用完时不回绕，而是顺延到下一秒，保证不重复且单调递增
-- * 时钟回拨时沿用上一次时间，不会生成比已发放更小的 ID
-- * 重启后不依赖任何持久化：时间部分已经前进，不会和重启前的 ID 重合
-- * 时间部分占高位，新 ID 一定大于旧算法（sec * 100000 + 计数）已发放的 ID
--
-- 容量：每个 worker 每秒 16384 个；31 位秒数可用约 68 年（自 EPOCH 起）。

local M = {}

local SEQ_BITS = 14
local WORKER_BITS = 8
local TIME_BITS = 31

local SEQ_MASK = (1 << SEQ_BITS) - 1
local WORKER_MASK = (1 << WORKER_BITS) - 1
local WORKER_SHIFT = SEQ_BITS
local TIME_SHIFT = SEQ_BITS + WORKER_BITS
local MAX_SEC = (1 << TIME_BITS) - 1

M.SEQ_PER_SEC = SEQ_MASK + 1

-- opts.epoch  起始时间（秒），默认 2024-01-01 00:00:00 UTC，与旧算法保持一致
-- opts.now    返回当前秒数的函数
-- opts.worker 返回 worker 编号的函数（取低 8 位）
function M.new(opts)
	local epoch = opts.epoch or 1704067200
	local now = assert(opts.now, "unique_id: now required")
	local worker = assert(opts.worker, "unique_id: worker required")
	local last_sec, seq = -1, 0

	return function()
		local sec = math.floor(now()) - epoch
		if sec < last_sec then
			sec = last_sec -- 时钟回拨
		end
		if sec == last_sec then
			seq = seq + 1
			if seq > SEQ_MASK then
				sec = last_sec + 1 -- 本秒用完，顺延到下一秒
				seq = 0
			end
		else
			seq = 0
		end
		last_sec = sec
		assert(sec >= 0 and sec <= MAX_SEC, "unique_id: time out of range")
		return (sec << TIME_SHIFT) | ((worker() & WORKER_MASK) << WORKER_SHIFT) | seq
	end
end

return M
