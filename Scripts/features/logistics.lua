-- Eqol Feature: Logistics UI Screen
-- 1. Configurable keybind (default L, configurable in Settings -> Controls) + bottom-right HUD indicator.
-- 2. Icon-heavy Logistics UI showing:
--    - All items currently stored in containers on the station (inventory-like icon grid)
--    - Every production machine (assemblers, refineries, etc.), its output rate (items/min),
--      individual ingredient consumption rates (items/min), and a bottleneck indicator.

local Core = require("core")
local StationData = require("station_data")
local HudKeyIndicator = require("hud_key_indicator")

local Feature = {
    Name        = "Logistics",
    DisplayName = "Station Logistics Overview",
    Description = "Hotkey (default L) for station storage totals, machine production rates, and bottlenecks.",
}

local DEFAULT_KEY = "L"
local MAPPING_NAME = "Eqol_Logistics"

local PATHS = {
    WindowBaseClass    = "/Game/Blueprints/Widgets/Basic/WBP_WindowBase.WBP_WindowBase_C",
    WBPBorderClass     = "/Game/Blueprints/Widgets/Basic/WBP_Border.WBP_Border_C",
    WBPButtonClass     = "/Game/Blueprints/Widgets/Basic/WBP_Button.WBP_Button_C",
    WBPTextClass       = "/Game/Blueprints/Widgets/Basic/WBP_Text.WBP_Text_C",
    WBPItemClass       = "/Game/Blueprints/Widgets/Display/Inventory/WBP_Item.WBP_Item_C",
    InventorySlotClass = "/Game/Blueprints/Widgets/Display/Inventory/WBP_InventorySlot.WBP_InventorySlot_C",
    InputRemapClass    = "/Game/Blueprints/Widgets/Display/Settings/WBP_InputRemap.WBP_InputRemap_C",
    InputKeyClass      = "/Game/Blueprints/Widgets/Display/WBP_InputKey.WBP_InputKey_C",
    BorderClass        = "/Script/UMG.Border",
    SizeBoxClass       = "/Script/UMG.SizeBox",
    VerticalBoxClass   = "/Script/UMG.VerticalBox",
    HorizontalBoxClass = "/Script/UMG.HorizontalBox",
    ScrollBoxClass     = "/Script/UMG.ScrollBox",
    WrapBoxClass       = "/Script/UMG.WrapBox",
}

local STATUS_COLORS = {
    Green      = { R = 0.05402, G = 0.7042, B = 0.05281, A = 1.0 },
    Amber      = { R = 0.8917,  G = 0.6242, B = 0.0,     A = 1.0 },
    Red        = { R = 0.5177,  G = 0.0,    B = 0.04122, A = 1.0 },
    OutputFull = { R = 0.16,    G = 0.65,   B = 0.96,    A = 1.0 },
    WinBg      = { R = 0.012,   G = 0.016,  B = 0.024,   A = 0.78 },
    RowBg      = { R = 0.0,     G = 0.0,    B = 0.0,     A = 0.0  },
    KeyBg      = { R = 0.060,   G = 0.090,  B = 0.130,   A = 0.85 },
}

local HudIndicator = HudKeyIndicator.Create({
    Kind       = "Logistics",
    ConfigKey  = "LogisticsKey",
    DefaultKey = DEFAULT_KEY,
})
local ActiveLogisticsWin = nil
local ActiveLogisticsUI = nil

--------------------------------------------------------------------------------
-- Keybind Helpers
--------------------------------------------------------------------------------

local function UpdateAllHudKeyIndicators()
    HudIndicator.UpdateKeyText()
end

--------------------------------------------------------------------------------
-- Logistics Data Aggregation
--------------------------------------------------------------------------------

local function GetItemKey(item)
    if not Core.IsValidObj(item) then return nil end
    local ok, n = pcall(function() return item:GetFName():ToString() end)
    if ok and type(n) == "string" and n ~= "" then
        return n
    end
    return tostring(item:GetAddress())
end

local function GetAssemblerRunState(m)
    local bWorking = nil
    local okW, w = pcall(function() return m.bWorking end)
    if okW and type(w) == "boolean" then
        bWorking = w
    end

    local status = nil
    if m.GetAssemblerStatus then
        local okS, s = pcall(function() return m:GetAssemblerStatus() end)
        if okS and type(s) == "number" then
            status = s
        end
    end

    local isRunning = false
    if bWorking ~= nil then
        isRunning = bWorking and (status == nil or status == 0)
    elseif status ~= nil then
        isRunning = (status == 0)
    end
    return isRunning, status
end

