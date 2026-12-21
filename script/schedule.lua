-----------------------------------------------------------------------
-- Manage all schedule related things
-----------------------------------------------------------------------

local util = require('util')
local tools = require('script.tools')

---@class ltn.ScheduleManager
local ScheduleManager = {}

---@class ltn.Record : SignalID
---@field provider boolean
---@field requester boolean
---@field count number

---@param wait_conditions WaitCondition[]
---@return table<string, ltn.Record>
function ScheduleManager.analyzeRecord(wait_conditions)
    local result = {}
    for _, wait_condition in pairs(wait_conditions) do
        local is_item = (wait_condition.type == 'item_count')
        local is_fluid = (wait_condition.type == 'fluid_count')
        if (is_item or is_fluid) and wait_condition.condition and wait_condition.condition.first_signal then
            local record = {
                name = assert(wait_condition.condition.first_signal.name),
                type = wait_condition.condition.first_signal.type or 'item',
                quality = wait_condition.condition.first_signal.quality or 'normal',
                provider = wait_condition.condition.comparator == '≥',
                requester = (wait_condition.condition.comparator == '=' and wait_condition.condition.constant == 0),
                count = (wait_condition.condition.constant or 0)
            }

            if record.provider or record.requester then
                local key = is_item and tools.createItemIdentifier(record) or tools.createFluidIdentifier(record.name)
                result[key] = record
            else
                tools.printmsg(1, function()
                    return { 'ltn-message.error-invalid-schedule-record', record.name, record.type, record.count }
                end)

                tools.log(1, 'analyzeRecord', 'Invalid Schedule Record: %s / %s / %d', function()
                    return record.name, record.type, record.count
                end)
            end
        end
    end
    return result
end

---@param train_schedule LuaSchedule
---@return ScheduleRecord? depot_record
---@return integer? depot_record_index
local function find_depot_record(train_schedule)
    ---@cast train_schedule.owner LuaTrain
    for i = 1, train_schedule.get_record_count(), 1 do
        local record = train_schedule.get_record { schedule_index = i }
        assert(record)
        -- return first non-temporary stop.
        if not record.temporary then return record, i end

        tools.log(1, 'find_depot_record', 'Skipping temporary stop %s when selecting depot for train %s (%d)', function()
            return record.station, tools.getTrainName(train_schedule.owner), train_schedule.owner.id
        end)
    end

    tools.log(1, 'find_depot_record', 'Could not locate a depot stop in schedule (stops: %s) for train %s (%d)', function()
        return serpent.line(train_schedule.get_records()), tools.getTrainName(train_schedule.owner), train_schedule.owner.id
    end)

    return nil, nil
end


