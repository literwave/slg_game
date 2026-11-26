-- Exercise production map initialization/allocation and land validation together.
local T = {}
local function load_module(path, shared)
    local env = setmetatable({}, {__index=function(_, key)
        local value = shared[key]
        if value ~= nil then return value end
        return _G[key]
    end})
    assert(loadfile(path, "t", env))()
    return env
end

local function fixture()
    local C = load_module("logic/define/const.lua", {})
    C.MAP_SIDE = 12
    local base = setmetatable({CONST=C}, {__index=_G})
    assert(loadfile("logic/base/common_class.lua", "t", base))()
    assert(loadfile("logic/base/class.lua", "t", base))()
    local bitset = load_module("logic/game/service/world/module/bit_set/base.lua", base)
    base.Import = function() return bitset end
    assert(loadfile("logic/game/service/world/module/map/base.lua", "t", base))()
    local entries = {{x=5,y=5},{x=0,y=0}}
    local city = {id=100,x=8,y=5,radius=1,attackEntrances=entries}
    local cells, rows = {}, {}
    for cell=0,142 do cells[#cells+1]=cell end
    for row=1,12 do rows[row]={12,0} end
    local siege = setmetatable({placements=function() return {city} end}, {__index=require "city_siege"})
    local f = {timers=0,writes=0}
    local sky = {getenv=function() return nil end, timeout=function() f.timers=f.timers+1 end}
    local S = {
        CONST=C, MAP_BASE=base, LOG={_debug=function() end},
        dofile=function(path) assert(path=="../config/map_legacy.lua"); return {} end,
        MONGO_SLAVE={COL={}, common_load_tbl=function() return {} end, common_load_single=function() end},
        DATA_COMMON={CITY_TYPE={}, get_city_configs=function() return {} end,
            get_res_land_tbl=function() return {} end, get_res_land_conf=function() end,
            get_value_by_key=function() return 30 end},
        ENCOUNTER_MGR={alliance_of={}}, TIME={os_bj_sec=function() return 1000 end},
        ORM={new=function(_, data) return data end, bind=function() f.writes=f.writes+1 end, touch=function() end},
        AOI_MGR={upsert_land=function() end},
        require=function(name)
            if name=="skynet" then return sky end
            if name=="city_siege" then return siege end
            if name=="world_map_package" then return {
                load=function() return {width=12,height=12,mapRevision="test"},
                    {w=12,h=12,list={},emptyCells=cells}, {blockedCells={143}},
                    {regions={{id=0,tier=0,name='A'}},gates={},regionRows=rows} end,
                binding=function() end,
            } end
            return require(name)
        end,
    }
    local m=load_module("logic/game/service/world/module/map/mgr.lua", S)
    m.init()
    S.MAP_MGR=m
    f.map, f.land, f.const, f.entries, f.city=m, load_module("logic/game/service/world/module/land/mgr.lua", S), C, entries, city
    return f
end

local function covers_entry(f, x, y)
    for _, entry in ipairs(f.entries) do
        if math.abs(x-entry.x)<=1 and math.abs(y-entry.y)<=1 then return true end
    end
    return false
end

function T.birth_allocation_cannot_cover_an_entrance_including_diagonals_and_map_edges()
    local f=fixture()
    local count=0
    local positions={}
    for idx=1,144 do if f.map.get_map():is_birth_cell(idx) then count=count+1 end end
    assert(count==144-1-9-4, "reserve only the entrance footprint exclusion and existing terrain")
    while true do
        local pos=f.map.alloc_birth_pos(1)
        if not pos then break end
        assert(not covers_entry(f,pos.x,pos.y), "city footprint covers a fixed entrance")
        for _, prior in ipairs(positions) do
            assert(math.abs(prior.x-pos.x)>2 or math.abs(prior.y-pos.y)>2)
        end
        positions[#positions+1]=pos
    end
    assert(#positions>0)
    assert(select(2,f.map.alloc_birth_pos(1))==3)
    assert(select(2,f.map.alloc_birth_pos(0))==2)
    assert(select(2,f.map.alloc_birth_pos(7))==2)
    assert(not f.map.is_attack_entrance(-1,1), "out of bounds coordinates must not alias an entrance")
end

function T.relocation_refuses_every_overlapping_center_without_releasing_the_old_city()
    local f=fixture()
    local map=f.map.get_map()
    local old=f.map.idx_of_pos(10,9)
    assert(map:hold_birth_idx(old))
    for _, entry in ipairs(f.entries) do
        for dy=-1,1 do for dx=-1,1 do
            local x,y=entry.x+dx,entry.y+dy
            if x>=0 and y>=0 then
                assert(not f.map.relocate_birth(10,9,x,y))
                assert(not map:hold_birth_idx(old), "failed move must retain the old city")
            end
        end end
    end
    assert(f.map.relocate_birth(10,9,7,7), "a nearby non-overlapping center remains valid")
    assert(map:hold_birth_idx(old), "successful move releases the old city")
end

function T.wild_allocation_never_occupies_a_fixed_entrance()
    local f=fixture()
    local count=0
    while true do
        local idx=f.map.alloc_wild_idx()
        if not idx then break end
        local pos=f.map.pos_of_idx(idx)
        assert(not f.map.is_attack_entrance(pos.x,pos.y))
        count=count+1
    end
    assert(count>0)
end

function T.ordinary_land_queries_and_occupation_reject_entrances_without_side_effects()
    local f=fixture()
    for _, entry in ipairs(f.entries) do
        local entity=f.const.ENTITY_ID.RES_LAND+f.const.res_land_cell(entry.x,entry.y)
        assert(not f.land.info(entity))
        assert(not f.land.occupy(entity,7,1))
    end
    assert(f.timers==0 and f.writes==0 and next(f.land.owned)==nil)
    local adjacent=f.const.ENTITY_ID.RES_LAND+f.const.res_land_cell(4,5)
    assert(f.land.info(adjacent), "adjacent ordinary land is not an entrance")
    local _,held,finish=f.land.occupy(adjacent,7,1)
    assert(held and finish==1030 and f.timers==1 and f.writes==1)
end

function T.reserved_entrances_remain_walkable_and_exact_siege_destinations()
    local f=fixture()
    for _, entry in ipairs(f.entries) do
        assert(not f.map.is_block(f.map.idx_of_pos(entry.x,entry.y)))
        local origin=entry.x==0 and 1 or entry.x-1
        local path=assert(f.map.find_city_approach(7,origin,entry.y,f.city,entry.x,entry.y))
        assert(path[#path]._x==entry.x and path[#path]._y==entry.y)
    end
end

return T