local function CheckAssemblerInventories(m, isRunning, machineStatus, inputs, outputs)
    local missingInputs = false
    local missingNames = {}
    local outputFull = false

    -- 1. Check whether output craft completed or OutputInventory lacks space
    pcall(function()
        if m.bProgressComplete == true then
            outputFull = true
        end
    end)

    if not outputFull and #outputs > 0 then
        local outInv = nil
        pcall(function()
            outInv = m.GetOutputInventory and m:GetOutputInventory() or m.OutputInventory
        end)
        if Core.IsValidObj(outInv) then
            local isEmpty = false
            pcall(function()
                if outInv.IsEmpty then
                    isEmpty = (outInv:IsEmpty() == true)
                end
            end)
            if not isEmpty and outInv.HasSpaceForItems then
                local primaryOut = outputs[1]
                local okSp, sp = pcall(function()
                    return outInv:HasSpaceForItems({
                        Item = primaryOut.Item,
                        Amount = primaryOut.CraftAmount or 1,
                    })
                end)
                if okSp and type(sp) == "boolean" and not sp then
                    outputFull = true
                end
            end
        end
    end

    -- 2. Inspect InputInventory directly against recipe per-craft input amounts
    local inInv = nil
    pcall(function()
        inInv = m.GetInputInventory and m:GetInputInventory() or m.InputInventory
    end)
    if Core.IsValidObj(inInv) and #inputs > 0 then
        local storedIn = {}
        local readSlots = false
        local okSlots, slots = pcall(function() return inInv:GetItemSlots() end)
        if okSlots and slots then
            readSlots = true
            StationData.ForEachArray(slots, function(_, elem)
                local st = Core.UnwrapStruct(elem)
                if st and Core.IsValidObj(st.Item) then
                    local k = GetItemKey(st.Item)
                    if k then
                        storedIn[k] = (storedIn[k] or 0) + (tonumber(st.Amount) or 0)
                    end
                end
            end)
        end

        for _, inp in ipairs(inputs) do
            local have = 0
            if readSlots then
                local k = GetItemKey(inp.Item)
                have = (k and storedIn[k]) or 0
            elseif inInv.GetItemAmount then
                local okAmt, a = pcall(function() return inInv:GetItemAmount(inp.Item) end)
                if okAmt and type(a) == "number" then have = a end
            end
            if have < (inp.CraftAmount or 1) then
                missingInputs = true
                local iName = GetItemKey(inp.Item) or "?"
                pcall(function()
                    if inp.Item and inp.Item.DisplayName then
                        local s = tostring(inp.Item.DisplayName:ToString())
                        if s ~= "" then iName = s end
                    elseif inp.Item and inp.Item.Name then
                        local s = tostring(inp.Item.Name:ToString())
                        if s ~= "" then iName = s end
                    end
                end)
                missingNames[#missingNames + 1] = iName
            end
        end
    elseif machineStatus == 1 and not outputFull then
        missingInputs = true
    end

    -- If powered & valid config with all required inputs present, but stopped -> output is full
    if not outputFull and not isRunning and machineStatus ~= 2 and machineStatus ~= 3 and not missingInputs then
        outputFull = true
    end
    if outputFull then
        missingInputs = false
    end

    return missingInputs, missingNames, outputFull
end

local CachedRecipeMeta = {} -- recAddr -> { craftSec, outputs = { { Item, CraftAmount } }, inputs = { { Item, CraftAmount } } }

local function GetCachedRecipeMeta(rec)
    if not Core.IsValidObj(rec) then return nil end
    local addr = rec:GetAddress()
    local cached = CachedRecipeMeta[addr]
    if cached then return cached end

    local craftSec = 1.0
    local okSec, sec = pcall(function() return rec:GetCraftingSeconds() end)
    if okSec and type(sec) == "number" and sec > 0.0001 then
        craftSec = sec
    end

    local outputs = {}
    local okOut, outStack = pcall(function() return rec.Output end)
    if okOut and outStack and Core.IsValidObj(outStack.Item) then
        outputs[#outputs + 1] = { Item = outStack.Item, CraftAmount = tonumber(outStack.Amount) or 1 }
    else
        local okOuts, outs = pcall(function() return rec:GetOutputs() end)
        if okOuts and outs then
            StationData.ForEachArray(outs, function(_, elem)
                local st = Core.UnwrapStruct(elem)
                if st and Core.IsValidObj(st.Item) then
                    outputs[#outputs + 1] = { Item = st.Item, CraftAmount = tonumber(st.Amount) or 1 }
                end
            end)
        end
    end

    local inputs = {}
    local okIn, inArr = pcall(function() return rec.Inputs end)
    if okIn and inArr then
        StationData.ForEachArray(inArr, function(_, elem)
            local st = Core.UnwrapStruct(elem)
            if st and Core.IsValidObj(st.Item) then
                inputs[#inputs + 1] = { Item = st.Item, CraftAmount = tonumber(st.Amount) or 1 }
            end
        end)
    end

    local meta = { craftSec = craftSec, outputs = outputs, inputs = inputs }
    CachedRecipeMeta[addr] = meta
    return meta
end

local function CollectStationLogisticsDataAsync(station, walkFrame, isCancelledFn, onDone)
    local machines = StationData.GetStationMachines(station, walkFrame)
    local totalM = #machines
    local idx = 1

    local containerItems = {} -- itemKey -> { Item = uobj, Amount = number }
    local assemblers = {}
    local stationProdRates = {} -- itemKey -> actual items/min
    local stationConsRates = {} -- itemKey -> active/starved items/min
    local stationProdItems = {} -- itemKey -> { Item = uobj, Rate = number }
    local seenMachines = {}

    local function StepCollect()
        if isCancelledFn and isCancelledFn() then return end
        local budgetEnd = os.clock() + 0.0025
        local ops = 0

        while idx <= totalM and (ops < 12 or os.clock() < budgetEnd) and ops < 160 do
            local m = machines[idx]
            idx = idx + 1
            ops = ops + 1
            if Core.IsValidObj(m) then
                local mAddr = m:GetAddress()
                if not seenMachines[mAddr] then
                    seenMachines[mAddr] = true
                    local cat = StationData.GetMachineCategory(m)

                    if cat == "Container" then
                        local inv = StationData.GetContainerInventory(m)
                        if Core.IsValidObj(inv) then
                            local okSlots, slots = pcall(function() return inv:GetItemSlots() end)
                            if okSlots and slots then
                                StationData.ForEachArray(slots, function(_, elem)
                                    local st = Core.UnwrapStruct(elem)
                                    if st and Core.IsValidObj(st.Item) then
                                        local amt = tonumber(st.Amount) or 0
                                        if amt > 0 then
                                            local k = GetItemKey(st.Item)
                                            if not containerItems[k] then
                                                containerItems[k] = { Item = st.Item, Amount = 0 }
                                            end
                                            containerItems[k].Amount = containerItems[k].Amount + amt
                                        end
                                    end
                                end)
                            end
                        end
                    elseif cat == "Assembler" then
                        local rec = nil
                        pcall(function() rec = m.Recipe end)

                        local bonusMult = 1.0
                        pcall(function()
                            local bm = Core.GetFPFloat(m.BonusMultiplier)
                            if bm > 0.0001 then bonusMult = bm end
                        end)

                        local isRunning, machineStatus = GetAssemblerRunState(m)
                        local inputs = {}
                        local outputs = {}
                        local hasMissingInputs, missingNames, isOutputFull = false, {}, false

                        local rMeta = GetCachedRecipeMeta(rec)
                        if rMeta then
                            local rateScale = (60.0 / rMeta.craftSec) * bonusMult
                            for iOut = 1, #rMeta.outputs do
                                local ro = rMeta.outputs[iOut]
                                outputs[iOut] = { Item = ro.Item, Rate = ro.CraftAmount * rateScale, CraftAmount = ro.CraftAmount }
                            end
                            for iIn = 1, #rMeta.inputs do
                                local ri = rMeta.inputs[iIn]
                                inputs[iIn] = { Item = ri.Item, Rate = ri.CraftAmount * rateScale, CraftAmount = ri.CraftAmount }
                            end

                            hasMissingInputs, missingNames, isOutputFull = CheckAssemblerInventories(m, isRunning, machineStatus, inputs, outputs)

                            for _, outp in ipairs(outputs) do
                                local k = GetItemKey(outp.Item)
                                if k then
                                    if isRunning or isOutputFull then
                                        stationProdRates[k] = (stationProdRates[k] or 0.0) + outp.Rate
                                    end
                                    if isRunning then
                                        if not stationProdItems[k] then
                                            stationProdItems[k] = { Item = outp.Item, Rate = 0.0 }
                                        end
                                        stationProdItems[k].Rate = stationProdItems[k].Rate + outp.Rate
                                    end
                                end
                            end

                            if (isRunning or hasMissingInputs) and machineStatus ~= 2 and machineStatus ~= 3 then
                                for _, inp in ipairs(inputs) do
                                    local k = GetItemKey(inp.Item)
                                    if k then
                                        stationConsRates[k] = (stationConsRates[k] or 0.0) + inp.Rate
                                    end
                                end
                            end
                        end

                        assemblers[#assemblers + 1] = {
                            Machine = m,
                            Addr = mAddr,
                            Name = StationData.GetMachineDisplayName(m),
                            HasRecipe = Core.IsValidObj(rec),
                            IsRunning = isRunning,
                            MachineStatus = machineStatus,
                            HasMissingInputs = hasMissingInputs,
                            MissingInputNames = missingNames,
                            IsOutputFull = isOutputFull,
                            Inputs = inputs,
                            Outputs = outputs,
                        }
                    end
                end
            end
        end

        if idx <= totalM then
            ExecuteInGameThreadAfterFrames(1, StepCollect)
            return
        end

        local sortedItems = {}
        for _, entry in pairs(containerItems) do
            sortedItems[#sortedItems + 1] = entry
        end
        table.sort(sortedItems, function(a, b) return a.Amount > b.Amount end)

        local sortedProdTotals = {}
        for _, entry in pairs(stationProdItems) do
            sortedProdTotals[#sortedProdTotals + 1] = entry
        end
        table.sort(sortedProdTotals, function(a, b) return a.Rate > b.Rate end)

        if not (isCancelledFn and isCancelledFn()) and type(onDone) == "function" then
            onDone(sortedItems, assemblers, stationProdRates, stationConsRates, sortedProdTotals)
        end
    end

    ExecuteInGameThreadAfterFrames(1, StepCollect)
end

--------------------------------------------------------------------------------
-- Logistics Window UI
--------------------------------------------------------------------------------

local function SetLogisticsCursorMode(pc, win, active)
    if not Core.IsValidObj(pc) then return end
    pcall(function()
        pc.bShowMouseCursor = active
    end)
    local widgetSub = Core.GetWorldSubsystem(pc, Core.PATHS.WidgetSubsystemClass)
    if Core.IsValidObj(widgetSub) then
        pcall(function() widgetSub:SetCursorVisible(active) end)
    end
    local wbl = Core.GetCDO(Core.PATHS.WidgetBlueprintLibCDO)
    if Core.IsValidObj(wbl) then
        pcall(function()
            if active then
                wbl:SetInputMode_GameAndUIEx(pc, win, 0, false, false)
            else
                wbl:SetInputMode_GameOnly(pc, false)
            end
        end)
    end
end

local ActiveLogisticsVisible = false
local CachedWidgetClasses = {}
local CachedWblCDO = nil

local function CreateRawFast(classPath, outer)
    local cls = CachedWidgetClasses[classPath]
    if not Core.IsValidObj(cls) then
        cls = Core.FindOrLoadClass(classPath)
        if Core.IsValidObj(cls) then CachedWidgetClasses[classPath] = cls end
    end
    if not Core.IsValidObj(cls) or not Core.IsValidObj(outer) then return nil end
    local ok, w = pcall(StaticConstructObject, cls, outer)
    return (ok and Core.IsValidObj(w)) and w or nil
end

local function CreateUserWidgetFast(classPath, worldContext, owningPC)
    if not Core.IsValidObj(CachedWblCDO) then
        CachedWblCDO = Core.GetCDO(Core.PATHS.WidgetBlueprintLibCDO)
    end
    local cls = CachedWidgetClasses[classPath]
    if not Core.IsValidObj(cls) then
        cls = Core.FindOrLoadClass(classPath)
        if Core.IsValidObj(cls) then CachedWidgetClasses[classPath] = cls end
    end
    if not Core.IsValidObj(CachedWblCDO) or not Core.IsValidObj(cls) or not Core.IsValidObj(worldContext) then
        return nil
    end
    local ok, w = pcall(function() return CachedWblCDO:Create(worldContext, cls, owningPC) end)
    return (ok and Core.IsValidObj(w)) and w or nil
end

local function DestroyLogisticsWindow()
    local wasVisible = ActiveLogisticsVisible
    ActiveLogisticsVisible = false
    if Core.IsValidObj(ActiveLogisticsWin) then
        if Core.IsValidObj(ActiveLogisticsWin.WBP_WindowHeader) and Core.IsValidObj(ActiveLogisticsWin.WBP_WindowHeader.CloseButton) then
            Core.UnregisterWBPButtonClick(ActiveLogisticsWin.WBP_WindowHeader.CloseButton)
        end
        pcall(function() ActiveLogisticsWin:RemoveFromParent() end)
    end
    ActiveLogisticsWin = nil
    ActiveLogisticsUI = nil
    -- Only restore game-only cursor mode if Logistics actually owned the cursor;
    -- never hide the cursor on MainMenu/OnMapLoad when Logistics was not open!
    if wasVisible then
        SetLogisticsCursorMode(Core.GetLocalPlayerController(), nil, false)
    end
end

local function CloseLogisticsWindow()
    ActiveLogisticsVisible = false
    if ActiveLogisticsUI then
        ActiveLogisticsUI.CollectActive = false
        ActiveLogisticsUI.MachStreamActive = false
        ActiveLogisticsUI.RefreshGen = (ActiveLogisticsUI.RefreshGen or 0) + 1
    end
    if Core.IsValidObj(ActiveLogisticsWin) then
        pcall(function() ActiveLogisticsWin:SetVisibility(1) end) -- Collapsed for instant reopen (learning.md §8)
    end
    SetLogisticsCursorMode(Core.GetLocalPlayerController(), nil, false)
end

local function FormatRate(rate)
    if rate >= 100.0 then
        return string.format("%.0f/m", rate)
    elseif rate >= 10.0 then
        return string.format("%.1f/m", rate)
    end
    return string.format("%.2f/m", rate)
end

local function AddItemRateChip(parentHBox, window, pc, outer, item, rate, tintColor)
    local chipBox = CreateRawFast(PATHS.HorizontalBoxClass, outer)
    local itemW = CreateUserWidgetFast(PATHS.WBPItemClass, window, pc)
    local rateTxt = CreateUserWidgetFast(PATHS.WBPTextClass, window, pc)
    if not (Core.IsValidObj(chipBox) and Core.IsValidObj(itemW) and Core.IsValidObj(rateTxt)) then
        return
    end

    pcall(function()
        itemW:SetIconSize(24.0)
        itemW:SetItem(item)
        rateTxt:SetSize(12)
        rateTxt:SetText(Core.MakeText(FormatRate(rate)))
        if tintColor and Core.IsValidObj(rateTxt.TextBlock) then
            rateTxt.TextBlock:SetColorAndOpacity({ SpecifiedColor = tintColor, ColorUseRule = 0 })
        end
    end)

    local s1 = chipBox:AddChildToHorizontalBox(itemW)
    if Core.IsValidObj(s1) then
        pcall(function() s1:SetVerticalAlignment(2) end)
    end
    local s2 = chipBox:AddChildToHorizontalBox(rateTxt)
    if Core.IsValidObj(s2) then
        pcall(function()
            s2:SetVerticalAlignment(2)
            s2:SetPadding({ Left = 4.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
        end)
    end

    local pSlot = parentHBox:AddChildToHorizontalBox(chipBox)
    if Core.IsValidObj(pSlot) then
        pcall(function()
            pSlot:SetVerticalAlignment(2)
            pSlot:SetPadding({ Left = 0.0, Top = 0.0, Right = 12.0, Bottom = 0.0 })
        end)
    end
    return rateTxt
end

local COLOR_DEFAULT_RATE = { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }

-- Shared deficit predicate: raw resources (no recipe & 0 station production) are never flagged as production deficits.
local function IsInputInDeficit(item, prodRates, consRates)
    local k = GetItemKey(item) or "?"
    local pRate = prodRates[k] or 0.0
    local cRate = consRates[k] or 0.0
    local hasRecipe = false
    pcall(function() hasRecipe = Core.IsValidObj(item.Recipe) end)
    return (pRate > 0.001 or hasRecipe) and (cRate > pRate + 0.001), k, pRate, cRate
end

local function BuildStorageSignatures(items)
    local orderParts = {}
    local fullParts = {}
    for _, entry in ipairs(items) do
        local k = GetItemKey(entry.Item) or "?"
        table.insert(orderParts, k)
        table.insert(fullParts, k .. "=" .. tostring(entry.Amount))
    end
    return table.concat(orderParts, ","), table.concat(fullParts, ";")
end

local function BuildTotalsSignature(prodTotals)
    local parts = {}
    for _, entry in ipairs(prodTotals) do
        local k = GetItemKey(entry.Item) or "?"
        table.insert(parts, string.format("%s=%.2f", k, entry.Rate or 0.0))
    end
    return table.concat(parts, ";")
end

local function ComputeAssemblerStatus(entry, prodRates, consRates)
    local hasDeficit = false
    local deficitNames = {}
    local inpParts = {}
    for _, inp in ipairs(entry.Inputs) do
        local isDef, k, pRate, cRate = IsInputInDeficit(inp.Item, prodRates, consRates)
        if isDef then
            hasDeficit = true
            local iName = k
            pcall(function()
                if inp.Item and inp.Item.Name then
                    local s = tostring(inp.Item.Name:ToString())
                    if s ~= "" then iName = s end
                elseif inp.Item and inp.Item.GetName then
                    local s = tostring(inp.Item:GetName())
                    if s ~= "" then iName = s end
                end
            end)
            deficitNames[#deficitNames + 1] = string.format("%s (%.1f/m needed, %.1f/m produced)", iName, cRate, pRate)
        end
        table.insert(inpParts, string.format("%s=%.2f:%s", k, inp.Rate or 0.0, isDef and "R" or "N"))
    end

    local statusCode = "G"
    local statusLabel = "Producing"
    local statusCol = STATUS_COLORS.Green
    local tooltipMsg = "Producing: machine is actively running and supplied."
    if not entry.HasRecipe then
        statusCode = "A"
        statusLabel = "No Recipe"
        statusCol = STATUS_COLORS.Amber
        tooltipMsg = "Idle: no active recipe or output configured."
    elseif entry.MachineStatus == 2 then
        statusCode = "R_PWR"
        statusLabel = "No Power"
        statusCol = STATUS_COLORS.Red
        tooltipMsg = "Offline: insufficient power."
    elseif entry.MachineStatus == 3 then
        statusCode = "R_CFG"
        statusLabel = "Invalid Config"
        statusCol = STATUS_COLORS.Red
        tooltipMsg = "Stopped: invalid machine configuration."
    elseif entry.IsOutputFull then
        statusCode = "B_FULL"
        statusLabel = "Output Full"
        statusCol = STATUS_COLORS.OutputFull
        tooltipMsg = "Output full: output buffer is full so production is paused."
    elseif entry.HasMissingInputs then
        statusCode = "R_ITM"
        statusLabel = "Missing Inputs"
        statusCol = STATUS_COLORS.Red
        if entry.MissingInputNames and #entry.MissingInputNames > 0 then
            tooltipMsg = "Missing inputs: waiting for " .. table.concat(entry.MissingInputNames, ", ") .. "."
        elseif hasDeficit then
            tooltipMsg = "Bottlenecked (missing inputs): " .. table.concat(deficitNames, ", ") .. "."
        else
            tooltipMsg = "Waiting for input items."
        end
    elseif hasDeficit and entry.IsRunning then
        statusCode = "R_DEF"
        statusLabel = "Input Deficit"
        statusCol = STATUS_COLORS.Red
        tooltipMsg = "Bottlenecked: input demand exceeds current production (" .. table.concat(deficitNames, ", ") .. ")."
    elseif not entry.IsRunning then
        statusCode = "A_STP"
        statusLabel = "Idle"
        statusCol = STATUS_COLORS.Amber
        tooltipMsg = "Idle: machine is not currently running."
    end

    local outParts = {}
    for _, outp in ipairs(entry.Outputs) do
        local k = GetItemKey(outp.Item) or "?"
        table.insert(outParts, string.format("%s=%.2f", k, outp.Rate or 0.0))
    end
    local sig = string.format("%s|%s|%s|%s|%s|%s",
        tostring(entry.Name), statusCode, tostring(entry.IsRunning), tostring(entry.MachineStatus),
        table.concat(inpParts, ","), table.concat(outParts, ","))
    return statusCol, statusLabel, tooltipMsg, sig
end

local function PopulateStorageSection(ui, items)
    if not ui or not Core.IsValidObj(ui.Window) or not Core.IsValidObj(ui.InvWrap) then return end
    local orderSig, fullSig = BuildStorageSignatures(items)
    if ui.LastStorageFullSig == fullSig then return end
    ui.LastStorageFullSig = fullSig

    if Core.IsValidObj(ui.InvHeader) then
        pcall(function()
            ui.InvHeader:SetText(Core.MakeText(string.format("Storage (%d)", #items)))
        end)
    end

    -- Fast in-place update whenever the slot count hasn't changed (even if two items swapped sort order!)
    if ui.StorageSlots and #ui.StorageSlots == #items then
        local allOk = true
        for idx, entry in ipairs(items) do
            local slotW = ui.StorageSlots[idx]
            if Core.IsValidObj(slotW) then
                pcall(function()
                    slotW:SetItemStack({ Item = entry.Item, Amount = entry.Amount })
                end)
            else
                allOk = false
                break
            end
        end
        if allOk then
            ui.LastStorageOrderSig = orderSig
            return
        end
    end

    ui.LastStorageOrderSig = orderSig
    ui.StorageSlots = {}
    local savedOffset = 0.0
    if Core.IsValidObj(ui.InvScroll) and ui.InvScroll.GetScrollOffset then
        pcall(function() savedOffset = tonumber(ui.InvScroll:GetScrollOffset()) or 0.0 end)
    end

    pcall(function()
        if ui.InvWrap.ClearChildren then ui.InvWrap:ClearChildren() end
    end)
    for idx, entry in ipairs(items) do
        local slotW = CreateUserWidgetFast(PATHS.InventorySlotClass, ui.Window, ui.PC)
        if Core.IsValidObj(slotW) then
            pcall(function()
                slotW:SetItemStack({ Item = entry.Item, Amount = entry.Amount })
            end)
            ui.InvWrap:AddChildToWrapBox(slotW)
            ui.StorageSlots[idx] = slotW
        end
    end

    if Core.IsValidObj(ui.InvScroll) and ui.InvScroll.SetScrollOffset and savedOffset > 0.0 then
        pcall(function() ui.InvScroll:SetScrollOffset(savedOffset) end)
    end
end

local function PopulateTotalProductionSection(ui, prodTotals)
    if not ui or not Core.IsValidObj(ui.Window) or not Core.IsValidObj(ui.TotListBox) then return end
    local sig = BuildTotalsSignature(prodTotals)
    if ui.LastTotalsSig == sig then return end
    ui.LastTotalsSig = sig

    if Core.IsValidObj(ui.TotHeader) then
        pcall(function()
            ui.TotHeader:SetText(Core.MakeText(string.format("Total Production (%d)", #prodTotals)))
        end)
    end

    local savedOffset = 0.0
    if Core.IsValidObj(ui.TotScroll) and ui.TotScroll.GetScrollOffset then
        pcall(function() savedOffset = tonumber(ui.TotScroll:GetScrollOffset()) or 0.0 end)
    end

    pcall(function()
        if ui.TotListBox.ClearChildren then ui.TotListBox:ClearChildren() end
    end)
    for i = 1, #prodTotals, 2 do
        local pairRow = CreateRawFast(PATHS.HorizontalBoxClass, ui.Outer)
        if Core.IsValidObj(pairRow) then
            for col = 0, 1 do
                local entry = prodTotals[i + col]
                local cellBox = CreateRawFast(PATHS.HorizontalBoxClass, ui.Outer)
                if Core.IsValidObj(cellBox) then
                    if entry then
                        AddItemRateChip(cellBox, ui.Window, ui.PC, ui.Outer, entry.Item, entry.Rate, STATUS_COLORS.Green)
                    end
                    local cSlot = pairRow:AddChildToHorizontalBox(cellBox)
                    if Core.IsValidObj(cSlot) then
                        pcall(function() cSlot:SetSize({ Value = 0.5, SizeRule = 1 }) end)
                    end
                end
            end
            local prSlot = ui.TotListBox:AddChildToVerticalBox(pairRow)
            if Core.IsValidObj(prSlot) then
                pcall(function() prSlot:SetPadding({ Left = 0.0, Top = 3.0, Right = 0.0, Bottom = 3.0 }) end)
            end
        end
    end

    if Core.IsValidObj(ui.TotScroll) and ui.TotScroll.SetScrollOffset and savedOffset > 0.0 then
        pcall(function() ui.TotScroll:SetScrollOffset(savedOffset) end)
    end
end

local function BuildMachineRow(ui, entry, info, prodRates, consRates)
    local rowBorder = CreateRawFast(PATHS.BorderClass, ui.Outer)
    local rowHBox = CreateRawFast(PATHS.HorizontalBoxClass, ui.Outer)
    local statusBar = CreateRawFast(PATHS.BorderClass, ui.Outer)
    local statusSize = CreateRawFast(PATHS.SizeBoxClass, ui.Outer)
    if not (Core.IsValidObj(rowBorder) and Core.IsValidObj(rowHBox) and Core.IsValidObj(statusBar) and Core.IsValidObj(statusSize)) then
        return nil
    end

    pcall(function()
        rowBorder:SetBrushColor(STATUS_COLORS.RowBg)
        rowBorder:SetPadding({ Left = 6.0, Top = 6.0, Right = 8.0, Bottom = 6.0 })
        rowBorder:SetToolTipText(Core.MakeText(info.tooltipMsg))
        statusBar:SetBrushColor(info.statusCol)
        statusSize:SetWidthOverride(6.0)
        statusSize:SetHeightOverride(28.0)
    end)
    statusSize:AddChild(statusBar)

    local stSlot = rowHBox:AddChildToHorizontalBox(statusSize)
    if Core.IsValidObj(stSlot) then
        pcall(function()
            stSlot:SetVerticalAlignment(2)
            stSlot:SetPadding({ Left = 0.0, Top = 0.0, Right = 8.0, Bottom = 0.0 })
        end)
    end

    local statusTxt = nil
    local nameTxt = CreateUserWidgetFast(PATHS.WBPTextClass, ui.Window, ui.PC)
    if Core.IsValidObj(nameTxt) then
        pcall(function()
            nameTxt:SetSize(12)
            nameTxt:SetText(Core.MakeText(entry.Name))
        end)
        local nameCol = CreateRawFast(PATHS.VerticalBoxClass, ui.Outer)
        statusTxt = CreateUserWidgetFast(PATHS.WBPTextClass, ui.Window, ui.PC)
        if Core.IsValidObj(nameCol) and Core.IsValidObj(statusTxt) then
            pcall(function()
                statusTxt:SetSize(9)
                statusTxt:SetText(Core.MakeText(info.statusLabel or ""))
                if Core.IsValidObj(statusTxt.TextBlock) then
                    statusTxt.TextBlock:SetColorAndOpacity({ SpecifiedColor = info.statusCol, ColorUseRule = 0 })
                end
            end)
            nameCol:AddChildToVerticalBox(nameTxt)
            nameCol:AddChildToVerticalBox(statusTxt)
        end
        local nBox = CreateRawFast(PATHS.SizeBoxClass, ui.Outer)
        pcall(function() nBox:SetWidthOverride(130.0) end)
        nBox:AddChild(Core.IsValidObj(nameCol) and nameCol or nameTxt)
        local nSlot = rowHBox:AddChildToHorizontalBox(nBox)
        if Core.IsValidObj(nSlot) then
            pcall(function() nSlot:SetVerticalAlignment(2) end)
        end
    end

    local inputChips = {}
    for _, inp in ipairs(entry.Inputs) do
        local isDef = IsInputInDeficit(inp.Item, prodRates, consRates)
        local chipTint = isDef and STATUS_COLORS.Red or nil
        local rateTxt = AddItemRateChip(rowHBox, ui.Window, ui.PC, ui.Outer, inp.Item, inp.Rate, chipTint)
        inputChips[#inputChips + 1] = { Item = inp.Item, RateTxt = rateTxt }
    end

    if #entry.Inputs > 0 and #entry.Outputs > 0 then
        local arrowTxt = CreateUserWidgetFast(PATHS.WBPTextClass, ui.Window, ui.PC)
        if Core.IsValidObj(arrowTxt) then
            pcall(function()
                arrowTxt:SetSize(13)
                arrowTxt:SetText(Core.MakeText("→"))
            end)
            local aSlot = rowHBox:AddChildToHorizontalBox(arrowTxt)
            if Core.IsValidObj(aSlot) then
                pcall(function()
                    aSlot:SetVerticalAlignment(2)
                    aSlot:SetPadding({ Left = 2.0, Top = 0.0, Right = 10.0, Bottom = 0.0 })
                end)
            end
        end
    end

    for _, outp in ipairs(entry.Outputs) do
        AddItemRateChip(rowHBox, ui.Window, ui.PC, ui.Outer, outp.Item, outp.Rate, STATUS_COLORS.Green)
    end

    rowBorder:AddChild(rowHBox)
    local rSlot = ui.MachListBox:AddChildToVerticalBox(rowBorder)
    if Core.IsValidObj(rSlot) then
        pcall(function() rSlot:SetPadding({ Left = 0.0, Top = 2.0, Right = 0.0, Bottom = 2.0 }) end)
    end
    return {
        RowBorder = rowBorder,
        StatusBar = statusBar,
        StatusTxt = statusTxt,
        InputChips = inputChips,
    }
end

local function PopulateMachinesSection(ui, assemblers, prodRates, consRates)
    if not ui or not Core.IsValidObj(ui.Window) or not Core.IsValidObj(ui.MachListBox) then return end

    local computed = {}
    local sigParts = {}
    local structParts = {}
    for idx, entry in ipairs(assemblers) do
        local statusCol, statusLabel, tooltipMsg, rowSig = ComputeAssemblerStatus(entry, prodRates, consRates)
        computed[idx] = { statusCol = statusCol, statusLabel = statusLabel, tooltipMsg = tooltipMsg }
        sigParts[idx] = rowSig
        local inKeys = {}
        for _, inp in ipairs(entry.Inputs) do
            inKeys[#inKeys + 1] = string.format("%s=%.1f", GetItemKey(inp.Item) or "?", inp.Rate or 0.0)
        end
        local outKeys = {}
        for _, outp in ipairs(entry.Outputs) do
            outKeys[#outKeys + 1] = string.format("%s=%.1f", GetItemKey(outp.Item) or "?", outp.Rate or 0.0)
        end
        structParts[idx] = string.format("%s|%s|%s|%s",
            tostring(entry.Addr or entry.Name), tostring(entry.HasRecipe),
            table.concat(inKeys, ","), table.concat(outKeys, ","))
    end
    local sig = table.concat(sigParts, "||")
    if ui.LastMachinesSig == sig then return end
    ui.LastMachinesSig = sig

    if Core.IsValidObj(ui.MachHeader) then
        pcall(function()
            ui.MachHeader:SetText(Core.MakeText(string.format("Production (%d)", #assemblers)))
        end)
    end

    -- Fast in-place update when machine list & recipes haven't changed (avoids rebuilding thousands of widgets)
    local structSig = table.concat(structParts, "||")
    if ui.LastMachinesStructSig == structSig and ui.MachineRows and #ui.MachineRows == #assemblers and not ui.MachStreamActive then
        local allOk = true
        for idx, info in ipairs(computed) do
            local rw = ui.MachineRows[idx]
            if rw and Core.IsValidObj(rw.RowBorder) and Core.IsValidObj(rw.StatusBar) then
                pcall(function()
                    rw.RowBorder:SetToolTipText(Core.MakeText(info.tooltipMsg))
                    rw.StatusBar:SetBrushColor(info.statusCol)
                    if Core.IsValidObj(rw.StatusTxt) then
                        rw.StatusTxt:SetText(Core.MakeText(info.statusLabel or ""))
                        if Core.IsValidObj(rw.StatusTxt.TextBlock) then
                            rw.StatusTxt.TextBlock:SetColorAndOpacity({ SpecifiedColor = info.statusCol, ColorUseRule = 0 })
                        end
                    end
                    if rw.InputChips then
                        for _, chip in ipairs(rw.InputChips) do
                            if Core.IsValidObj(chip.RateTxt) and Core.IsValidObj(chip.RateTxt.TextBlock) then
                                local isDef = IsInputInDeficit(chip.Item, prodRates, consRates)
                                local col = isDef and STATUS_COLORS.Red or COLOR_DEFAULT_RATE
                                chip.RateTxt.TextBlock:SetColorAndOpacity({ SpecifiedColor = col, ColorUseRule = 0 })
                            end
                        end
                    end
                end)
            else
                allOk = false
                break
            end
        end
        if allOk then return end
    end

    ui.LastMachinesStructSig = structSig
    ui.MachStreamGen = (ui.MachStreamGen or 0) + 1
    local myGen = ui.MachStreamGen
    ui.MachineRows = {}

    local savedOffset = 0.0
    if Core.IsValidObj(ui.MachScroll) and ui.MachScroll.GetScrollOffset then
        pcall(function() savedOffset = tonumber(ui.MachScroll:GetScrollOffset()) or 0.0 end)
    end

    pcall(function()
        if ui.MachListBox.ClearChildren then ui.MachListBox:ClearChildren() end
    end)

    local total = #assemblers
    if total == 0 then
        ui.MachStreamActive = false
        return
    end

    -- Stream machine rows in time-budgeted batches so opening Logistics never freezes the game thread
    ui.MachStreamActive = true
    local nextIdx = 1
    local function StreamBatch()
        if ActiveLogisticsUI ~= ui or ui.MachStreamGen ~= myGen or not Core.IsValidObj(ui.Window) or not Core.IsValidObj(ui.MachListBox) then
            return
        end
        local tStart = os.clock()
        local builtThisFrame = 0
        while nextIdx <= total do
            local entry = assemblers[nextIdx]
            local info = computed[nextIdx]
            ui.MachineRows[nextIdx] = BuildMachineRow(ui, entry, info, prodRates, consRates)
            nextIdx = nextIdx + 1
            builtThisFrame = builtThisFrame + 1
            if builtThisFrame >= 2 and ((os.clock() - tStart) >= 0.0025 or builtThisFrame >= 10) then
                break
            end
        end

        if nextIdx <= total then
            ExecuteInGameThreadAfterFrames(1, StreamBatch)
        else
            ui.MachStreamActive = false
            if Core.IsValidObj(ui.MachScroll) and ui.MachScroll.SetScrollOffset and savedOffset > 0.0 then
                pcall(function() ui.MachScroll:SetScrollOffset(savedOffset) end)
            end
        end
    end

    StreamBatch()
end

local function RefreshLogisticsUI(ui)
    if not ui or not Core.IsValidObj(ui.Window) then return false end
    if ui.CollectActive then return true end
    local pc = Core.IsValidObj(ui.PC) and ui.PC or Core.GetLocalPlayerController()
    local station, walkFrame = ui.Station, ui.WalkFrame
    if Core.IsValidObj(pc) then
        local inSt, curWalk, curSt = StationData.IsPlayerInStation(pc)
        if inSt then
            if Core.IsValidObj(curSt) then station = curSt end
            if Core.IsValidObj(curWalk) then walkFrame = curWalk end
            ui.Station = station
            ui.WalkFrame = walkFrame
        end
    end

    ui.CollectActive = true
    ui.RefreshGen = (ui.RefreshGen or 0) + 1
    local myRefGen = ui.RefreshGen
    local function isCancelled()
        return (not ActiveLogisticsVisible) or ActiveLogisticsUI ~= ui or ui.RefreshGen ~= myRefGen or not Core.IsValidObj(ui.Window)
    end

    CollectStationLogisticsDataAsync(station, walkFrame, isCancelled, function(items, assemblers, prodRates, consRates, prodTotals)
        ui.CollectActive = false
        if isCancelled() then return end
        PopulateStorageSection(ui, items)
        PopulateTotalProductionSection(ui, prodTotals)
        PopulateMachinesSection(ui, assemblers, prodRates, consRates)
    end)
    return true
end

local function StartLogisticsLivePoll(win, ui)
    local function PollTick()
        if not ActiveLogisticsVisible or ActiveLogisticsWin ~= win or ActiveLogisticsUI ~= ui or not Core.IsValidObj(win) then
            return
        end
        local openAndVisible = false
        pcall(function()
            openAndVisible = (win:IsInViewport() == true) and (win:IsVisible() == true)
        end)
        if not openAndVisible then
            CloseLogisticsWindow()
            return
        end

        if not ui.MachStreamActive and not ui.CollectActive then
            pcall(RefreshLogisticsUI, ui)
        end
        ExecuteInGameThreadWithDelay(2500, PollTick)
    end

    ExecuteInGameThreadWithDelay(2500, PollTick)
end

local function OpenLogisticsWindow()
    local pc = Core.GetLocalPlayerController()
    if not Core.IsValidObj(pc) then return end

    local inStation, walkFrame, station = StationData.IsPlayerInStation(pc)
    if not inStation and not Core.IsValidObj(station) then
        Core.Log("Logistics: player is not in a station")
        return
    end

    if Core.IsValidObj(ActiveLogisticsWin) and ActiveLogisticsUI then
        local win = ActiveLogisticsWin
        ActiveLogisticsVisible = true
        ActiveLogisticsUI.PC = pc
        ActiveLogisticsUI.Station = station
        ActiveLogisticsUI.WalkFrame = walkFrame
        pcall(function()
            local inVp = win.IsInViewport and win:IsInViewport()
            if not inVp then
                win:AddToViewport(50)
                win:SetAnchorsInViewport({ Minimum = { X = 0.22, Y = 0.08 }, Maximum = { X = 0.78, Y = 0.92 } })
            end
            win:SetVisibility(0)
        end)
        SetLogisticsCursorMode(pc, win, true)
        RefreshLogisticsUI(ActiveLogisticsUI)
        StartLogisticsLivePoll(win, ActiveLogisticsUI)
        return
    end

    local win = CreateUserWidgetFast(PATHS.WindowBaseClass, pc, pc)
    if not Core.IsValidObj(win) then
        Core.Log("Logistics: failed to construct WBP_WindowBase_C")
        return
    end

    ActiveLogisticsWin = win
    ActiveLogisticsVisible = true
    local outer = Core.GetWidgetOuter(win)

    pcall(function()
        win:SetWindowName(Core.MakeText("Logistics"))
        win:AddToViewport(50)
        win:SetAnchorsInViewport({ Minimum = { X = 0.22, Y = 0.08 }, Maximum = { X = 0.78, Y = 0.92 } })
    end)
    SetLogisticsCursorMode(pc, win, true)

    if Core.IsValidObj(win.WBP_WindowHeader) and Core.IsValidObj(win.WBP_WindowHeader.CloseButton) then
        Core.RegisterWBPButtonClick(win.WBP_WindowHeader.CloseButton, function()
            ExecuteInGameThreadWithDelay(10, CloseLogisticsWindow)
        end)
    end

    local rootBox = CreateRawFast(PATHS.VerticalBoxClass, outer)
    local mainHBox = CreateRawFast(PATHS.HorizontalBoxClass, outer)
    if not (Core.IsValidObj(rootBox) and Core.IsValidObj(mainHBox)) then return end

    local attached = false
    if Core.IsValidObj(win.Content) then
        local okC = pcall(function() win.Content:AddChild(rootBox) end)
        if okC then attached = true end
    end
    if not attached and Core.IsValidObj(win.ContentBorder) then
        pcall(function() win.ContentBorder:AddChild(rootBox) end)
    end
    pcall(function() win:SetContentForSlot(FName("Content"), rootBox) end)

    -- Left Column: Storage Grid + Total Production Rates
    local leftVBox = Core.CreateRawWidget(PATHS.VerticalBoxClass, outer)
    local invHeader = Core.CreateUserWidget(PATHS.WBPTextClass, win, pc)
    local invScroll = Core.CreateRawWidget(PATHS.ScrollBoxClass, outer)
    local invWrap = Core.CreateRawWidget(PATHS.WrapBoxClass, outer)

    if Core.IsValidObj(invHeader) then
        pcall(function()
            invHeader:SetSize(14)
            invHeader:SetText(Core.MakeText("Storage (0)"))
        end)
        leftVBox:AddChildToVerticalBox(invHeader)
    end

    if Core.IsValidObj(invWrap) and Core.IsValidObj(invScroll) then
        pcall(function()
            invWrap:SetInnerSlotPadding({ X = 4.0, Y = 4.0 })
        end)
        invScroll:AddChild(invWrap)
        local sBoxSlot = leftVBox:AddChildToVerticalBox(invScroll)
        if Core.IsValidObj(sBoxSlot) then
            pcall(function() sBoxSlot:SetSize({ Value = 0.5, SizeRule = 1 }) end)
        end
    end

    local totHeader = Core.CreateUserWidget(PATHS.WBPTextClass, win, pc)
    local totScroll = Core.CreateRawWidget(PATHS.ScrollBoxClass, outer)
    local totListBox = Core.CreateRawWidget(PATHS.VerticalBoxClass, outer)
    if Core.IsValidObj(totHeader) then
        pcall(function()
            totHeader:SetSize(14)
            totHeader:SetText(Core.MakeText("Total Production (0)"))
        end)
        local thSlot = leftVBox:AddChildToVerticalBox(totHeader)
        if Core.IsValidObj(thSlot) then
            pcall(function() thSlot:SetPadding({ Left = 0.0, Top = 10.0, Right = 0.0, Bottom = 4.0 }) end)
        end
    end

    if Core.IsValidObj(totListBox) and Core.IsValidObj(totScroll) then
        totScroll:AddChild(totListBox)
        local tBoxSlot = leftVBox:AddChildToVerticalBox(totScroll)
        if Core.IsValidObj(tBoxSlot) then
            pcall(function() tBoxSlot:SetSize({ Value = 0.5, SizeRule = 1 }) end)
        end
    end

    local leftSlot = mainHBox:AddChildToHorizontalBox(leftVBox)
    if Core.IsValidObj(leftSlot) then
        pcall(function()
            leftSlot:SetSize({ Value = 0.36, SizeRule = 1 })
            leftSlot:SetVerticalAlignment(0)
            leftSlot:SetPadding({ Left = 8.0, Top = 8.0, Right = 16.0, Bottom = 8.0 })
        end)
    end

    -- Right Column: Production Machines & Rates
    local rightVBox = Core.CreateRawWidget(PATHS.VerticalBoxClass, outer)
    local machHeader = Core.CreateUserWidget(PATHS.WBPTextClass, win, pc)
    local machScroll = Core.CreateRawWidget(PATHS.ScrollBoxClass, outer)
    local machListBox = Core.CreateRawWidget(PATHS.VerticalBoxClass, outer)

    if Core.IsValidObj(machHeader) then
        pcall(function()
            machHeader:SetSize(14)
            machHeader:SetText(Core.MakeText("Production (0)"))
        end)
        rightVBox:AddChildToVerticalBox(machHeader)
    end

    if Core.IsValidObj(machListBox) and Core.IsValidObj(machScroll) then
        machScroll:AddChild(machListBox)
        local mBoxSlot = rightVBox:AddChildToVerticalBox(machScroll)
        if Core.IsValidObj(mBoxSlot) then
            pcall(function() mBoxSlot:SetSize({ Value = 1.0, SizeRule = 1 }) end)
        end
    end

    local rightSlot = mainHBox:AddChildToHorizontalBox(rightVBox)
    if Core.IsValidObj(rightSlot) then
        pcall(function()
            rightSlot:SetSize({ Value = 0.64, SizeRule = 1 })
            rightSlot:SetVerticalAlignment(0)
            rightSlot:SetPadding({ Left = 8.0, Top = 8.0, Right = 8.0, Bottom = 8.0 })
        end)
    end

    local mainSlot = rootBox:AddChildToVerticalBox(mainHBox)
    if Core.IsValidObj(mainSlot) then
        pcall(function()
            mainSlot:SetSize({ Value = 1.0, SizeRule = 1 })
            mainSlot:SetHorizontalAlignment(0)
            mainSlot:SetVerticalAlignment(0)
        end)
    end

    local ui = {
        Window = win,
        PC = pc,
        Outer = outer,
        Station = station,
        WalkFrame = walkFrame,
        InvHeader = invHeader,
        InvScroll = invScroll,
        InvWrap = invWrap,
        TotHeader = totHeader,
        TotScroll = totScroll,
        TotListBox = totListBox,
        MachHeader = machHeader,
        MachScroll = machScroll,
        MachListBox = machListBox,
    }
    ActiveLogisticsUI = ui
    RefreshLogisticsUI(ui)
    StartLogisticsLivePoll(win, ui)
end

local function ToggleLogistics()
    if not Core.IsFeatureEnabled("Logistics") then
        if Core.IsValidObj(ActiveLogisticsWin) then CloseLogisticsWindow() end
        return
    end
    if Core.IsSelectingAnyRegisteredKeybind()
        or Core.IsAnyTextInputFocused()
    then
        return
    end

    if ActiveLogisticsVisible and Core.IsValidObj(ActiveLogisticsWin) then
        CloseLogisticsWindow()
        return
    end

    if not Core.IsGameplayInputAllowed() then
        return
    end

    OpenLogisticsWindow()
end

--------------------------------------------------------------------------------
-- Feature Lifecycle
--------------------------------------------------------------------------------

Feature.WatchWidgets = {
    WBP_CharacterHUD_C = function(hud)
        HudIndicator.EnsureForHud(hud)
    end,
}

function Feature.Init()
    Core.RegisterConfigurableKeybind({
        ConfigKey     = "LogisticsKey",
        DefaultKey    = DEFAULT_KEY,
        MappingName   = MAPPING_NAME,
        Label         = "Logistics",
        AllowCursorUI = true,
        OnPress       = ToggleLogistics,
        OnChanged     = UpdateAllHudKeyIndicators,
    })
    if Key and Key.ESCAPE then
        RegisterKeyBind(Key.ESCAPE, function()
            if ActiveLogisticsVisible and Core.IsValidObj(ActiveLogisticsWin) then
                ExecuteInGameThread(CloseLogisticsWindow)
            end
        end)
    end
end

function Feature.RegisterHooks()
    Core.TryRegisterHook(
        "WindowBase_CloseWindow_Logistics",
        "/Game/Blueprints/Widgets/Basic/WBP_WindowBase.WBP_WindowBase_C:BndEvt__WBP_WindowBase_WBP_WindowHeader_K2Node_ComponentBoundEvent_1_CloseWindow__DelegateSignature",
        function(Context)
            local w = Context:get()
            if Core.IsValidObj(w) and Core.IsValidObj(ActiveLogisticsWin) and w:GetAddress() == ActiveLogisticsWin:GetAddress() then
                CloseLogisticsWindow()
            end
        end
    )
    HudIndicator.RegisterHooks()
end

function Feature.OnToggle(enabled)
    if not enabled and Core.IsValidObj(ActiveLogisticsWin) then
        CloseLogisticsWindow()
    end
    UpdateAllHudKeyIndicators()
end

function Feature.OnMapLoad()
    DestroyLogisticsWindow()
    StationData.InvalidateCaches()
    HudIndicator.PruneCaches()
    CachedWidgetClasses = {}
    CachedRecipeMeta = {}
    CachedWblCDO = nil
end

function Feature.PruneCaches()
    HudIndicator.PruneCaches()
    if ActiveLogisticsWin and not Core.IsValidObj(ActiveLogisticsWin) then
        ActiveLogisticsWin = nil
        ActiveLogisticsUI = nil
    end
end

return Feature
