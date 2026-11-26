local unique_id = assert(loadfile("logic/base/unique_id.lua"))()

local T = {}

local function make(now_ref, worker)
	return unique_id.new({
		now = function() return now_ref.v end,
		worker = function() return worker end,
	})
end

T["同秒内递增且不重复"] = function()
	local now = { v = 1800000000 }
	local gen = make(now, 5)
	local seen, prev = {}, 0
	for _ = 1, 1000 do
		local id = gen()
		assert(not seen[id], "duplicate id")
		assert(id > prev, "must be strictly increasing")
		seen[id], prev = true, id
	end
end

T["不同 worker 同一时刻不冲突"] = function()
	local now = { v = 1800000000 }
	local a, b = make(now, 1), make(now, 2)
	local seen = {}
	for _ = 1, 2000 do
		for _, id in ipairs({ a(), b() }) do
			assert(not seen[id], "cross-worker duplicate")
			seen[id] = true
		end
	end
end

T["一秒内序列号用完顺延下一秒而不是回绕"] = function()
	local now = { v = 1800000000 }
	local gen = make(now, 3)
	local seen, prev = {}, 0
	for _ = 1, unique_id.SEQ_PER_SEC * 2 + 10 do
		local id = gen()
		assert(not seen[id], "wrapped and duplicated")
		assert(id > prev)
		seen[id], prev = true, id
	end
end

T["时钟回拨不产生更小或重复的 ID"] = function()
	local now = { v = 1800000000 }
	local gen = make(now, 3)
	local first = gen()
	now.v = now.v - 3600
	local second = gen()
	assert(second > first)
end

T["时间前进后 ID 变大，新 ID 大于旧算法发放的 ID"] = function()
	local now = { v = 1800000000 }
	local gen = make(now, 3)
	local first = gen()
	now.v = now.v + 1
	assert(gen() > first)
	-- 旧算法：sec * 100000 + 计数，当前约 7e12，新 ID 约 3e14
	local old_style = (1800000000 - 1704067200) * 100000 + 99999
	assert(first > old_style)
end

T["ID 不超过 2^53，JS number 可精确表示"] = function()
	local now = { v = 1704067200 + (1 << 31) - 1 }
	local gen = make(now, 255)
	assert(gen() < (1 << 53))
end

return T
