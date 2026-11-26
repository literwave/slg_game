-- 仅离线校验入口补充，不连接数据库、不修改地图或存档。
local root, old_directory, new_directory = assert(arg[1]), assert(arg[2]), assert(arg[3])
package.path = root .. "/lualib/?.lua;" .. package.path
local reader, siege = require "world_map_package", require "city_siege"
local configs = root .. "/game_common/server/res"
local old, _, _, old_world = reader.load(old_directory, nil, configs)
local new, _, terrain, new_world = reader.load(new_directory, nil, configs)

local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end

assert(old.mapRevision ~= new.mapRevision, "migration requires different revisions")
assert(old.files["mapRes_0.lua"] == new.files["mapRes_0.lua"], "resource file changed")
assert(old.files["terrain.lua"] == new.files["terrain.lua"], "terrain file changed")
local old_meta, new_meta = siege.copy(old), siege.copy(new)
old_meta.mapRevision, new_meta.mapRevision = nil, nil
old_meta.files["campaign-map.lua"], new_meta.files["campaign-map.lua"] = nil, nil
assert(same(old_meta, new_meta), "manifest changed beyond campaign entrances")
local normalized = siege.copy(new_world)
for _, name in ipairs({"cities", "gates"}) do
    for _, row in ipairs(normalized[name]) do row.attackEntrances = nil end
    for _, row in ipairs(old_world[name]) do
        assert(row.attackEntrances == nil, "old snapshot already has attack entrances")
    end
end
assert(same(old_world, normalized), "campaign changed beyond attackEntrances")

local types = assert(loadfile(root .. "/game_common/server/enum/CityTypeEnum.lua", "t", {}))()
local city_configs = assert(loadfile(configs .. "/City.lua", "t", {}))()
local cities = siege.placements(new_world, city_configs, types, 5000000000000000, new.width)
local blocked = {}
for _, id in ipairs(terrain.blockedCells) do blocked[id] = true end
local count, points = 0, {}
for _, city in ipairs(cities) do
    for _, pos in ipairs(city.attackEntrances) do
        assert(not blocked[pos.y * new.width + pos.x], "entrance overlaps blocked terrain")
        for _, other in ipairs(cities) do
            assert(math.abs(pos.x - other.x) > other.radius or math.abs(pos.y - other.y) > other.radius,
                "entrance overlaps a city footprint")
        end
        count = count + 1
        points[#points + 1] = string.format('{"x":%d,"y":%d}', pos.x, pos.y)
    end
end

-- 只输出版本和计数，避免序列化百万格地图。
print(string.format('{"oldRevision":"%s","newRevision":"%s","width":%d,"height":%d,"cities":%d,"entrances":%d,"entranceCells":[%s]}',
    old.mapRevision, new.mapRevision, new.width, new.height, #cities, count, table.concat(points, ',')))