--- Selects a depot to send the train to.
---@param train LuaTrain
---@param network_id integer? Without a known network, only retain the scheduled depot
---@return ltn.TrainStop? train_stop A depot train stop
function ScheduleManager.selectDepot(train, network_id)
    local all_depots = tools.findMatchingStops(tools.getDepots(), network_id or -1)
    if table_size(all_depots) == 0 then
        tools.log(1, 'ScheduleManager.selectDepot', 'No valid depot for train %s (%d) found!', function()
            return tools.getTrainName(train), train.id
        end)
        return nil
    end

    if not LtnSettings.reselect_depot or not network_id then
        local carriage = train.carriages[1]
        ---@cast carriage -?
        local depot_record = find_depot_record(train.get_schedule())
        if depot_record and depot_record.station then
            for _, depot in pairs(all_depots) do
                if depot.entity.backer_name == depot_record.station
                    and depot.entity.force == carriage.force then return depot end
            end
        end
    end

    -- Older deliveries have no retained network. Do not guess a different depot.
    if not network_id then return nil end

    tools.log(1, 'ScheduleManager.selectDepot', 'Reselecting depot for train %s (%d)', function()
        return tools.getTrainName(train), train.id
    end)

    -- no depot found / reselection requested

    ---@type LuaEntity[]
    local depots = {}
    for _, depot in pairs(all_depots) do
        depots[#depots + 1] = depot.entity
    end

    local path_results = game.train_manager.request_train_path {
        type = 'all-goals-accessible',
        train = train,
        goals = depots,
    }

    ---@cast path_results TrainPathAllGoalsResult

    if path_results.amount_accessible == 0 then
        tools.log(1, 'ScheduleManager.selectDepot', 'No accessible depot for train %s (%d) found!', function()
            return tools.getTrainName(train), train.id
        end)
        return nil
    end

    local all_stops = tools.getAllStops()

    ---@type ltn.TrainStop[]
    local accessible_stations = {}

    for idx, accessible in pairs(path_results.accessible) do
        local depot = depots[idx]
        ---@cast depot -?
        if accessible then
            accessible_stations[#accessible_stations + 1] = all_stops[depot.unit_number]
        end
    end

    local depot = accessible_stations[math.random(#accessible_stations)]
    ---@cast depot -?
    tools.log(1, 'ScheduleManager.selectDepot', 'Selected %s as depot for train %s (%d)', function()
        return depot.entity.backer_name, tools.getTrainName(train), train.id
    end)

    return depot
end

--- Selects a fuel station that is appropriate to refuel this train.
---@param train LuaTrain
---@param network_id integer
---@return ltn.TrainStop? train_stop A fuel station train stop
function ScheduleManager.selectFuelStation(train, network_id)
    local all_fuel_stations = tools.findMatchingStops(tools.getFuelStations(), network_id)
    if table_size(all_fuel_stations) == 0 then return nil end

    ---@type LuaEntity[]
    local stations = {}
    for _, station in pairs(all_fuel_stations) do
        assert(station.fuel_signals)
        if #station.fuel_signals > 0 then -- must provide some threshold signal
            stations[#stations + 1] = station.entity
        end
    end

    if #stations == 0 then return nil end

    local path_results = game.train_manager.request_train_path {
        type = 'any-goal-accessible',
        train = train,
        goals = stations,
    }

    ---@cast path_results TrainPathFinderOneGoalResult

    if not path_results.found_path then return nil end

    ---@cast path_results.goal_index -?
    local selected_station = stations[path_results.goal_index]
    ---@cast selected_station -?

    local all_stops = tools.getAllStops()
    local fuel_station = all_stops[selected_station.unit_number]
    return tools.isStopValid(fuel_station) and fuel_station or nil
end

---@param train LuaTrain
function ScheduleManager.resetInterrupts(train)
    if not LtnSettings.reset_interrupts then return end

    local train_schedule = train.get_schedule()

    if not (LtnSettings.enable_fuel_stations and LtnSettings.use_fuel_station_interrupt) then
        train_schedule.clear_interrupts()
    else
        for i = train_schedule.interrupt_count, 1, -1 do
            local interrupt = train_schedule.get_interrupt(i)
            if interrupt and interrupt.name and interrupt.name:find(LTN_INTERRUPT_NAME, 1, true) == 1 then
                train_schedule.remove_interrupt(i)
            end
        end
    end
end

---@param train_schedule LuaSchedule
---@param name string
---@return integer?
local function find_interrupt_index(train_schedule, name)
    for i = 1, train_schedule.interrupt_count do
        local interrupt = train_schedule.get_interrupt(i)
        if interrupt and interrupt.name and interrupt.name:find(name, 1, true) == 1 then return i end
    end
    return nil
end

---@param train LuaTrain
function ScheduleManager.removeFuelInterrupt(train)
    assert(train and train.valid)

    -- unconditionally remove fuel interrupt. Do not add a check for use_fuel_interrupt,
    -- otherwise the interrupt will never get removed when switching to dynamic refueling
    local train_schedule = train.get_schedule()
    local interrupt_index = find_interrupt_index(train_schedule, LTN_INTERRUPT_NAME)
    if interrupt_index then train_schedule.remove_interrupt(interrupt_index) end
end

--- Checks whether any of the movers needs refueling based on the fuel provided by the
--- fuel station.
---@param train LuaTrain
---@param fuel_signals CircuitCondition[]
---@return boolean
local function must_refuel(train, fuel_signals)
    local locomotives = train.locomotives --[[@as table<string, LuaEntity[]>]]
    for _, movers in pairs(locomotives) do
        for _, locomotive in pairs(movers) do
            ---@type table<ltn.ItemIdentifier, number>
            local fuel = {}
            if locomotive.burner and not storage.ExcludedFromRefuel[locomotive.name] then

                ---@type ltn.ItemIdentifier?
                local key

                local current_fuel = locomotive.burner.currently_burning
                if current_fuel then
                    key = tools.createItemIdentifier {
                        name = current_fuel.name.name,
                        type = 'item',
                        quality = current_fuel.quality and current_fuel.quality.name,
                    }
                    -- set the fuel key but quantity is 0
                    fuel[key] = (fuel[key] or 0)
                end

                local fuelInventory = locomotive.get_fuel_inventory()
                if fuelInventory then
                    for _, item in pairs(fuelInventory.get_contents()) do
                        key = tools.createItemIdentifier(item)
                        fuel[key] = (fuel[key] or 0) + item.count
                    end
                end
                for _, fuel_signal in pairs(fuel_signals) do
                    ---@cast fuel_signal.first_signal -?
                    assert(fuel_signal.constant)
                    key = tools.createItemIdentifier(fuel_signal.first_signal)
                    if fuel[key] and fuel[key] < fuel_signal.constant then return true end
                end
            end
        end
    end

    return false
end

---@param train LuaTrain
---@param fuel_station ltn.TrainStop
---@return boolean
local function check_for_stop_in_schedule(train, fuel_station)
    local schedule = train.get_schedule()
    local records = schedule.get_records()

    if not records then return false end

    for _, record in pairs(records) do
        if record.station == fuel_station.entity.backer_name then return true end
    end

    return false
end

--- Check if the train needs to be refueled and if necessary, create a dynamic refuel stop
--- in the schedule.
---@param train LuaTrain
---@param fuel_station ltn.TrainStop
function ScheduleManager.scheduleDynamicRefueling(train, fuel_station)
    if LtnSettings.use_fuel_station_interrupt then return end
    assert(fuel_station.fuel_signals)

    if (must_refuel(train, fuel_station.fuel_signals)) then
        local schedule = train.get_schedule()
        local records = schedule.get_records()
        -- need a schedule
        if not records then return end
        -- already in the schedule
        if check_for_stop_in_schedule(train, fuel_station) then return end

        local current_stop = records[schedule.current]
        ---@cast current_stop -?
        -- do not schedule right after a temp stop
        if current_stop.temporary then return end
        schedule.add_record {
            station = fuel_station.entity.backer_name,
            wait_conditions = {
                {
                    type = 'inactivity',
                    ticks = 120,
                },
                {
                    type = 'fuel_full',
                    compare_type = 'or',
                },

            },
            temporary = true,
            allows_unloading = false,
            index = {
                schedule_index = schedule.current + 1,
            }
        }
    end
end

---@param train LuaTrain
---@param network_id integer
function ScheduleManager:updateRefuelSchedule(train, network_id)
    local fuel_station = self.selectFuelStation(train, network_id)

    if not (LtnSettings.enable_fuel_stations and fuel_station) then
        -- no fuel station in the network
        self.removeFuelInterrupt(train)
        return
    end

    assert(fuel_station.fuel_signals)

    if not LtnSettings.use_fuel_station_interrupt then
        -- Do not use interrupt, use dynamic fuel scheduling
        self.removeFuelInterrupt(train)
        self.scheduleDynamicRefueling(train, fuel_station)
        return
    end

    ---@type WaitCondition[]
    local interrupt_conditions = {}

    for _, circuit_condition in pairs(fuel_station.fuel_signals) do
        interrupt_conditions[#interrupt_conditions + 1] = {
            type = 'fuel_item_count_any',
            condition = util.copy(circuit_condition),
            compare_type = 'or',
        }
        interrupt_conditions[#interrupt_conditions + 1] = {
            type = 'fuel_item_count_any',
            condition = {
                comparator = '>',
                first_signal = util.copy(circuit_condition.first_signal),
                constant = 0,
            },
            compare_type = 'and',
        }
    end

    ---@type ScheduleInterrupt
    local schedule_interrupt = {
        name = ('%s %08x'):format(LTN_INTERRUPT_NAME, network_id),
        inside_interrupt = false,
        conditions = interrupt_conditions,
        targets = {
            {
                station = fuel_station.entity.backer_name,
                wait_conditions = {
                    {
                        type = 'inactivity',
                        ticks = 120,
                    },
                    {
                        type = 'fuel_full',
                        compare_type = 'or',
                    },

                },
                temporary = true,
                allows_unloading = false,
            }
        }
    }

    local train_schedule = train.get_schedule()
    local interrupt_index = find_interrupt_index(train_schedule, LTN_INTERRUPT_NAME)

    if interrupt_index then
        train_schedule.change_interrupt(interrupt_index, schedule_interrupt)
    else
        train_schedule.add_interrupt(schedule_interrupt)
    end
end

-- Removes all temp stops that were created by the scheduler. Leave all other temp stops alone
---@param record ScheduleRecord
---@return boolean remove True if the stop should be removed
function ScheduleManager.matchScheduledTempStop(record)
    if not record.temporary then return false end

    local wait_conditions = record.wait_conditions
    if not wait_conditions or #wait_conditions < 2 then return false end
    return wait_conditions[1].type == 'not_at_station'
        and wait_conditions[2].type == 'time'
        and wait_conditions[2].compare_type == 'or'
end

--- Reset the train schedule to get ready for the next delivery.
--- This moves the depot into the first position, retains potential temporary stops
--- and reorganizes the schedule to be depot - (temp) - provider - (temp) - requester
---@param train LuaTrain
---@param depot_stop ltn.TrainStop?
---@param force_reset boolean? If false, only reset schedule when the current schedule is empty
function ScheduleManager:resetSchedule(train, depot_stop, force_reset)
    local train_schedule = train.get_schedule()
    local records = train_schedule.get_records() or {}

    -- if the schedule should not be reset and there are stops on the schedule, do nothing
    if not force_reset and #records > 0 then return end

    -- remove train from train group before modifying the schedule
    train.group = ''

    if not depot_stop then
        tools.log(1, 'ScheduleManager:resetSchedule', 'Schedule reset without a depot for train %s (%d)', function()
            return tools.getTrainName(train), train.id
        end)

        train_schedule.clear_records()
        train_schedule.clear_interrupts()

        local loco = tools.getMainLocomotive(train)

        if loco then create_alert(loco, 'depot-warning', { 'ltn-message.warning-no-depot-found', loco.backer_name }, loco.force) end
        return
    end

    if #records > 0 then
        for index = #records, 1, -1 do
            -- remove all stops that are not the depot stop or any temporary stops
            if self.matchScheduledTempStop(records[index]) or ((records[index].station ~= depot_stop.entity.backer_name) and not records[index].temporary) then
                train_schedule.remove_record { schedule_index = index }
            end
        end

        -- find the depot stop in the new schedule
        local depot_record, depot_record_index = find_depot_record(train_schedule)

        -- If the stop is the expected depot, do not modify the schedule further
        -- otherwise, the schedule is invalid enough that other mods will not receive a
        -- on_train_state_changed with train.state == wait_station event which may throw
        -- other mods off -- see https://forums.factorio.com/viewtopic.php?t=130803
        if depot_record and depot_record.station == depot_stop.entity.backer_name then
            ---@cast depot_record.wait_conditions -?
            if #depot_record.wait_conditions > 0 then return end
            -- the train was just sent into the depot and the schedule record does not yet have the right wait condition.
            -- use the worst API on LuaSchedule to add one
            train_schedule.add_wait_condition({ schedule_index = depot_record_index }, 1, 'inactivity')
            train_schedule.change_wait_condition({ schedule_index = depot_record_index }, 1, {
                type = 'inactivity',
                ticks = LtnSettings.depot_inactivity,
            })
            return
        end

        tools.log(1, 'ScheduleManager:resetSchedule', 'Unexpected depot stop %s (expected %s) for train %s (%d)', function()
            return depot_record and depot_record.station or '<unknown>', depot_stop.entity.backer_name, tools.getTrainName(train), train.id
        end)

        train_schedule.clear_records()
    end

    -- schedule was either empty or the depot stop was not the right stop: add a new depot stop
    train_schedule.add_record {
        station = depot_stop.entity.backer_name,
        temporary = false,
        allows_unloading = true,
        wait_conditions = {
            {
                type = 'inactivity',
                ticks = LtnSettings.depot_inactivity,
            },
        },
        index = {
            schedule_index = 1,
        },
    }

    tools.log(1, 'ScheduleManager:resetSchedule', 'Added depot stop %s for train %s (%d)', function()
        return depot_stop.entity.backer_name, tools.getTrainName(train), train.id
    end)
end

---@param train LuaTrain
---@param rail LuaEntity
---@param rail_direction defines.rail_direction
---@param stop_schedule_index integer?
function ScheduleManager.temporaryStop(train, rail, rail_direction, stop_schedule_index)
    if not (train.carriages[1] and train.carriages[1].valid) then return nil end
    if train.carriages[1].surface_index ~= rail.surface_index then return nil end

    local train_schedule = train.get_schedule()

    train_schedule.add_record {
        index = stop_schedule_index and { schedule_index = stop_schedule_index, },
        temporary = true,
        rail = rail,
        rail_direction = rail_direction,
        allows_unloading = false,
        wait_conditions = {
            {
                type = 'not_at_station',
                station = '[virtual-signal=ltn-depot] LTN',
            },
            {
                type = 'time',
                ticks = 0,
                compare_type = 'or',
            }
        },
    }
end

---@type WaitCondition
local RED_SIGNAL_CONDITION = {
    compare_type = 'and',
    type = 'circuit',
    condition = {
        comparator = '=',
        first_signal = {
            type = 'virtual',
            name = 'signal-red',
            quality = 'normal',
        },
        constant = 0,
    }
}

local GREEN_SIGNAL_CONDITION = {
    compare_type = 'or',
    type = 'circuit',
    condition = {
        comparator = '>=',
        first_signal = {
            type = 'virtual',
            name = 'signal-green',
            quality = 'normal',
        },
        constant = 1,
    }
}

local INACTIVITY_CONDITION = {
    compare_type = 'and',
    type = 'inactivity',
    ticks = 120,
}

---@param wait_conditions WaitCondition[]
function ScheduleManager.addControlSignals(wait_conditions)
    if LtnSettings.finish_loading then
        wait_conditions[#wait_conditions + 1] = INACTIVITY_CONDITION
    end

    -- with circuit control enabled keep trains waiting until red = 0 and force them out with green ≥ 1
    if LtnSettings.schedule_cc then
        wait_conditions[#wait_conditions + 1] = RED_SIGNAL_CONDITION
        wait_conditions[#wait_conditions + 1] = GREEN_SIGNAL_CONDITION
    end

    if LtnSettings.stop_timeout > 0 then -- send stuck trains away when stop_timeout is set
        wait_conditions[#wait_conditions + 1] = { compare_type = 'or', type = 'time', ticks = LtnSettings.stop_timeout }
        -- should it also wait for red = 0?
        if LtnSettings.schedule_cc then
            wait_conditions[#wait_conditions + 1] = RED_SIGNAL_CONDITION
        end
    end
end

---@param train LuaTrain
---@param stop ltn.TrainStop
---@param loadingList ltn.ItemLoadingElement[]
function ScheduleManager:providerStop(train, stop, loadingList)
    local wait_conditions = {}

    for _, loadingElement in pairs(loadingList) do
        wait_conditions[#wait_conditions + 1] = {
            compare_type = 'and',
            type = loadingElement.item.type == 'item' and 'item_count' or 'fluid_count',
            condition = {
                comparator = '>=',
                first_signal = loadingElement.item,
                constant = loadingElement.count,
            }
        }
    end

    self.addControlSignals(wait_conditions)

    local train_schedule = train.get_schedule()
    train_schedule.add_record {
        station = stop.entity.backer_name,
        temporary = false,
        allows_unloading = false,
        wait_conditions = wait_conditions,
    }
end

---@param train LuaTrain
---@param stop ltn.TrainStop
---@param loadingList ltn.ItemLoadingElement[]
function ScheduleManager:requesterStop(train, stop, loadingList)
    local wait_conditions = {}

    for _, loadingElement in pairs(loadingList) do
        wait_conditions[#wait_conditions + 1] = {
            compare_type = 'and',
            type = loadingElement.item.type == 'item' and 'item_count' or 'fluid_count',
            condition = {
                comparator = '=',
                first_signal = loadingElement.item,
                constant = 0, -- since 1.1.0, fluids will only be 0 if empty (see https://wiki.factorio.com/Train_stop)
            }
        }
    end

    self.addControlSignals(wait_conditions)

    local train_schedule = train.get_schedule()
    train_schedule.add_record {
        station = stop.entity.backer_name,
        temporary = false,
        allows_unloading = true,
        wait_conditions = wait_conditions,
    }
end

--- Inserts a temporary stop if the next stop in this train's schedule
--- matches the provided stop id.
---@param train LuaTrain
---@param stop_id uint64
function ScheduleManager:ensureTemporaryStop(train, stop_id)
    local schedule, current = self.getSchedule(train)
    local logisticTrainStops = tools.getAllStops()

    local stop = logisticTrainStops[stop_id]
    if not stop then return end
    local next_stop_index = (current + 1) > #schedule and 1 or current + 1
    local stop_name = self.getStopName(train, next_stop_index)
    if stop_name ~= stop.entity.backer_name then return end
    if not stop.entity.connected_rail then return end
    self.temporaryStop(train, stop.entity.connected_rail, stop.entity.connected_rail_direction, next_stop_index)
end

---@param train LuaTrain
---@param index uint32
---@return string? stop_name
function ScheduleManager.getStopName(train, index)
    local train_schedule = train.get_schedule()
    local record = train_schedule.get_record { schedule_index = index }
    if not record then return nil end
    return record.station
end

---@param train LuaTrain
---@return boolean True if train has a schedule
function ScheduleManager.hasSchedule(train)
    local train_schedule = train.get_schedule()
    local record_count = train_schedule.get_record_count()
    return record_count and record_count > 0 or false
end

---@param train LuaTrain
---@return ScheduleRecord[] train_schedule Schedule records
---@return integer current
function ScheduleManager.getSchedule(train)
    local train_schedule = train.get_schedule()
    local records = train_schedule.get_records() or {}
    return records, train_schedule.current
end

return ScheduleManager
