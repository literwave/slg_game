-- 本目录 Lua 的 SHA256 与地图版本。服务端记录 mapRevision，不要和旧版点位混用。
-- 配置表 ResLand、ResLandType 由 game_common 的 server/res 提供，不在此包内。

return {
    ["schemaVersion"] = 2,
    ["mapRevision"] = "e3afbaac3c0c6707cad59b20ec2bab453f9dfe43ab60ed6b8ab2308752919293",
    ["width"] = 1000,
    ["height"] = 1000,
    ["topologyVersion"] = 2,
    ["cellIdFormula"] = "y * 1000 + x",
    ["listAccess"] = "list[cellId][1]=type, list[cellId][2]=level",
    ["fixedBirthResourceCount"] = 6069,
    ["fixedBirthLevels"] = {
4,5,6
},
    ["fixedInnerResourceCount"] = 658,
    ["resourceLayoutVersion"] = 3,
    ["files"] = {
        ["campaign-map.lua"] = "7ece53139d16b03fb7c080b40f460e519eb0a6b2bd582c691abfb29c86fa297c",
        ["mapRes_0.lua"] = "eeed8113f9b7b08794e842a027786a533878c1607ec88e61d7d69cd86fc95ccd",
        ["terrain.lua"] = "c2e2c39fa833b36e710d9422af2a5784d969b999d9790906dced429c024fde8d"
    }
}
