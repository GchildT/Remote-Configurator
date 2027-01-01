local ui = loadScript and assert(loadScript("/SCRIPTS/TOOLS/BFDash/ui.lua"))() or dofile("src/SCRIPTS/TOOLS/BFDash/ui.lua")
local mspMsgs = loadScript and assert(loadScript("/SCRIPTS/TOOLS/BFDash/mspMsgs.lua"))() or dofile("src/SCRIPTS/TOOLS/BFDash/mspMsgs.lua")

local M = {}

-- The usual analog bands (MHz), shown when the flight controller has no VTX
-- table of its own.
local STANDARD_BANDS = {
    { letter = "A", freqs = { 5865, 5845, 5825, 5805, 5785, 5765, 5745, 5725 } },
    { letter = "B", freqs = { 5733, 5752, 5771, 5790, 5809, 5828, 5847, 5866 } },
    { letter = "E", freqs = { 5705, 5685, 5665, 5645, 5885, 5905, 5925, 5945 } },
    { letter = "F", freqs = { 5740, 5760, 5780, 5800, 5820, 5840, 5860, 5880 } },
    { letter = "R", freqs = { 5658, 5695, 5732, 5769, 5806, 5843, 5880, 5917 } },
}

-- Layout: a grid of every band and channel, then the power buttons, between
-- the header and the status line.
local NOTE_Y = 44                  -- channel numbers, or the no-table note
local GRID_Y = 62
local LABEL_W, GRID_X = 24, 28
local GRID_W = LCD_W - GRID_X - 4
local POWER_H = 34
local POWER_Y = LCD_H - 24 - POWER_H - 4
local GRID_H = POWER_Y - 24 - GRID_Y -- 24px for the "Power" caption

local phase = "idle" -- idle | loading | ready
local config, table_, queue, step

function M.create()
    phase = "idle"
    config, table_, queue, step = nil, nil, nil, 0
end

function M.update(state, armed)
    if phase == "idle" and state:get("vtx") == nil then
        M.create()
        phase = "loading"
    end
end

function M.beginSave(session, state)
    session:request(mspMsgs.CMD.SET_VTX_CONFIG, mspMsgs.encodeVtxConfigSet(state:get("vtx")))
end

local function finish(state)
    if #table_.bands == 0 then
        table_ = { bands = STANDARD_BANDS, powers = {}, standard = true }
    end
    state:load("vtx", config)
    phase = "ready"
end

