-- remove lamp control signals from the red wire of the lamp

local tools = require('script.tools')

for _, station in pairs(tools.getAllStops()) do
    local lampctrl_wire_connectors = station.lamp_control.get_wire_connectors(true)
    local connector = lampctrl_wire_connectors[defines.wire_connector_id.circuit_red]
    ---@cast connector -?
    connector.disconnect_all(defines.wire_origin.script)
    connector.disconnect_all(defines.wire_origin.player)
end
