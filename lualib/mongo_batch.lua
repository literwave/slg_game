-- ORM 写盘只使用幂等的 set/unset/patch/delete；重试不会重复扣费或发奖。
local M = {}

local function shallow_copy(src)
	if not src then return nil end
	local dst = {}
	for k, v in pairs(src) do dst[k] = v end
	return dst
end

local function merge_patch(base, next_cmd)
	local set_fields = shallow_copy(base.set_fields)
	local unset_fields = shallow_copy(base.unset_fields)
	if next_cmd.set_fields then
		set_fields = set_fields or {}
		for k, v in pairs(next_cmd.set_fields) do
			set_fields[k] = v
			if unset_fields then unset_fields[k] = nil end
		end
	end
	if next_cmd.unset_fields then
		unset_fields = unset_fields or {}
		for k, v in pairs(next_cmd.unset_fields) do
			unset_fields[k] = v
			if set_fields then set_fields[k] = nil end
		end
	end
	if set_fields and not next(set_fields) then set_fields = nil end
	if unset_fields and not next(unset_fields) then unset_fields = nil end
	return {
		key = base.key,
		op_type = "patch",
		set_fields = set_fields,
		unset_fields = unset_fields,
	}
end

function M.compact(commands)
	local result, full, patch_idx = {}, {}, {}
	for _, cmd in ipairs(commands) do
		assert(cmd.key ~= nil, "missing document key")
		assert(cmd.op_type == "$set" or cmd.op_type == "$unset" or cmd.op_type == "patch" or cmd.op_type == "del_doc",
			"unsupported persistence operation")
		if cmd.op_type == "$set" and cmd.field_str == "dat" then
			-- 同一文档没有穿插删除时，前一份整包或局部 patch 已被后一份整包完整覆盖。
			if full[cmd.key] then result[full[cmd.key]] = false end
			if patch_idx[cmd.key] then
				result[patch_idx[cmd.key]] = false
				patch_idx[cmd.key] = nil
			end
			full[cmd.key] = #result + 1
			result[#result + 1] = cmd
		elseif cmd.op_type == "patch" then
			-- 连续对同一文档的局部 patch 合并成单条原子更新，减少写放大和网络包数。
			if patch_idx[cmd.key] then
				result[patch_idx[cmd.key]] = merge_patch(result[patch_idx[cmd.key]], cmd)
			else
				full[cmd.key] = nil
				patch_idx[cmd.key] = #result + 1
				result[#result + 1] = cmd
			end
		else
			full[cmd.key] = nil
			patch_idx[cmd.key] = nil
			result[#result + 1] = cmd
		end
	end
	local out = {}
	for _, cmd in ipairs(result) do
		if cmd then out[#out + 1] = cmd end
	end
	return out
end

function M.operation(cmd)
	if cmd.op_type == "del_doc" then
		return "delete", {q = {_id = cmd.key}, limit = 1}
	end
	if cmd.op_type == "patch" then
		local u = {}
		if cmd.set_fields and next(cmd.set_fields) then
			u["$set"] = cmd.set_fields
		end
		if cmd.unset_fields and next(cmd.unset_fields) then
			u["$unset"] = cmd.unset_fields
		end
		assert(next(u) ~= nil, "empty patch operation")
		return "update", {
			q = {_id = cmd.key},
			u = u,
			upsert = u["$set"] ~= nil,
			multi = false,
		}
	end
	assert(type(cmd.field_str) == "string" and cmd.field_str ~= "", "missing update field")
	local value = cmd.value
	if cmd.op_type == "$unset" then value = "" end
	return "update", {
		q = {_id = cmd.key},
		u = {[cmd.op_type] = {[cmd.field_str] = value}},
		upsert = cmd.op_type == "$set",
		multi = false,
	}
end

return M
