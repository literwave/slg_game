all_entity = {
	-- [entityId] = entity
}

local ENTITY_TO_MOD = {
	[DATA_COMMON.ENTITY_TYPE.CITY] = Import("../logic/game/service/world/module/entity/base.lua"),
}


function sync_to_map(oci)
	local entity_type = oci._type
	local mod = ENTITY_TO_MOD[entity_type]
	assert(mod)
	local entity = mod.cls_entity:new(oci)
	all_entity[oci._id] = entity
end