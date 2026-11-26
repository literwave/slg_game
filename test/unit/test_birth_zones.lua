local zones = require "birth_zones"

local function campaign_allocation()
    local campaign = dofile("res/map/campaign-map.lua")
    local resources = dofile("res/map/mapRes_0.lua")
    local terrain = dofile("res/map/terrain.lua")
    local blocked, held = {}, {}
    for _, cell in ipairs(terrain.blockedCells) do blocked[cell+1] = true end
    local map = {
        get_width = function() return resources.w end, get_height = function() return resources.h end,
        is_birth_cell = function(_, idx) return not blocked[idx] end,
        is_block = function(_, idx) return blocked[idx] end,
        hold_starting_city = function(_, idx)
            assert(not blocked[idx]); if held[idx] then return false end
            held[idx] = true; return true
        end,
    }
    local index = zones.build(campaign, resources.emptyCells, map)
    assert(#index.offers == 6)
    for _, offer in ipairs(index.offers) do
        assert(offer.name and offer.route)
        for attempt = 1, 12 do
            local cell = assert(zones.allocate(index, offer.key, map)) - 1
            local runs = campaign.regionRows[cell // resources.w + 1]
            for edge = 1, #runs, 2 do
                if cell % resources.w < runs[edge] then assert(runs[edge+1] + 1 == offer.key); break end
            end
        end
    end
    map.hold_starting_city = function() return false end
    assert(select(2, zones.allocate(index, 1, map)) == 3)
    assert(select(2, zones.allocate(index, nil, map)) == 2)
end

local function create_with_selected_zone()
    local offers = {{key=4, name="益州"}}
    local calls, replies, snapshots = 0, {}, {}
    local user = {sex=0}
    function user:get_sex() return self.sex end
    function user:set_sex(value) self.sex=value end
    function user:get_name() return self.name end
    function user:set_name(value) self.name=value end
    function user:set_birth_pos(x,y) self.pos={x=x,y=y} end
    function user:get_city_pos_pto() return self.pos end
    function user:get_client_pto_info() return {name=""} end
    function user:sync_city_pos() end
    local sky = {timeout=function() end, call=function(_, _, command, key)
        if command=="birth_zones" then return offers end
        assert(command=="alloc_birth_pos"); calls=calls+1
        if key==4 then return {x=200,y=301} end
        return nil,3
    end}
    local env = setmetatable({require=function() return sky end, for_maker={},
        for_caller={s2c_user_create=function(_, value) replies[#replies+1]=value end,
            s2c_user_base_info=function(_, value) snapshots[#snapshots+1]=value end},
        EVENT={register=function() end}, CONST={SEX_NONE=0,SEX_MAN=1,SEX_WOMAN=2,
            USER_NAME_MAX_LEN=8,EVENT={},USER_HEART_BEAT_CHECK_INTERVAL=1},
        USER_MGR={get_user_by_fd=function() return user end}}, {__index=_G})
    assert(loadfile("logic/game/service/agent/module/user/mgr.lua", "t", env))()
    env.sync_city_aoi=function() end
    env.__init__()
    env.for_maker.c2s_user_base_info(1)
    assert(snapshots[1].birthZones==offers)
    local create=env.for_maker.c2s_user_create
    create(1,{name="甲",sex=1}); assert(replies[1].result==2 and calls==0)
    create(1,{name="甲",sex=1,birthZone=3}); assert(replies[2].result==3 and user.sex==0 and not user.pos)
    create(1,{name="甲",sex=1,birthZone=4}); assert(replies[3].cityPos.x==200 and user.pos.y==301)
    create(1,{name="乙",sex=2,birthZone=3}); assert(replies[4].name=="甲" and replies[4].cityPos.y==301 and calls==2)
end

return {campaign_allocation=campaign_allocation, create_with_selected_zone=create_with_selected_zone}