-- Handles the reply to the current step; returns false if it wasn't that reply.
local function accept(cmd, payload)
    if step == 0 then
        if cmd ~= mspMsgs.CMD.VTX_CONFIG then
            return false
        end
        config = mspMsgs.decodeVtxConfig(payload)
        -- lowPowerDisarm and pitModeFreq aren't editable here but have to go
        -- back unchanged with a SET.
        config.lowPowerDisarm = string.byte(payload, 9) or 0
        config.pitModeFreq = (string.byte(payload, 10) or 0) + (string.byte(payload, 11) or 0) * 256
        table_ = { bands = {}, powers = {} }
        queue = {}
        if (string.byte(payload, 12) or 0) ~= 0 then
            for i = 1, string.byte(payload, 13) or 0 do
                queue[#queue + 1] = { cmd = mspMsgs.CMD.VTXTABLE_BAND, index = i }
            end
            for i = 1, string.byte(payload, 15) or 0 do
                queue[#queue + 1] = { cmd = mspMsgs.CMD.VTXTABLE_POWERLEVEL, index = i }
            end
        end
        return true
    end

    local wanted = queue[step]
    -- Both replies start with the index asked for.
    if cmd ~= wanted.cmd or string.byte(payload, 1) ~= wanted.index then
        return false
    end
    if cmd == mspMsgs.CMD.VTXTABLE_BAND then
        table_.bands[wanted.index] = mspMsgs.decodeVtxTableBand(payload)
    else
        table_.powers[wanted.index] = mspMsgs.decodeVtxTablePower(payload)
    end
    return true
end

local function load(session, state, nowMs)
    local status = session:poll(nowMs)
    if status == "done" then
        local cmd, payload = session:result()
        if accept(cmd, payload) then
            step = step + 1
            if step > #queue then
                finish(state)
            end
        end
    elseif status == "timeout" or status == "error" then
        session:reset()
    elseif status == "idle" then
        if step == 0 then
            session:request(mspMsgs.CMD.VTX_CONFIG, "")
        else
            session:request(queue[step].cmd, string.char(queue[step].index))
        end
    end
end

-- True when this tap landed in the box.
local function hit(touchState, x, y, w, h)
    return touchState ~= nil and touchState.x >= x and touchState.x < x + w
        and touchState.y >= y and touchState.y < y + h
end

local function button(x, y, w, h, text, textX, fill, textColor)
    lcd.drawFilledRectangle(x, y, w, h, fill)
    lcd.drawText(x + textX, ui.textY(y, h), text, textColor or ui.TEXT)
end

local SELECTED = lcd.RGB(40, 110, 220)
local PIT_ON = lcd.RGB(230, 140, 20)

local function drawGrid(values, state, touchState)
    local columns = 8
    for _, band in ipairs(table_.bands) do
        columns = math.max(columns, #band.freqs)
    end
    local cellW = math.floor(GRID_W / columns)
    local rowH = math.floor(GRID_H / #table_.bands)

    if table_.standard then
        lcd.drawText(4, NOTE_Y, "No VTX table on the drone: plain frequencies", ui.FOCUS)
    else
        for c = 1, columns do
            lcd.drawText(GRID_X + (c - 1) * cellW + math.floor(cellW / 2) - 4, NOTE_Y, tostring(c), ui.DIM)
        end
    end

    for b, band in ipairs(table_.bands) do
        local y = GRID_Y + (b - 1) * rowH
        lcd.drawText(8, ui.textY(y, rowH - 2), band.letter, ui.DIM)
        for c, freq in ipairs(band.freqs) do
            local x = GRID_X + (c - 1) * cellW
            local selected
            if values.band == 0 then
                selected = freq ~= 0 and values.freq == freq
            else
                selected = values.band == b and values.channel == c
            end
            -- A 0 in a table means the slot isn't offered.
            button(x, y, cellW - 3, rowH - 2, freq == 0 and "--" or tostring(freq),
                math.floor(cellW / 2) - 20, selected and SELECTED or ui.PANEL, freq == 0 and ui.DIM or ui.TEXT)
            if freq ~= 0 and hit(touchState, x, y, cellW, rowH) then
                if table_.standard then
                    -- No table to look a band/channel up in: send the frequency.
                    state:setField("vtx", "band", 0)
                    state:setField("vtx", "channel", 0)
                else
                    state:setField("vtx", "band", b)
                    state:setField("vtx", "channel", c)
                end
                state:setField("vtx", "freq", freq)
            end
        end
    end
end

local function drawPower(values, state, touchState)
    local count = #table_.powers
    local slots = math.max(count, 3) + 1 -- the last one is pit mode
    local w = math.floor((LCD_W - 4) / slots)
    if count == 0 then
        lcd.drawText(8, ui.textY(POWER_Y, POWER_H), "Power levels need a VTX table", ui.DIM)
    else
        lcd.drawText(8, POWER_Y - 22, "Power", ui.DIM)
    end
    for i, label in ipairs(table_.powers) do
        local x = 4 + (i - 1) * w
        button(x, POWER_Y, w - 4, POWER_H, label, math.floor(w / 2) - 16,
            values.power == i and SELECTED or ui.PANEL)
        if hit(touchState, x, POWER_Y, w, POWER_H) then
            state:setField("vtx", "power", i)
        end
    end

    local x = 4 + (slots - 1) * w
    local pit = values.pitmode ~= 0
    button(x, POWER_Y, w - 4, POWER_H, pit and "Pit: on" or "Pit: off", math.floor(w / 2) - 30,
        pit and PIT_ON or ui.PANEL)
    if hit(touchState, x, POWER_Y, w, POWER_H) then
        state:setField("vtx", "pitmode", pit and 0 or 1)
    end
end

function M.event(event, touchState, state, session, nowMs, armed)
    if phase == "loading" then
        load(session, state, nowMs)
    end

    if phase ~= "ready" then
        local text = "Loading VTX settings..."
        if queue and step > 0 then
            text = "Reading VTX table, " .. step .. " of " .. #queue
        end
        lcd.drawText(10, GRID_Y, text, ui.TEXT)
        return
    end

    local values = state:get("vtx")
    if armed then
        touchState = nil
    end
    drawGrid(values, state, touchState)
    drawPower(state:get("vtx"), state, touchState)
end

return M
