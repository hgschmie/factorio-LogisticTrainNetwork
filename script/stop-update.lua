--[[ Copyright (c) 2017 Optera
 * Part of Logistics Train Network
 *
 * See LICENSE.md in the project directory for license information.
--]]

local tools = require('script.tools')
local schedule = require('script.schedule')

---@type table<string, fun(signal: Signal, state: ltn.SignalState)>
local LTN_SIGNALS = {
    [ISDEPOT] = function(signal, state) if signal.count > 0 then state.is_depot = true end end,
    [DEPOT_PRIORITY] = function(signal, state) state.depot_priority = signal.count end,
    [ISFUEL_STATION] = function(signal, state) if signal.count > 0 then state.is_fuel_station = true end end,
    [NETWORKID] = function(signal, state) state.network_id = signal.count end,
    [MINTRAINLENGTH] = function(signal, state) if signal.count > 0 then state.min_carriages = signal.count end end,
    [MAXTRAINLENGTH] = function(signal, state) if signal.count > 0 then state.max_carriages = signal.count end end,
    [MAXTRAINS] = function(signal, state) if signal.count > 0 then state.max_trains = signal.count end end,
    [REQUESTED_THRESHOLD] = function(signal, state) state.requesting_threshold = math.abs(signal.count) end,
    [REQUESTED_STACK_THRESHOLD] = function(signal, state) state.requesting_threshold_stacks = math.abs(signal.count) end,
    [REQUESTED_PRIORITY] = function(signal, state) state.requester_priority = signal.count end,
    [NOWARN] = function(signal, state) if signal.count > 0 then state.no_warnings = true end end,
    [PROVIDED_THRESHOLD] = function(signal, state) state.providing_threshold = math.abs(signal.count) end,
    [PROVIDED_STACK_THRESHOLD] = function(signal, state) state.providing_threshold_stacks = math.abs(signal.count) end,
    [PROVIDED_PRIORITY] = function(signal, state) state.provider_priority = signal.count end,
    [LOCKEDSLOTS] = function(signal, state) if signal.count > 0 then state.locked_slots = signal.count end end,
}

---@enum ltn.StationType
station_type = {
    station = 1,
    depot = 2,
    fuel_stop = 3,
}

---@param station ltn.TrainStop|ltn.SignalState
---@return ltn.StationType station_type The station type
function GetStationType(station)
    if station.is_depot then return station_type.depot end
    if station.is_fuel_station then return station_type.fuel_stop end
    return station_type.station
end

--- return true if stop, output, lamp are on same logic network
---@param checkStop ltn.TrainStop
---@return boolean True if short circuit detected
local function detectShortCircuit(checkStop)
    ---@type table<uint32, uint64>
    local networks = {}

    for _, entity in pairs { checkStop.entity, checkStop.output, checkStop.input } do
        local entity_wires = entity.get_wire_connectors(false)
        for _, wire_connector in pairs(entity_wires) do
            if wire_connector.connection_count > 0 then
                if networks[wire_connector.network_id] then return true end
                networks[wire_connector.network_id] = entity.unit_number
            end
        end
    end

    return false
end

---@type LuaCustomTable<string, LuaItemPrototype>?
local fuel_prototypes_cache

--- Prototypes are immutable during play; this cache is rebuilt lazily after loading a save.
---@return LuaCustomTable<string, LuaItemPrototype>
local function get_fuel_prototypes()
    if not fuel_prototypes_cache then
        fuel_prototypes_cache = prototypes.get_item_filtered {
            { filter = 'fuel', },
        }
    end
    return fuel_prototypes_cache
end

