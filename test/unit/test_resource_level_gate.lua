-- Exercise the real resource-land march handler without starting a server.
local T = {}
local function fixture()
    local f = {info = {cfg_id=110, x=5, y=6, owner_id=0, pending_owner=0, troop_idx=0, remain=1},
        config = {Id=110, OpenCond={level=10}}, notices = {}}
    local user = {get_user_id=function() return 7 end, has_birth_pos=function() return true end,
        get_birth_x=function() return 0 end, get_birth_y=function() return 0 end,
        get_level=function() return 1 end}
    local troop = {has_hero=function() return true end, get_troop_idx=function() return 1 end,
        get_troop_state=function() return 0 end, get_march_state=function() return 0 end}
    local sky = {localname=function() return '.world' end,
        call=function(_,_,cmd,...)
            if cmd == 'res_land_info' then return f.info end
            if cmd == 'land_hostile' then return false end
            if cmd == 'find_march_path' then error('PATH_REACHED', 0) end
            error('unexpected world call: '..cmd)
        end}
    local shared = {require=function(name) if name=='skynet' then return sky end; return require(name) end,
        CONST={MARCH_STATE={MOVING=1,ARRIVED=2},EVENT={ON_USER_LOGIN=1},res_land_xy=function() return 5,6 end},
        DATA_COMMON={TARGET_TYPE={RETURN_CITY=1,ATTACK_MONSTER=2,OCCUPY_RES_LAND=3,MOVE=4,ATTACK_CITY=5,REDEPLOY=6},
            TROOP_STATE={SIEGE=4},get_res_land_conf=function() return f.config end},
        SYSTEM_OPEN={is_cond_ok=function() error('unexpected level gate') end},
        USER_MGR={get_user_by_fd=function() return user end,tell_me=function(_,notice) f.notices[#f.notices+1]=notice end},
        TROOP_MGR={get_troop=function() return troop end}, TIME={now=function() return 100 end},
        EVENT={listen=function() end},for_maker={}}
    local env=setmetatable({}, {__index=function(_,k) return shared[k] or _G[k] end})
    assert(loadfile('logic/game/service/agent/module/march/mgr.lua','t',env))()
    env.__init__()
    f.dispatch=function() return pcall(shared.for_maker.c2s_march, 1, {troopIdx=1,targetType=3,targetId=123}) end
    return f
end
function T.low_level_user_reaches_pathfinding_for_high_level_land()
    local f=fixture(); local ok,err=f.dispatch()
    assert(not ok and err=='PATH_REACHED', 'low level must reach pathfinding: '..tostring(err))
    assert(#f.notices==0)
end
function T.invalid_resource_config_still_blocks_dispatch()
    local f=fixture(); f.config=nil; local ok=f.dispatch()
    assert(ok and #f.notices==1, 'missing resource configuration must be rejected')
end
function T.city_coverage_and_allied_land_still_block_dispatch()
    local f=fixture(); f.info.covered=true; assert(f.dispatch() and #f.notices==1)
    f=fixture(); f.info.owner_id=8; assert(f.dispatch() and #f.notices==1)
end
return T
