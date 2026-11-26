local zones = {}

function zones.build(campaign, empty_cells, map)
	local width, height = map:get_width(), map:get_height()
	local pools, offers, regions, by_key = {}, {}, {}, {}
	for _, region in ipairs(campaign.regions) do
		regions[region.id] = region
		if region.tier == 0 then
			local key = region.id + 1
			pools[key] = {}
			by_key[key] = {key = key, name = region.name}
			offers[#offers + 1] = by_key[key]
		end
	end
	for _, gate in ipairs(campaign.gates) do
		local first, second = regions[gate.regions[1]], regions[gate.regions[2]]
		if first.tier > second.tier then first, second = second, first end
		if first.tier == 0 and second.tier == 1 then
			by_key[first.id + 1].route = gate.name .. " → " .. second.name
		end
	end
	for _, cell in ipairs(empty_cells) do
		local column, row = cell % width, cell // width
		if column > 0 and column < width - 1 and row > 0 and row < height - 1 and map:is_birth_cell(cell + 1) then
			local runs = campaign.regionRows[row + 1]
			for edge = 1, #runs, 2 do
				if column < runs[edge] then
					local pool = pools[runs[edge + 1] + 1]
					if pool then
						local clear = true
						for dy = -1, 1 do
							for dx = -1, 1 do
								if map:is_block(cell + 1 + dy * width + dx) then clear = false end
							end
						end
						if clear then pool[#pool + 1] = cell + 1 end
					end
					break
				end
			end
		end
	end
	return {pools = pools, offers = offers}
end

function zones.allocate(index, key, map)
	local pool = index.pools[key]
	if not pool then return nil, 2 end
	if #pool > 0 then
		local first = math.random(#pool)
		for step = 0, #pool - 1 do
			local idx = pool[(first - 1 + step) % #pool + 1]
			if map:hold_starting_city(idx) then return idx end
		end
	end
	return nil, 3
end

return zones