-- update stop input signals
---@param stopID integer
---@param stop ltn.TrainStop
function UpdateStop(stopID, stop)
    local dispatcher = tools.getDispatcher()
    local logisticTrainStops = tools.getAllStops()

    dispatcher.Requests_by_Stop[stopID] = nil

    -- remove invalid stops
    if not (stop and tools.isStopConsistent(stop)) then
        tools.printmsg(1, function()
            return { 'ltn-message.error-invalid-stop', stopID }
        end)

        tools.log(5, 'UpdateStop', 'Removing invalid stop: [%d]', function()
            return stopID
        end)

        RemoveStop(stopID)
        return
    end

    -- remove invalid trains
    if stop.parked_train and not stop.parked_train.valid then
        if logisticTrainStops[stopID] then
            logisticTrainStops[stopID].parked_train = nil
            logisticTrainStops[stopID].parked_train_id = nil
        end
    end

    -- remove invalid active_deliveries
    -- shouldn't be necessary
    for i = #stop.active_deliveries, 1, -1 do
        if not dispatcher.Deliveries[stop.active_deliveries[i]] then
            table.remove(stop.active_deliveries, i)

            tools.printmsg(1, function()
                return { 'ltn-message.error-invalid-delivery', stop.entity.backer_name }
            end)

            tools.log(5, 'UpdateStop', "(UpdateStop) Removing invalid delivery from stop '%s': %s", function()
                return stop.entity.backer_name, tostring(stop.active_deliveries[i])
            end)
        end
    end

    -- reset stop parameters in case something goes wrong
    stop.min_carriages = 0
    stop.max_carriages = 0
    stop.max_trains = 0
    stop.requesting_threshold = LtnSettings.min_requested
    stop.requester_priority = 0
    stop.no_warnings = false
    stop.providing_threshold = LtnSettings.min_provided
    stop.provider_priority = 0
    stop.locked_slots = 0
    stop.depot_priority = 0
    stop.fuel_signals = stop.fuel_signals or {}

    -- skip short circuited stops
    if detectShortCircuit(stop) then
        stop.error_code = 1
        tools.reduceAvailableCapacity(stop.parked_train_id)

        setLamp(stop, ErrorCodes[stop.error_code], 1)

        tools.log(5, 'UpdateStop', 'Short circuit error: %s', function()
            return stop.entity.backer_name
        end)

        return
    end

    -- also fix up the stop entity itself, in case someone meddled with it
    local disabled = tools.updateTrainStopSettings(stop)

    -- skip deactivated stops
    if disabled then
        stop.error_code = 1
        tools.reduceAvailableCapacity(stop.parked_train_id)

        setLamp(stop, ErrorCodes[stop.error_code], 1)

        tools.log(5, 'UpdateStop', 'Circuit deactivated stop: %s', function()
            return stop.entity.backer_name
        end)

        return
    end

    local signals = stop.input.get_signals(defines.wire_connector_id.circuit_red, defines.wire_connector_id.circuit_green)
    if not signals then return end -- either lamp and lampctrl are not connected or lampctrl has no output signal

    -- initialize control signal values to defaults

    local ltn_state = {
        is_depot = false,
        is_fuel_station = false,
        depot_priority = 0,
        ---@diagnostic disable-next-line: assign-type-mismatch
        network_id = nil, -- marker that network was not set by virtual signal
        min_carriages = 0,
        max_carriages = 0,
        max_trains = 0,
        requesting_threshold = LtnSettings.min_requested,
        requesting_threshold_stacks = 0,
        requester_priority = 0,
        no_warnings = false,
        providing_threshold = LtnSettings.min_provided,
        providing_threshold_stacks = 0,
        provider_priority = 0,
        locked_slots = 0,
        fuel_signals = {},
    } --[[@as ltn.SignalState]]

    ---@type table<SignalID, uint32>
    local signals_filtered = {}

    for _, v in pairs(signals) do
        local signal_name = v.signal.name
        local signal_type = v.signal.type or 'item'
        if signal_type == 'virtual' and LTN_SIGNALS[signal_name] then
            LTN_SIGNALS[signal_name](v, ltn_state)
        elseif (signal_type == 'item' or signal_type == 'fluid') then
            signals_filtered[v.signal] = v.count
        end
    end

    if not ltn_state.network_id then
        ltn_state.network_id = LtnSettings.default_network

        tools.printmsg(3, function()
            return { 'ltn-message.stop-uses-default-network', tools.richTextForStop(stop.entity) or stop.entity.backer_name }
        end)
    end

    local network_id_string

    local new_state = GetStationType(ltn_state)
    local current_state = GetStationType(stop)

    -- Clean up the old role before updating the station and its lamp.
    if new_state ~= current_state then
        if current_state == station_type.depot then
            tools.removeStop(tools.getDepots(), stopID)
            tools.reduceAvailableCapacity(stop.parked_train_id)
        elseif current_state == station_type.fuel_stop then
            tools.removeStop(tools.getFuelStations(), stopID)
        end

        -- Toggling the depot signal during rewiring must leave the train parked.
        local depot_toggle = (current_state == station_type.depot and new_state == station_type.station)
            or (current_state == station_type.station and new_state == station_type.depot)

        -- For other type changes, finish departure bookkeeping under the old role.
        local train = stop.parked_train
        if not depot_toggle and train and train.valid and schedule.hasSchedule(train) then
            -- A stop changing roles does not put a personal train under LTN control.
            local known_train = tools.findKnownTrain(train.id)
            local delivery = dispatcher.Deliveries[train.id]
            if known_train or delivery then
                local network_id = (known_train and known_train.current_network_id) or (delivery and delivery.network_id)
                local depot = schedule.selectDepot(train, network_id)
                schedule:resetSchedule(train, depot, true)
                TrainLeaves(train.id)
                -- Requester departure handling can reset or clear the schedule.
                if schedule.hasSchedule(train) then
                    train.go_to_station(1)
                end
            end
        end
    end

    -- Arrival handling below must see the new role and network when a depot is re-enabled.
    stop.is_depot = ltn_state.is_depot
    stop.is_fuel_station = ltn_state.is_fuel_station
    stop.network_id = ltn_state.network_id
    stop.min_carriages = ltn_state.min_carriages
    stop.max_carriages = ltn_state.max_carriages
    stop.max_trains = ltn_state.max_trains

    --update lamp colors when error_code or is_depot changed state
    if stop.error_code ~= 0 or new_state ~= current_state then
        stop.error_code = 0 -- we are error free here

        if new_state == station_type.station then
            if #stop.active_deliveries > 0 then
                if stop.parked_train_id and stop.parked_train and stop.parked_train.valid then
                    setLamp(stop, 'blue', #stop.active_deliveries)
                else
                    setLamp(stop, 'yellow', #stop.active_deliveries)
                end
            else
                setLamp(stop, 'green', 1)
            end
        elseif new_state == station_type.depot then
            if stop.parked_train_id and stop.parked_train and stop.parked_train.valid then
                if dispatcher.Deliveries[stop.parked_train_id] then
                    setLamp(stop, 'yellow', 1)
                else
                    setLamp(stop, 'blue', 1)
                end
            else
                setLamp(stop, 'green', 1)
            end
        elseif new_state == station_type.fuel_stop then
            if stop.parked_train_id and stop.parked_train and stop.parked_train.valid then
                setLamp(stop, 'blue', 1)
            elseif #stop.fuel_signals > 0 then
                setLamp(stop, 'cyan', 1)
            else
                stop.error_code = 3
                setLamp(stop, ErrorCodes[stop.error_code], 3)
            end
        else
            -- unknown station type
            setLamp(stop, 'red', 1)
        end
    end

    -- check if it's a depot
    if new_state == station_type.depot then
        -- ----------------------------------------------------------------------------------------
        -- Depot Operations
        -- ----------------------------------------------------------------------------------------

        stop.depot_priority = ltn_state.depot_priority

        tools.updateStopList(stop, tools.getDepots(), ltn_state.network_id)

        -- add parked train to available trains
        if stop.parked_train_id and stop.parked_train and stop.parked_train.valid then
            if dispatcher.Deliveries[stop.parked_train_id] then
                tools.log(5, 'UpdateStop', '%s {%s}, depot priority: %d, assigned train.id: %d', function()
                    network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                    return stop.entity.backer_name, network_id_string, ltn_state.depot_priority, stop.parked_train_id
                end)
            else
                local train_info = tools.isTrainAvailable(stop.parked_train_id)
                if not train_info then
                    -- full arrival handling in case ltn-depot signal was turned on with an already parked train
                    TrainArrives(stop.parked_train)
                else
                    -- update properties from depot
                    train_info.network_id = ltn_state.network_id
                    train_info.depot_priority = ltn_state.depot_priority
                end
                tools.log(5, 'UpdateStop', '%s {%s}, depot priority: %d, available train.id: %d', function()
                    network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                    return stop.entity.backer_name, network_id_string, ltn_state.depot_priority, stop.parked_train_id
                end)
            end
        else
            tools.log(5, 'UpdateStop', '%s {%s}, depot priority: %d, no available train', function()
                network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                return stop.entity.backer_name, network_id_string, ltn_state.depot_priority
            end)
        end
    elseif new_state == station_type.fuel_stop then
        -- ----------------------------------------------------------------------------------------
        -- Refuel operations
        -- ----------------------------------------------------------------------------------------

        local fuel_prototypes = get_fuel_prototypes()

        ---@type CircuitCondition[]
        local fuel_signals = {}

        for signal, count in pairs(signals_filtered) do
            if (signal.type or 'item') == 'item' and fuel_prototypes[signal.name] then
                fuel_signals[#fuel_signals + 1] = {
                    first_signal = {
                        name = signal.name,
                        type = 'item',
                        quality = signal.quality or 'normal',
                    },
                    comparator = '<=',
                    constant = math.abs(count)
                }
            end
        end

        stop.fuel_signals = fuel_signals

        if #fuel_signals == 0 then
            stop.error_code = 3
            setLamp(stop, ErrorCodes[stop.error_code], 3)
        end

        tools.updateStopList(stop, tools.getFuelStations(), ltn_state.network_id)
    elseif new_state == station_type.station then
        -- ----------------------------------------------------------------------------------------
        -- Provider / Requester operations
        -- ----------------------------------------------------------------------------------------

        -- check if the name is unique
        tools.reduceAvailableCapacity(stop.parked_train_id)

        for signal, count in pairs(signals_filtered) do
            local signal_type = signal.type or 'item'
            local signal_name = signal.name
            local item = tools.createItemIdentifier(signal)

            -- Only deliveries still active at this stop can affect its supply or demand.
            for _, trainID in pairs(stop.active_deliveries) do
                local delivery = dispatcher.Deliveries[trainID]
                local deliverycount = delivery and delivery.shipment[item]
                if delivery and deliverycount then
                    if stop.parked_train and stop.parked_train_id == trainID then
                        -- calculate items +- train inventory
                        local traincount = 0

                        if not LtnSettings.requester_ignores_trains then
                            if signal_type == 'fluid' then
                                traincount = math.floor(stop.parked_train.get_fluid_count(signal_name))
                            else
                                traincount = stop.parked_train.get_item_count {
                                    name = signal_name,
                                    quality = signal.quality or 'normal',
                                }
                            end
                        end

                        if delivery.to_id == stop.entity.unit_number then
                            local newcount = count + traincount
                            if newcount > 0 then newcount = 0 end --make sure we don't turn it into a provider
                            tools.log(5, 'UpdateStop', '%s {%s} updating requested count with train %d inventory: %s %d+%d=%d', function()
                                network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                                return stop.entity.backer_name, network_id_string, trainID, item, count, traincount, newcount
                            end)
                            count = newcount
                        elseif delivery.from_id == stop.entity.unit_number then
                            if traincount <= deliverycount then
                                local newcount = count - (deliverycount - traincount)
                                if newcount < 0 then newcount = 0 end --make sure we don't turn it into a request

                                tools.log(5, 'UpdateStop', '%s {%s} updating provided count with train %d inventory: %s %d-%d=%d', function()
                                    network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                                    return stop.entity.backer_name, network_id_string, trainID, item, count, deliverycount - traincount, newcount
                                end)

                                count = newcount
                            else --train loaded more than delivery
                                tools.log(5, 'UpdateStop', '%s {%s} updating delivery count with overloaded train %d inventory: %s %d', function()
                                    network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                                    return stop.entity.backer_name, network_id_string, trainID, item, traincount
                                end)

                                -- update delivery to new size
                                dispatcher.Deliveries[trainID].shipment[item] = traincount
                            end
                        end
                    else
                        -- calculate items +- deliveries
                        if delivery.to_id == stop.entity.unit_number then
                            local newcount = count + deliverycount
                            if newcount > 0 then newcount = 0 end --make sure we don't turn it into a provider

                            tools.log(5, 'UpdateStop', '%s {%s} updating requested count with delivery: %s %d+%d=%d', function()
                                network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                                return stop.entity.backer_name, network_id_string, item, count, deliverycount, newcount
                            end)

                            count = newcount
                        elseif delivery.from_id == stop.entity.unit_number and not delivery.pickupDone then
                            local newcount = count - deliverycount
                            if newcount < 0 then newcount = 0 end --make sure we don't turn it into a request
                            tools.log(5, 'UpdateStop', '%s {%s} updating provided count with delivery: %s %d-%d=%d', function()
                                network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                                return stop.entity.backer_name, network_id_string, item, count, deliverycount, newcount
                            end)
                            count = newcount
                        end
                    end
                end
            end -- for delivery

            local useProvideStackThreshold = false
            local useRequestStackThreshold = false
            local stack_count = 0

            if signal_type == 'item' then
                useProvideStackThreshold = ltn_state.providing_threshold_stacks > 0
                useRequestStackThreshold = ltn_state.requesting_threshold_stacks > 0

                if prototypes.item[signal_name] then
                    stack_count = count / prototypes.item[signal_name].stack_size
                end
            end

            -- update Dispatcher Storage
            -- Providers are used when above Provider Threshold
            -- Requests are handled when above Requester Threshold
            if (useProvideStackThreshold and stack_count >= ltn_state.providing_threshold_stacks) or
                (not useProvideStackThreshold and count >= ltn_state.providing_threshold) then
                dispatcher.Provided[item] = dispatcher.Provided[item] or {}
                dispatcher.Provided[item][stopID] = count
                dispatcher.Provided_by_Stop[stopID] = dispatcher.Provided_by_Stop[stopID] or {}
                dispatcher.Provided_by_Stop[stopID][item] = count
                tools.log(5, 'UpdateStop', '%s {%s} provides %s %d(%d) stacks: %d(%d), priority: %d, min length: %d, max length: %d, trains en route: %s',
                    function()
                        local trainsEnRoute = table.concat(stop.active_deliveries, ', ')
                        network_id_string = network_id_string or tools.networkList(ltn_state.network_id)

                        return stop.entity.backer_name, network_id_string, item, count, ltn_state.providing_threshold, stack_count,
                            ltn_state.providing_threshold_stacks, ltn_state.provider_priority, ltn_state.min_carriages, ltn_state.max_carriages, trainsEnRoute
                    end)
            elseif (useRequestStackThreshold and stack_count * -1 >= ltn_state.requesting_threshold_stacks) or
                (not useRequestStackThreshold and count * -1 >= ltn_state.requesting_threshold) then
                count = count * -1
                local ageIndex = item .. ',' .. stopID
                dispatcher.RequestAge[ageIndex] = dispatcher.RequestAge[ageIndex] or game.tick
                dispatcher.Requests[#dispatcher.Requests + 1] = {
                    age = dispatcher.RequestAge[ageIndex],
                    stopID = stopID,
                    priority = ltn_state.requester_priority,
                    item = item,
                    count = count
                }

                dispatcher.Requests_by_Stop[stopID] = dispatcher.Requests_by_Stop[stopID] or {}
                dispatcher.Requests_by_Stop[stopID][item] = count
                tools.log(5, 'UpdateStop',
                    '%s {%s} requests %s %d(%d) stacks: %d(%d), priority: %d, min length: %d, max length: %d, age: %d/%d, trains en route: %s', function()
                        local trainsEnRoute = table.concat(stop.active_deliveries, ', ')
                        network_id_string = network_id_string or tools.networkList(ltn_state.network_id)
                        return stop.entity.backer_name, network_id_string, item, count, ltn_state.requesting_threshold, stack_count * -1,
                            ltn_state.requesting_threshold_stacks, ltn_state.requester_priority, ltn_state.min_carriages, ltn_state.max_carriages,
                            dispatcher.RequestAge[ageIndex], game.tick, trainsEnRoute
                    end)
            end
        end -- for circuitValues

        stop.providing_threshold = ltn_state.providing_threshold
        stop.providing_threshold_stacks = ltn_state.providing_threshold_stacks
        stop.provider_priority = ltn_state.provider_priority
        stop.requesting_threshold = ltn_state.requesting_threshold
        stop.requesting_threshold_stacks = ltn_state.requesting_threshold_stacks
        stop.requester_priority = ltn_state.requester_priority
        stop.locked_slots = ltn_state.locked_slots
        stop.no_warnings = ltn_state.no_warnings
    end
end

---@param train_stop ltn.TrainStop
---@param color string
---@param count integer
function setLamp(train_stop, color, count)
    -- skip invalid stops and colors
    if not (train_stop and train_stop.lamp_control.valid and ColorLookup[color]) then return false end

    local lampctrl_control = assert(train_stop.lamp_control.get_or_create_control_behavior()) --[[@as LuaConstantCombinatorControlBehavior ]]
    local section = lampctrl_control.get_section(1) or assert(lampctrl_control.add_section())

    section.set_slot(1, {
        value = {
            type = 'virtual',
            name = ColorLookup[color],
            quality = 'normal',
        },
        min = count,
    })

    return true
end

---@param train_stop ltn.TrainStop
---@return LogisticFilter?
function getLamp(train_stop)
    if not (train_stop and train_stop.lamp_control.valid) then return nil end

    local lampctrl_control = assert(train_stop.lamp_control.get_or_create_control_behavior()) --[[@as LuaConstantCombinatorControlBehavior ]]
    local section = lampctrl_control.get_section(1) or assert(lampctrl_control.add_section())
    return section.filters[1]
end

---@param train_stop ltn.TrainStop
---@param ignore_existing_cargo boolean?
function UpdateStopOutput(train_stop, ignore_existing_cargo)
    -- skip invalid stop outputs
    if not tools.isStopConsistent(train_stop) then return end

    -- reset output signal

    local outputControl = assert(train_stop.output.get_or_create_control_behavior()) --[[@as LuaConstantCombinatorControlBehavior ]]
    local section = outputControl.get_section(1) or assert(outputControl.add_section())
    section.filters = {}

    local train = train_stop.parked_train

    if not (train and train.valid) then return end

    -- create train virtual signals

    -- get train composition
    local carriages = train.carriages

    ---@type table<string, integer>
    local encoded_positions = {}

    local start = 1
    local stop = #carriages < 32 and #carriages or 31
    local inc = 1

    if not train_stop.parked_train_faces_stop then --train faces backwards >> iterate backwards
        start = stop
        stop = 1
        inc = -1
    end

    local bit = 1
    for i = start, stop, inc do
        local carriage = carriages[i]
        ---@cast carriage -?
        local carriage_type = carriage.type
        if carriage_type == 'infinity-cargo-wagon' then carriage_type = 'cargo-wagon' end
        for _, signal in pairs { string.format('ltn-position-any-%s', carriage_type), string.format('ltn-position-%s', carriage.name) } do
            if prototypes.virtual_signal[signal] then
                encoded_positions[signal] = bit32.bor((encoded_positions[signal] or 0), bit)
            else
                tools.printmsg(1, function() return { 'ltn-message.error-invalid-position-signal', signal } end)
                tools.log(5, 'UpdateStopOutput', 'Error: signal "%s" not found!', function() return signal end)
            end
        end
        bit = bit32.lshift(bit, 1)
    end

    ---@type LogisticFilter[]
    local signals = {}

    for k, v in pairs(encoded_positions) do
        signals[#signals + 1] = { value = { type = 'virtual', name = k, quality = 'normal', }, min = v, }
    end

    -- update inventory signals

    ---@type ltn.InventoryType
    local inventory = {}
    ---@type ltn.InventoryType
    local fluidInventory = {}

    if not (ignore_existing_cargo) then
        for _, item in pairs(train.get_contents()) do
            inventory[tools.createItemIdentifier(item)] = item
        end
        for name, amount in pairs(train.get_fluid_contents()) do
            fluidInventory[tools.createFluidIdentifier(name)] = {
                name = name,
                quality = '',
                count = math.floor(amount),
            }
        end
    end

    if GetStationType(train_stop) == station_type.station then
        local dispatcher = tools.getDispatcher()
        local delivery = dispatcher.Deliveries[train.id]
        if delivery then
            if delivery.from_id == train_stop.entity.unit_number then
                for shipment, amount in pairs(delivery.shipment) do
                    -- provider
                    local value = tools.parseItemIdentifier(shipment)
                    if value then -- if a prototype was removed while train is moving, this can be nil
                        if value.type == 'item' then
                            inventory[shipment] = inventory[shipment] or {
                                name = value.name,
                                quality = value.quality,
                                count = 0,
                            } --[[@as ItemWithQualityCount ]]
                            inventory[shipment].count = inventory[shipment].count + amount
                        else
                            fluidInventory[shipment] = fluidInventory[shipment] or {
                                name = value.name,
                                quality = '',
                                count = 0,
                            } --[[@as ItemWithQualityCount ]]
                            fluidInventory[shipment].count = fluidInventory[shipment].count + amount
                        end
                    end
                end
            elseif delivery.to_id == train_stop.entity.unit_number then
                for shipment in pairs(delivery.shipment) do
                    -- requester
                    local value = tools.parseItemIdentifier(shipment)
                    if value then -- if a prototype was removed while train is moving, this can be nil
                        if value.type == 'item' then
                            inventory[shipment] = nil
                        else
                            fluidInventory[shipment] = {
                                name = value.name,
                                quality = '',
                                count = -1,
                            } --[[@as ItemWithQualityCount ]]
                        end
                    end
                end
            end
        end
    end

    -- output expected inventory contents
    for _, v in pairs(inventory) do
        signals[#signals + 1] = { value = { type = 'item', name = v.name, quality = v.quality, }, min = v.count, }
    end
    for _, v in pairs(fluidInventory) do
        signals[#signals + 1] = { value = { type = 'fluid', name = v.name, quality = 'normal', }, min = v.count, }
    end

    for idx, signal in pairs(signals) do
        section.set_slot(idx, signal)
    end
end
