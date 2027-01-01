-- Explicit RGB colors rather than named constants (RED/WHITE/BLUE/GREY/GREEN):
-- this project could not confirm from source exactly how EdgeTX's named color
-- constants are exposed to scripts (which global table, if any), and an
-- earlier version of this script rendered a solid but completely blank
-- screen with no error -- consistent with drawText calls silently resolving
-- to an invisible default color. lcd.RGB(r,g,b) is confirmed to exist
-- (radio/src/lua/api_colorlcd.cpp: LROT_FUNCENTRY(RGB, luaRGB)) and removes
-- the ambiguity entirely.
local COLOR_BLACK = lcd.RGB(0, 0, 0)
local COLOR_WHITE = lcd.RGB(255, 255, 255)
local COLOR_RED = lcd.RGB(220, 30, 30)
local COLOR_GREEN = lcd.RGB(30, 170, 60)
local COLOR_BLUE = lcd.RGB(40, 110, 220)
local COLOR_GREY = lcd.RGB(130, 130, 130)
local COLOR_ORANGE = lcd.RGB(230, 140, 20)

-- DIAGNOSTIC WRAPPER: everything that can fail at load time (module includes,
-- constructing the app table) runs inside a pcall. If ANY of it throws, init()
-- and run() below fall back to drawing the actual error message on screen
-- instead of the radio silently doing nothing. Remove this wrapper once the
-- script is confirmed loading cleanly on real hardware.
local msp, mspMsgs, stateMod, safety
local pidsPage, ratesPage, ratesCurvesPage, globalFiltersPage, profileFiltersPage, vtxPage, throttlePage
local CRSF_FRAMETYPE_MSP_RESP
local REQUEST_TIMEOUT_MS
local MIN_API_MAJOR, MIN_API_MINOR
local pageKeys, pageByKey, SET_CMD_BY_KEY, PAGE_LABEL_BY_KEY, PROFILE_TYPE_PAGE_KEYS, SCREENS, TILES
local filtersShared, droneView, drone
local nextAttitudeMs = 0
local app

local setupOk, setupErr = pcall(function()
    local loader = loadScript and assert(loadScript("/SCRIPTS/TOOLS/BFDash/loader.lua"))() or dofile("src/SCRIPTS/TOOLS/BFDash/loader.lua")
    local include = loader.include

    msp = include("transport/msp.lua")
    mspMsgs = include("mspMsgs.lua")
    stateMod = include("state.lua")
    safety = include("safety.lua")

    pidsPage = include("pages/pids.lua")
    ratesPage = include("pages/rates.lua")
    ratesCurvesPage = include("pages/ratesCurves.lua")
    globalFiltersPage = include("pages/globalFilters.lua")
    profileFiltersPage = include("pages/profileFilters.lua")
    vtxPage = include("pages/vtx.lua")
    throttlePage = include("pages/throttle.lua")

    -- filtersShared.lua and ratesShared.lua both carry mutable state (load
    -- phase) that MUST be the exact same instance for the two tabs that
    -- share it -- loadScript()/dofile() have no require()-style caching, so
    -- each tab loading its shared module independently in its own file
    -- would silently create two separate, un-synchronized copies. Load each
    -- exactly once (same pattern as mspMsgs/stateMod/safety/msp above) and
    -- inject that one instance into both of that pair's tabs.
    filtersShared = include("pages/filtersShared.lua")
    droneView = include("droneView.lua")
    drone = droneView.new()
    globalFiltersPage.init(filtersShared)
    profileFiltersPage.init(filtersShared)

    local ratesShared = include("pages/ratesShared.lua")
    ratesPage.init(ratesShared)
    ratesCurvesPage.init(ratesShared)

    CRSF_FRAMETYPE_MSP_RESP = 0x7B
    -- Generous enough to cover a full multi-chunk SET request (the largest,
    -- MSP_SET_SIMPLIFIED_TUNING, needs ~7 chunks): crossfireTelemetryPush()
    -- only actually queues a chunk when EdgeTX's own outgoing telemetry
    -- buffer is free (see transport/msp.lua's Session:poll() note), so a
    -- multi-chunk write can take noticeably longer to actually get on the
    -- air than a single-chunk read, depending on the link's telemetry ratio.
    REQUEST_TIMEOUT_MS = 2000

    -- Minimum MSP API version this project's byte offsets are verified
    -- against (see the connection-check comment below for the full
    -- explanation of why this is an API-version gate, not a firmware-version
    -- gate). MSP_SIMPLIFIED_TUNING ("Added in MSP API 1.44") is the newest
    -- message used here, making 1.44 the true floor; confirmed unchanged
    -- through API 1.48 (Betaflight 2026.6.1).
    MIN_API_MAJOR, MIN_API_MINOR = 1, 44

    -- Rates/Curves and the two Filters pages each share ONE state key and one
    -- underlying MSP buffer -- see pages/ratesShared.lua and
    -- pages/filtersShared.lua's header comments. So there are 5 state keys
    -- behind 7 pages, and each pair lives under one home-screen tile.
    pageKeys = { "pids", "rates", "filters", "vtx", "throttle" }
    pageByKey = { pids = pidsPage, rates = ratesPage, filters = globalFiltersPage, vtx = vtxPage, throttle = throttlePage }

    -- One entry per home-screen tile. `profile` names which profile the
    -- screen's settings belong to (nil for the global VTX settings).
    SCREENS = {
        pids = { title = "PIDs", profile = "pid", tabs = { { page = pidsPage } } },
        rates = { title = "Rates", profile = "rate", tabs = { { label = "Rates", page = ratesPage }, { label = "Curves", page = ratesCurvesPage } } },
        filters = { title = "Filters", profile = "pid", tabs = { { label = "Gyro", page = globalFiltersPage }, { label = "D Term", page = profileFiltersPage } } },
        video = { title = "VTX", tabs = { { page = vtxPage } } },
        motor = { title = "Motor", profile = "pid", tabs = { { page = throttlePage } } },
        profiles = { title = "Profiles" },
    }
    -- Home-screen order, two per row.
    TILES = {
        { screen = "pids", sub = "how it holds" },
        { screen = "rates", sub = "how it turns" },
        { screen = "filters", sub = "noise and heat" },
        { screen = "video", sub = "channel and power" },
        { screen = "motor", sub = "throttle and idle" },
        { screen = "profiles", sub = "switch setups" },
    }

    -- Betaflight tracks PID profile and rate profile as two SEPARATE active
    -- indices (MSP_SELECT_SETTING's RATEPROFILE_MASK bit picks which one a
    -- given SELECT_SETTING call addresses) -- they are not the same "profile
    -- slot" and switching one does not switch the other. This table says
    -- which cached page data depends on which: PIDs/Filters/Motor all read
    -- fields out of the currently-active pidProfile_t, Rates reads out of
    -- the currently-active controlRateConfig_t, and VTX depends on neither
    -- (a single global config, not profile-scoped at all).
    PROFILE_TYPE_PAGE_KEYS = {
        pid = { "pids", "filters", "throttle" },
        rate = { "rates" },
    }

    -- The SET command each page's beginSave() issues. Used to validate that a
    -- response actually belongs to the request we just made before treating it
    -- as a successful write (see the msp session's shared-session hazard).
    SET_CMD_BY_KEY = {
        pids = mspMsgs.CMD.SET_SIMPLIFIED_TUNING,
        rates = mspMsgs.CMD.SET_RC_TUNING,
        filters = mspMsgs.CMD.SET_FILTER_CONFIG,
        vtx = mspMsgs.CMD.SET_VTX_CONFIG,
        throttle = mspMsgs.CMD.SET_PID_ADVANCED,
    }

    -- Human-facing name for each state key, used only in on-screen save-error
    -- text -- "filters"/"throttle" etc. are internal state keys (see
    -- pageKeys above), never shown to a pilot directly. "Filters" covers
    -- both Filt-G/Filt-P (they share this one key -- see filtersShared.lua).
    PAGE_LABEL_BY_KEY = {
        pids = "PIDs",
        rates = "Rates",
        filters = "Filters",
        vtx = "VTX",
        throttle = "Motor",
    }

    app = {
        view = "home", -- "home" or a SCREENS key
        subTab = 1,
        craftName = nil,
        fcVersion = nil,
        -- connecting | connected | unsupported | unsupported_version | disconnected
        connection = "connecting",
        session = msp.new(REQUEST_TIMEOUT_MS),
        arm = safety.new(),
        state = stateMod.new(),
        -- Separate PID and rate profile slots -- see PROFILE_TYPE_PAGE_KEYS
        -- above for why these are tracked independently, not as one "profile".
        pidProfileSlot = 1,
        rateProfileSlot = 1,
    }
end)

--------------------------------------------------------------------------------
-- Layout
--
-- 480x272 screen. Home screen: title bar, status panel on the left, six tiles
-- on the right. Every other screen:
--
--   y   0.. 40  header: back button, title, Undo, Save (or ARMED banner)
--   y  44.. 70  sub-page tabs and which profile is being edited
--   y  72..232  page content (pages own this band; see each page's constants)
--   y 232..272  status line
--------------------------------------------------------------------------------
local HEADER_H = 40
local BACK_W = 48
local BTN_Y, BTN_H = 4, 32
local BTN_UNDO_X, BTN_UNDO_W = 286, 90
local BTN_SAVE_X, BTN_SAVE_W = 382, 94
local SUB_Y, SUB_H, SUB_W = 44, 26, 100
local FOOTER_H = 24
local FOOTER_Y = LCD_H - FOOTER_H

local PANEL_X, PANEL_W = 4, 164
local TILE_X, TILE_W, TILE_GAP = 174, 149, 5
local TILE_Y = 32
local TILE_H = math.floor((FOOTER_Y - TILE_Y - 4 - 2 * TILE_GAP) / 3)
-- The drone gets whatever the panel's text block (bottom 88px) leaves.
local PANEL_H = 3 * TILE_H + 2 * TILE_GAP
local DRONE_H = PANEL_H - 88
local DRONE_CX, DRONE_CY = PANEL_X + math.floor(PANEL_W / 2), TILE_Y + math.floor(DRONE_H / 2)
local DRONE_SCALE = math.min(34, math.floor(DRONE_H / 4))

-- Profiles screen: two rows of four large buttons.
local SLOT_X, SLOT_W, SLOT_STEP = 8, 110, 118
local SLOT_H = math.floor((LCD_H - 140) / 2)
local PID_SLOT_Y = 74
local RATE_SLOT_Y = PID_SLOT_Y + SLOT_H + 36

local COLOR_PANEL = lcd.RGB(26, 32, 44)
local COLOR_DIM = lcd.RGB(160, 170, 185)
local COLOR_ACCENT = lcd.RGB(40, 170, 220)
local FONT_SMALL = SMLSIZE or 0
local FONT_BOLD = BOLD or 0

-- Profile-switch confirmation overlay: a profile tap doesn't switch anything
-- by itself any more (see handleProfileTouch/handleProfileConfirmTouch
-- below) -- it only opens this, and the actual MSP_SELECT_SETTING only goes
-- out once the pilot taps "Switch" here. Sits in the content band, below the
-- profile row and above the footer, so it never overlaps either.
--
-- A small CONFIRM_Y gap below the profile row (rather than butting right up
-- against it) and generous spacing between the two text lines and the button
-- row below -- an earlier version packed these close enough that the
-- "Switch"/"Cancel" buttons visibly overlapped the second text line on real
-- hardware (EdgeTX's default font renders taller than that spacing assumed).
local CONFIRM_Y = math.floor((LCD_H - 130) / 2) -- centred; the box is 130 tall
local CONFIRM_TITLE_Y = CONFIRM_Y + 14
local CONFIRM_LINE1_Y = CONFIRM_Y + 38
local CONFIRM_LINE2_Y = CONFIRM_Y + 58
local CONFIRM_BTN_Y = CONFIRM_Y + 84
local CONFIRM_BTN_H = 32
local CONFIRM_H = (CONFIRM_BTN_Y + CONFIRM_BTN_H + 14) - CONFIRM_Y
local CONFIRM_YES_X, CONFIRM_YES_W = 40, 160
local CONFIRM_NO_X, CONFIRM_NO_W = 280, 160

-- Single shared CRSF pop loop: dispatches MSP_RESP frames to the active
-- session via session:feed(). msp.lua deliberately never calls
-- crossfireTelemetryPop() itself (see Task 3's note) so this is the only
-- consumer of the telemetry queue.
--
-- crossfireTelemetryPop() returns TWO values -- command (number), packet
-- (table of byte values) -- not a single table with .command/.data fields,
-- and returns nothing at all (not nil) when the queue is empty. Confirmed
-- against EdgeTX firmware source (radio/src/lua/api_general.cpp). MSP_RESP
-- packets additionally carry a 2-byte CRSF [destination][origin] prefix
-- (confirmed against Betaflight source, telemetry/crsf.c) that
-- msp.responseTableToChunkString strips before handing the rest to
-- session:feed().
--
-- Arm status does NOT come through this queue: confirmed against EdgeTX
-- firmware source (radio/src/telemetry/crossfire.cpp) that CRSF FLIGHT_MODE
-- (0x21) frames are consumed entirely by EdgeTX's own sensor decoder (into
-- a built-in "FM" text sensor, radio/src/telemetry/sensor_names.h) and never
-- forwarded to the Lua crossfireTelemetryPop() queue at all -- unlike MSP,
-- which has its own separate, always-forwarded queue. So arm status is read
-- via EdgeTX's own decoded sensor with getValue("FM") instead (see
-- pumpArmStatus below), confirmed to return a Lua string for UNIT_TEXT
-- sensors (radio/src/lua/api_general.cpp: luaGetValueAndPush).
local lastReplyMs = nil

local function pumpTelemetry(nowMs)
    while true do
        local command, packet = crossfireTelemetryPop()
        if command == nil then
            break
        end
        if command == CRSF_FRAMETYPE_MSP_RESP then
            lastReplyMs = nowMs
            app.session:feed(msp.responseTableToChunkString(packet))
        end
    end
end

-- getValue("FM") returns the flight-mode text as a string when telemetry is
-- streaming, or the number 0 when it isn't (radio/src/lua/api_general.cpp).
-- feedFlightModeFrame already ignores non-string input safely, but we also
-- explicitly mark stale on that path so the fail-safe re-engages promptly if
-- telemetry drops out, rather than latching onto the last-seen value forever.
local function pumpArmStatus()
    local fm = getValue("FM")
    if type(fm) == "string" then
        app.arm:feedFlightModeFrame(fm)
    else
        app.arm:markStale()
    end
end

--------------------------------------------------------------------------------
-- Connection check: MSP_FC_VARIANT (is it Betaflight?) then MSP_API_VERSION.
--
-- Gates on the MSP *protocol* version, not the human-facing firmware version
-- string. This matters because Betaflight switched from "4.x.y" versioning
-- to calendar versioning ("2026.6.1") at some point after 4.5.x -- a user
-- hit exactly this connecting an FC on the new scheme, which broke the old
-- major==4/minor==5 firmware-version gate outright (MSP_FC_VERSION's 3
-- single-byte fields can't even represent a 4-digit year; Betaflight source,
-- src/main/msp/msp.c, now sends year-2000/month/patch instead of
-- major/minor/patch there). The MSP API version is a different, more stable
-- number Betaflight itself uses to track when individual MSP fields were
-- introduced -- every message this project depends on has been byte-for-byte
-- unchanged since MSP API 1.44 (confirmed directly against Betaflight
-- firmware source for both 4.5.5 and 2026.6.1: MSP_SIMPLIFIED_TUNING,
-- introduced "Added in MSP API 1.44", is the newest message used here, and
-- every other message's fields this project reads/writes are also present
-- and byte-identical between those two versions). Gating on the API version
-- instead is both backward compatible (4.5.3+) and forward compatible with
-- whatever Betaflight ships next, as long as it doesn't remove or reorder
-- these specific fields.
--------------------------------------------------------------------------------
local connectFlow = "variant" -- variant | apiVersion | done
local apiVersionText = nil

-- Governs retrying the initial handshake after a timeout/error, and
-- re-attempting it after a detected disconnect (see RECONNECT_INTERVAL_MS
-- and the stale-telemetry watchdog in runBody below).
local RECONNECT_INTERVAL_MS = 1000
local nextConnectAttemptMs = 0

-- How long the FM sensor (arm status) must go stale while "connected" before
-- this is treated as the flight controller having gone away (unplugged,
-- swapped for a different one, powered off) rather than a single dropped
-- telemetry frame. getValue("FM") already reflects EdgeTX's own sensor
-- staleness timeout, which debounces brief dropouts on its own, so this only
-- needs to guard against acting on one bad tick -- kept short so swapping
-- FCs feels responsive.
-- MSP replies share the return link with flight-mode frames and can crowd them
-- out for a while, so a reply counts as proof of life too.
local DISCONNECT_STALE_MS = 4000
local staleSinceMs = nil

local function checkConnection()
    connectFlow = "variant"
    app.session:request(mspMsgs.CMD.FC_VARIANT, "")
end

-- Extra reads for the home screen once the FC is known to be usable.
-- Replies verified against Betaflight 4.5.1 and 2026.6.1 src/main/msp/msp.c:
-- FC_VERSION's first 3 bytes are major/minor/patch (year-2000/month/patch on
-- calendar releases), NAME is the craft name as raw text, and STATUS_EX holds
-- the active PID profile at byte 10 and rate profile at byte 14 (0-based).
local INFO_STEPS = { mspMsgs and mspMsgs.CMD.FC_VERSION, mspMsgs and mspMsgs.CMD.NAME, mspMsgs and mspMsgs.CMD.STATUS_EX }
local infoIndex = 0

local function startInfoStep(i)
    infoIndex = i
    if INFO_STEPS[i] then
        connectFlow = "info"
        app.session:request(INFO_STEPS[i], "")
    else
        connectFlow = "done"
        app.connection = "connected"
    end
end

local function applyInfo(cmd, payload)
    if cmd == mspMsgs.CMD.FC_VERSION and #payload >= 3 then
        local major, minor, patch = mspMsgs.decodeFcVersion(payload)
        if major >= 25 then
            major = 2000 + major
        end
        app.fcVersion = major .. "." .. minor .. "." .. patch
    elseif cmd == mspMsgs.CMD.NAME then
        local name = string.gsub(payload, "%z", "")
        if name ~= "" then
            app.craftName = string.sub(name, 1, 16)
        end
    elseif cmd == mspMsgs.CMD.STATUS_EX and #payload >= 15 then
        app.pidProfileSlot = string.byte(payload, 11) + 1
        app.rateProfileSlot = string.byte(payload, 15) + 1
    end
end

local function onConnectionResponse(cmd, payload)
    if connectFlow == "variant" then
        if cmd ~= mspMsgs.CMD.FC_VARIANT then
            -- Not our reply; re-ask rather than decoding someone else's payload.
            app.session:request(mspMsgs.CMD.FC_VARIANT, "")
        elseif mspMsgs.isBetaflight(mspMsgs.decodeFcVariant(payload)) then
            connectFlow = "apiVersion"
            app.session:request(mspMsgs.CMD.API_VERSION, "")
        else
            app.connection = "unsupported"
        end
    elseif connectFlow == "apiVersion" then
        if cmd ~= mspMsgs.CMD.API_VERSION then
            app.session:request(mspMsgs.CMD.API_VERSION, "")
        else
            local mspProtocolVersion, apiMajor, apiMinor = mspMsgs.decodeApiVersion(payload)
            apiVersionText = tostring(apiMajor or "?") .. "." .. tostring(apiMinor or "?")
            if apiMajor == MIN_API_MAJOR and apiMinor >= MIN_API_MINOR then
                startInfoStep(1)
            else
                app.connection = "unsupported_version"
            end
        end
    elseif connectFlow == "info" then
        if cmd == INFO_STEPS[infoIndex] then
            applyInfo(cmd, payload)
        end
        startInfoStep(infoIndex + 1)
    end
end

local function pumpConnection(nowMs)
    local status = app.session:poll(nowMs)
    if status == "done" then
        local cmd, payload = app.session:result()
        onConnectionResponse(cmd, payload)
    elseif status == "timeout" or status == "error" then
        app.session:reset()
        if connectFlow == "info" then
            -- The home screen's details are nice to have, never a reason to
            -- refuse the connection: skip whatever this FC won't answer.
            startInfoStep(infoIndex + 1)
        else
            app.connection = "disconnected"
            nextConnectAttemptMs = nowMs + RECONNECT_INTERVAL_MS
        end
    end
end

function init()
    if not setupOk then
        return
    end
    checkConnection()
end

--------------------------------------------------------------------------------
-- Tap consumption: exactly one handler may act on a given tick's tap. Priority
-- is chrome first (tab bar -> profile row -> footer), then the active page's
-- own content, which receives a nil touchState once the tap has been claimed.
--------------------------------------------------------------------------------
local tapConsumed = false

-- EdgeTX's touch event table (radio/src/lua/lua_event.cpp:
-- luaPushTouchEventTable) has fields x, y, tapCount -- there is no `tap`
-- field. touchState is only ever passed to run() at all when the current
-- event is a touch event, so its mere presence already means a touch
-- occurred this tick; that's the correct check here, not a nonexistent
-- boolean field (which was always nil/false and silently blocked all input).
local function tapInRect(touchState, x, y, w, h)
    if tapConsumed or not touchState then
        return false
    end
    return touchState.x >= x and touchState.x < x + w
        and touchState.y >= y and touchState.y < y + h
end

--------------------------------------------------------------------------------
-- Save flow
--
-- Sequential queue over the DIRTY page keys (the msp session handles one
-- request at a time): send each dirty key's SET message and wait for its
-- reply, then issue a single EEPROM_WRITE, and only mark keys clean once that
-- EEPROM_WRITE is itself confirmed. Anything less would either lose edits made
-- on a non-active tab or report "saved" for settings that only reached FC RAM.
--------------------------------------------------------------------------------
-- Declared here (ahead of the profile section below) because handleFooterTouch
-- needs to see it: a Lua closure only captures locals already in scope.
local profileFlow = "idle" -- idle | selecting
local pendingProfileType = nil -- "pid" | "rate"
local pendingSlot = nil

-- A PID/rate profile switch takes effect on the FC immediately (SELECT_
-- SETTING is a RAM-only change), but does NOT survive a power cycle until
-- an EEPROM_WRITE happens -- so it's tracked here as its own kind of
-- "unsaved change", separate from isDirty() on any page's staged field
-- edits, and Save must commit it too. See runBody's footer text and
-- handleFooterTouch's Save-tap gate below.
local profileSwitchPending = false

-- "Leave without saving?" prompt, opened by the back button on unsaved edits.
local leaveFlow = "idle" -- idle | confirming

local saveFlow = "idle" -- idle | confirming | sending | waitSet | eeprom
local saveQueue = nil
local saveIndex = 0
local saveWritten = nil -- keys whose SET was acknowledged, pending EEPROM confirm
local saveError = nil

-- How long the post-save "Saved!" footer confirmation stays up, so a
-- successful save (whether it touched PIDs, Rates, Filters, VTX, or the
-- Motor tab) is positively acknowledged rather than the footer just quietly
-- going blank -- the only prior feedback was "Saving..." disappearing.
local SAVE_CONFIRMATION_MS = 2500
local saveConfirmedUntilMs = nil

local function beginSaveFlow()
    saveQueue = {}
    for _, key in ipairs(pageKeys) do
        -- A key can only be dirty if it was loaded, but guard anyway: never
        -- call beginSave() on a page whose state was never fetched.
        if app.state:isDirty(key) and app.state:get(key) ~= nil then
            saveQueue[#saveQueue + 1] = key
        end
    end
    -- An empty queue still needs to proceed straight to the EEPROM_WRITE
    -- step (pumpSaveFlow's "sending" branch already does that whenever
    -- saveQueue[saveIndex] is nil) when a profile switch is the only thing
    -- that needs persisting -- otherwise Save would silently do nothing for
    -- a switch-with-no-other-edits.
    if #saveQueue == 0 and not profileSwitchPending then
        saveQueue = nil
        return
    end
    saveIndex = 0
    saveWritten = {}
    saveError = nil
    saveConfirmedUntilMs = nil
    saveFlow = "sending"
end

local function failSave(message)
    saveError = message
    saveFlow = "idle"
    saveQueue = nil
    saveWritten = nil
    saveIndex = 0
end

local function pumpSaveFlow(nowMs)
    if saveFlow == "idle" then
        return false
    end

    if app.arm:isArmed() then
        -- The pilot armed mid-save: cancel whatever MSP request is in flight
        -- and abort the queue the same way a timeout/error would, without
        -- marking any key clean.
        app.session:reset()
        failSave("Save stopped: you armed mid-save.")
        return true
    end

    if saveFlow == "sending" then
        saveIndex = saveIndex + 1
        local key = saveQueue[saveIndex]
        if key == nil then
            -- Every dirty key's SET has been acknowledged; commit to EEPROM.
            app.session:request(mspMsgs.CMD.EEPROM_WRITE, "")
            saveFlow = "eeprom"
        else
            pageByKey[key].beginSave(app.session, app.state)
            saveFlow = "waitSet"
        end
        return true

    elseif saveFlow == "waitSet" then
        local status = app.session:poll(nowMs)
        local key = saveQueue[saveIndex]
        if status == "done" then
            local cmd = app.session:result()
            if cmd == SET_CMD_BY_KEY[key] then
                saveWritten[#saveWritten + 1] = key
                saveFlow = "sending"
            else
                -- Unexpected reply: we cannot claim this write landed.
                failSave("Save failed: bad reply (" .. PAGE_LABEL_BY_KEY[key] .. ")")
            end
        elseif status == "timeout" or status == "error" then
            -- Stop the queue: do not skip ahead, and mark nothing clean.
            app.session:reset()
            failSave("Save failed: no response (" .. PAGE_LABEL_BY_KEY[key] .. ")")
        end
        return true

    elseif saveFlow == "eeprom" then
        local status = app.session:poll(nowMs)
        if status == "done" then
            local cmd = app.session:result()
            if cmd == mspMsgs.CMD.EEPROM_WRITE then
                -- Confirmed persisted: only now is it honest to clear the
                -- "unsaved changes" indicator, and only for keys we actually
                -- got a SET acknowledgement for.
                for _, key in ipairs(saveWritten) do
                    app.state:markClean(key)
                end
                -- Whatever PID/rate profile is active right now (it may
                -- have been switched since the last EEPROM_WRITE) is now
                -- persisted too -- this EEPROM_WRITE covers the FC's entire
                -- current RAM state, not just the fields this tool staged.
                profileSwitchPending = false
                saveError = nil
                saveConfirmedUntilMs = nowMs + SAVE_CONFIRMATION_MS
                saveFlow = "idle"
                saveQueue = nil
                saveWritten = nil
                saveIndex = 0
            else
                failSave("Save failed: bad reply finishing save")
            end
        elseif status == "timeout" or status == "error" then
            app.session:reset()
            -- This is the one failure where fields may have already landed in
            -- the FC's RAM (every SET in saveWritten was acknowledged) but
            -- didn't get persisted -- worth telling the pilot not to power
            -- cycle, or those changes revert to whatever was last saved.
            failSave("Save failed: not saved -- avoid power off")
        end
        return true
    end

    return false
end

local function drawFooter(armed, nowMs)
    if armed then
        return
    end
    local y = FOOTER_Y + 3
    if saveError then
        lcd.drawText(10, y, saveError, COLOR_RED)
    elseif saveFlow ~= "idle" and saveFlow ~= "confirming" then
        -- "confirming" deliberately excluded: nothing has been sent to the FC
        -- yet at that point (see drawSaveConfirm/handleSaveConfirmTouch).
        lcd.drawText(10, y, "Saving...", COLOR_WHITE)
    elseif app.state:isAnyDirty() then
        lcd.drawText(10, y, "* unsaved changes", COLOR_WHITE)
    elseif profileSwitchPending then
        local text = "Profile switched -- Save to keep"
        if app.view == "home" then
            text = "Profile switched -- open Profiles to save"
        end
        lcd.drawText(10, y, text, COLOR_ORANGE)
    elseif saveConfirmedUntilMs ~= nil and nowMs < saveConfirmedUntilMs then
        lcd.drawText(10, y, "Saved!", COLOR_GREEN)
    elseif app.view == "video" then
        lcd.drawText(10, y, "Tap a channel or power, then Save", COLOR_GREY)
    elseif app.view == "profiles" then
        lcd.drawText(10, y, "Tap a number to switch profile", COLOR_GREY)
    elseif app.view == "home" and app.linkDropped then
        lcd.drawText(10, y, "The link dropped, so BFDash reconnected", COLOR_ORANGE)
    elseif app.view == "home" then
        lcd.drawText(10, y, "Tap the drone to point it away from you", COLOR_GREY)
    else
        -- Editing is tap-row-then-turn-the-dial, which nothing else explains.
        lcd.drawText(10, y, "Tap a row, turn the dial to edit", COLOR_GREY)
    end
end

-- Reverts every staged edit, plus the page-local work derived from them.
local function discardEdits()
    for _, key in ipairs(pageKeys) do
        app.state:reload(key)
    end
    filtersShared.cancelCalc()
    pidsPage.refreshPreview()
    saveError = nil
end

-- Switching a profile issues ONE MSP_SELECT_SETTING request, then invalidates
-- only the cached page keys that depend on that profile type (see
-- PROFILE_TYPE_PAGE_KEYS above). profileFlow / pendingProfileType /
-- pendingSlot are declared above, next to the save-flow state.

local function reloadPageKey(key)
    if key == "pids" then
        pidsPage.create()
    elseif key == "rates" then
        -- Both rate tabs share ratesShared.lua's load state -- calling both
        -- create()s is harmless/idempotent, see that file's header.
        ratesPage.create()
        ratesCurvesPage.create()
    elseif key == "filters" then
        -- Both filter tabs share filtersShared.lua's load state -- calling
        -- both create()s is harmless/idempotent, see that file's header.
        globalFiltersPage.create()
        profileFiltersPage.create()
    elseif key == "vtx" then
        vtxPage.create()
    elseif key == "throttle" then
        throttlePage.create()
    end
end

-- state:clear() alone does not make a page reload: each page module only
-- re-enters its "loading" phase from a module-local `phase` variable that
-- becomes "idle" via that page's own create() -- reloadPageKey is what
-- actually does that, for whichever keys are passed in.
local function clearCachedStateFor(keys)
    for _, key in ipairs(keys) do
        app.state:clear(key)
        reloadPageKey(key)
    end
end

local function clearAllCachedState()
    clearCachedStateFor(pageKeys)
end

-- Confirmed against Betaflight firmware source (src/main/target/common_pre.h,
-- both 4.5.5 and 2026.6.1): PID_PROFILE_COUNT and CONTROL_RATE_PROFILE_COUNT
-- are both 4, not 3.
local PROFILE_SLOT_COUNT = 4

local function drawSlotRow(label, y, activeSlot, armed)
    lcd.drawText(SLOT_X, y - 22, label, COLOR_WHITE)
    for i = 1, PROFILE_SLOT_COUNT do
        local x = SLOT_X + (i - 1) * SLOT_STEP
        local fill = COLOR_PANEL
        if i == activeSlot then
            fill = profileSwitchPending and COLOR_ORANGE or COLOR_BLUE
        end
        lcd.drawFilledRectangle(x, y, SLOT_W, SLOT_H, fill)
        lcd.drawFilledRectangle(x, y, 4, SLOT_H, armed and COLOR_GREY or COLOR_ACCENT)
        lcd.drawText(x + SLOT_W / 2 - 4, y + math.floor(SLOT_H / 2) - 9, tostring(i), COLOR_WHITE)
    end
end

local function drawProfilesScreen(armed)
    drawSlotRow("PID profile", PID_SLOT_Y, app.pidProfileSlot, armed)
    drawSlotRow("Rate profile", RATE_SLOT_Y, app.rateProfileSlot, armed)
end

-- A tap only opens the confirmation overlay: switching takes effect on the FC
-- immediately, so it should never be the side effect of one stray tap.
local function handleProfilesTouch(touchState, armed)
    if armed or app.view ~= "profiles" or tapConsumed or not touchState then
        return
    end
    if saveFlow ~= "idle" or profileFlow ~= "idle" or app.session:isPending() or app.state:isAnyDirty() then
        return
    end
    for i = 1, PROFILE_SLOT_COUNT do
        local x = SLOT_X + (i - 1) * SLOT_STEP
        if tapInRect(touchState, x, PID_SLOT_Y, SLOT_W, SLOT_H) and i ~= app.pidProfileSlot then
            pendingProfileType, pendingSlot = "pid", i
        elseif tapInRect(touchState, x, RATE_SLOT_Y, SLOT_W, SLOT_H) and i ~= app.rateProfileSlot then
            pendingProfileType, pendingSlot = "rate", i
        end
        if pendingSlot then
            tapConsumed = true
            profileFlow = "confirming"
            return
        end
    end
end

-- Shared by both confirmation overlays below (profile-switch and save) --
-- they're mutually exclusive (each only opens from the other flow's "idle"
-- state, see their own guards), so one geometry/one generic draw+touch pair
-- covers both instead of duplicating the layout twice.
--
-- Captures EVERY tap anywhere on screen while an overlay is open (not just on
-- its own buttons), so it can't be tapped "through" to whatever page is
-- underneath -- a stray tap just gets swallowed, leaving the overlay open,
-- rather than silently also focusing a row on the page.
local function confirmOverlayTap(touchState)
    if tapConsumed or not touchState then
        return nil
    end
    tapConsumed = true
    local tx, ty = touchState.x, touchState.y
    if ty >= CONFIRM_BTN_Y and ty < CONFIRM_BTN_Y + CONFIRM_BTN_H then
        if tx >= CONFIRM_YES_X and tx < CONFIRM_YES_X + CONFIRM_YES_W then
            return "yes"
        elseif tx >= CONFIRM_NO_X and tx < CONFIRM_NO_X + CONFIRM_NO_W then
            return "no"
        end
    end
    return "none" -- tap landed somewhere in the overlay but not on a button
end

local function drawConfirmOverlay(title, line1, line2, yesLabel, yesLabelX, noLabel, noLabelX)
    lcd.drawFilledRectangle(20, CONFIRM_Y, LCD_W - 40, CONFIRM_H, COLOR_PANEL)
    lcd.drawRectangle(20, CONFIRM_Y, LCD_W - 40, CONFIRM_H, COLOR_ORANGE)
    lcd.drawText(36, CONFIRM_TITLE_Y, title, COLOR_WHITE)
    lcd.drawText(36, CONFIRM_LINE1_Y, line1, COLOR_GREY)
    lcd.drawText(36, CONFIRM_LINE2_Y, line2, COLOR_GREY)
    lcd.drawFilledRectangle(CONFIRM_YES_X, CONFIRM_BTN_Y, CONFIRM_YES_W, CONFIRM_BTN_H, COLOR_GREEN)
    lcd.drawText(CONFIRM_YES_X + yesLabelX, CONFIRM_BTN_Y + 8, yesLabel, COLOR_WHITE)
    lcd.drawFilledRectangle(CONFIRM_NO_X, CONFIRM_BTN_Y, CONFIRM_NO_W, CONFIRM_BTN_H, COLOR_GREY)
    lcd.drawText(CONFIRM_NO_X + noLabelX, CONFIRM_BTN_Y + 8, noLabel, COLOR_WHITE)
end

local function handleProfileConfirmTouch(touchState)
    if profileFlow ~= "confirming" then
        return
    end
    local hit = confirmOverlayTap(touchState)
    if hit == "yes" then
        app.session:request(mspMsgs.CMD.SELECT_SETTING, mspMsgs.encodeSelectSetting(pendingProfileType, pendingSlot - 1))
        profileFlow = "selecting"
    elseif hit == "no" then
        profileFlow = "idle"
        pendingProfileType, pendingSlot = nil, nil
    end
end

local function drawProfileConfirm()
    local typeLabel = (pendingProfileType == "pid") and "PID" or "Rate"
    local title = "Switch to " .. typeLabel .. " profile " .. tostring(pendingSlot) .. " now?"
    drawConfirmOverlay(title,
        "This takes effect on the flight controller",
        "immediately, not just in this tool.",
        "Switch", 46, "Cancel", 50)
end

-- Opens from the footer's Save button (see handleFooterTouch) rather than
-- saving immediately: an EEPROM write is the one action in this whole tool
-- that can't be undone from within it, so it gets one extra confirming tap.
local function handleSaveConfirmTouch(touchState)
    if saveFlow ~= "confirming" then
        return
    end
    local hit = confirmOverlayTap(touchState)
    if hit == "yes" then
        beginSaveFlow()
    elseif hit == "no" then
        saveFlow = "idle"
    end
end

local function drawSaveConfirm()
    local dirty = app.state:isAnyDirty()
    local title, line1, line2
    if dirty and profileSwitchPending then
        title = "Save changes and profile switch?"
        line1 = "Writes settings to the flight controller"
        line2 = "and makes the profile switch permanent."
    elseif dirty then
        title = "Save changes to the flight controller?"
        line1 = "Writes settings now -- this can't be undone"
        line2 = "from this tool once it's done."
    else
        title = "Keep this profile switch after reboot?"
        line1 = "The switch already took effect -- this just"
        line2 = "makes it survive a power cycle."
    end
    drawConfirmOverlay(title, line1, line2, "Save", 54, "Cancel", 50)
end

local function pumpProfileFlow(nowMs)
    if profileFlow ~= "selecting" then
        return false
    end
    local status = app.session:poll(nowMs)
    if status == "done" then
        local cmd = app.session:result()
        if cmd == mspMsgs.CMD.SELECT_SETTING then
            if pendingProfileType == "pid" then
                app.pidProfileSlot = pendingSlot
            else
                app.rateProfileSlot = pendingSlot
            end
            clearCachedStateFor(PROFILE_TYPE_PAGE_KEYS[pendingProfileType])
            -- Takes effect on the FC immediately (RAM), but needs Save to
            -- survive a power cycle -- see profileSwitchPending's own comment.
            profileSwitchPending = true
        end
        profileFlow = "idle"
        pendingProfileType, pendingSlot = nil, nil
    elseif status == "timeout" or status == "error" then
        app.session:reset()
        profileFlow = "idle"
        pendingProfileType, pendingSlot = nil, nil
    end
    return true
end

-- Returns the whole app to exactly the state it's in right after init() --
-- as if the script had just been launched -- so unplugging one flight
-- controller and plugging in a different one needs no script restart. Called
-- both when the connection watchdog below detects a lost link, and whenever
-- a not-yet-connected handshake needs to retry.
--
-- Cached PID/rate/filter/VTX values, dirty edits, the save/profile-switch
-- flows, and the arm tracker all belong to whichever FC was last talked to --
-- carrying any of it over to a newly-plugged FC would risk showing stale
-- values as if they were the new FC's, or silently discarding/misapplying an
-- in-flight save/profile-switch that can never complete now the link is gone.
local function resetToInitialState()
    app.session:reset()
    app.arm = safety.new()
    app.pidProfileSlot = 1
    app.rateProfileSlot = 1
    app.view = "home"
    app.subTab = 1
    app.craftName = nil
    app.fcVersion = nil
    drone = droneView.new()
    nextAttitudeMs = 0
    leaveFlow = "idle"
    filtersShared.cancelCalc()
    clearAllCachedState()

    saveFlow = "idle"
    saveQueue = nil
    saveIndex = 0
    saveWritten = nil
    saveError = nil
    saveConfirmedUntilMs = nil

    profileFlow = "idle"
    pendingProfileType = nil
    pendingSlot = nil
    profileSwitchPending = false

    staleSinceMs = nil
    app.connection = "connecting"
    checkConnection()
end

-- Moves between screens. Any page request still in flight belongs to the page
-- being left, so it is dropped; pages that never finished loading start over.
local function navigate(view)
    app.linkDropped = false
    app.view = view
    app.subTab = 1
    saveError = nil
    app.session:reset()
    for _, key in ipairs(pageKeys) do
        if app.state:get(key) == nil then
            reloadPageKey(key)
        end
    end
end

local function tileRect(i)
    local column = (i - 1) % 2
    local row = math.floor((i - 1) / 2)
    return TILE_X + column * (TILE_W + TILE_GAP), TILE_Y + row * (TILE_H + TILE_GAP), TILE_W, TILE_H
end

local function telemetryNumber(name)
    local value = getValue(name)
    if type(value) == "number" and value > 0 then
        return value
    end
    return nil
end

-- Keeps the home screen's drone fed, one attitude request at a time. Only
-- while disarmed: there is no reason to add link traffic in flight.
local ATTITUDE_RETRY_MS = 500

local function pumpAttitude(nowMs)
    local status = app.session:poll(nowMs)
    if status == "done" then
        local cmd, payload = app.session:result()
        if cmd == mspMsgs.CMD.ATTITUDE and #payload >= 6 then
            drone:setAttitude(mspMsgs.decodeAttitude(payload))
            nextAttitudeMs = nowMs + 100 -- leave the link some room
        end
    elseif status == "timeout" or status == "error" then
        app.session:reset()
        nextAttitudeMs = nowMs + ATTITUDE_RETRY_MS
    end
    if not app.arm:isArmed() and not app.session:isPending() and nowMs >= nextAttitudeMs then
        app.session:request(mspMsgs.CMD.ATTITUDE, "")
        app.session:poll(nowMs) -- send it this tick
    end
end

local function drawHome(armed)
    lcd.drawText(8, 5, "BFDash", COLOR_WHITE + FONT_BOLD)
    local volts = telemetryNumber("RxBt")
    if volts then
        lcd.drawText(300, 5, string.format("%.1fV", volts), COLOR_DIM)
    end
    local link = telemetryNumber("RQly")
    if link then
        lcd.drawText(386, 5, "Link " .. math.floor(link) .. "%", COLOR_DIM)
    end

    lcd.drawFilledRectangle(PANEL_X, TILE_Y, PANEL_W, PANEL_H, COLOR_PANEL)
    local x = PANEL_X + 8
    drone:draw(DRONE_CX, DRONE_CY, DRONE_SCALE, COLOR_ACCENT, COLOR_ORANGE)
    lcd.drawText(x, TILE_Y + DRONE_H, app.craftName or "Your drone", COLOR_WHITE + FONT_BOLD)
    if app.fcVersion then
        lcd.drawText(x, TILE_Y + DRONE_H + 22, "Betaflight " .. app.fcVersion, COLOR_DIM + FONT_SMALL)
    end
    lcd.drawText(x, TILE_Y + DRONE_H + 36, "PID profile " .. app.pidProfileSlot, COLOR_DIM + FONT_SMALL)
    lcd.drawText(x, TILE_Y + DRONE_H + 50, "Rate profile " .. app.rateProfileSlot, COLOR_DIM + FONT_SMALL)
    lcd.drawFilledRectangle(x, TILE_Y + DRONE_H + 67, 4, 16, armed and COLOR_RED or COLOR_GREEN)
    lcd.drawText(x + 10, TILE_Y + DRONE_H + 66, armed and "ARMED, read only" or "Disarmed, ready", armed and COLOR_RED or COLOR_GREEN)

    for i, tile in ipairs(TILES) do
        local tx, ty, tw, th = tileRect(i)
        lcd.drawFilledRectangle(tx, ty, tw, th, COLOR_PANEL)
        lcd.drawFilledRectangle(tx, ty, 4, th, COLOR_ACCENT)
        lcd.drawText(tx + 12, ty + math.floor(th / 2) - 21, SCREENS[tile.screen].title, COLOR_WHITE + FONT_BOLD)
        lcd.drawText(tx + 12, ty + math.floor(th / 2) + 5, tile.sub, COLOR_DIM + FONT_SMALL)
    end
end

local function handleHomeTouch(touchState)
    if app.view ~= "home" then
        return
    end
    -- Tapping the drone takes the direction it faces now as "nose away".
    if tapInRect(touchState, PANEL_X, TILE_Y, PANEL_W, DRONE_H) then
        tapConsumed = true
        drone:recentre()
        return
    end
    for i, tile in ipairs(TILES) do
        if tapInRect(touchState, tileRect(i)) then
            tapConsumed = true
            navigate(tile.screen)
            return
        end
    end
end

local function drawHeader(armed)
    local screen = SCREENS[app.view]
    lcd.drawFilledRectangle(0, 0, LCD_W, HEADER_H, COLOR_PANEL)
    lcd.drawRectangle(4, BTN_Y, BACK_W - 8, BTN_H, COLOR_ACCENT)
    lcd.drawText(18, BTN_Y + 6, "<", COLOR_WHITE + FONT_BOLD)
    lcd.drawText(BACK_W + 8, 10, screen.title, COLOR_WHITE + FONT_BOLD)

    if armed then
        lcd.drawFilledRectangle(BTN_UNDO_X - 86, BTN_Y, LCD_W - BTN_UNDO_X + 82, BTN_H, COLOR_RED)
        lcd.drawText(BTN_UNDO_X - 74, BTN_Y + 7, "ARMED -- read only", COLOR_WHITE)
    else
        local dirty = app.state:isAnyDirty()
        lcd.drawFilledRectangle(BTN_UNDO_X, BTN_Y, BTN_UNDO_W, BTN_H, dirty and COLOR_GREY or COLOR_BLACK)
        lcd.drawText(BTN_UNDO_X + 24, BTN_Y + 7, "Undo", dirty and COLOR_WHITE or COLOR_GREY)
        local canSave = dirty or profileSwitchPending
        lcd.drawFilledRectangle(BTN_SAVE_X, BTN_Y, BTN_SAVE_W, BTN_H, canSave and COLOR_GREEN or COLOR_BLACK)
        lcd.drawText(BTN_SAVE_X + 26, BTN_Y + 7, "Save", canSave and COLOR_WHITE or COLOR_GREY)
    end

    if screen.tabs and #screen.tabs > 1 then
        for i, tab in ipairs(screen.tabs) do
            local x = 4 + (i - 1) * (SUB_W + 4)
            lcd.drawFilledRectangle(x, SUB_Y, SUB_W, SUB_H, i == app.subTab and COLOR_BLUE or COLOR_PANEL)
            lcd.drawText(x + 14, SUB_Y + 5, tab.label, COLOR_WHITE)
        end
    end
    if screen.profile then
        local slot = screen.profile == "pid" and app.pidProfileSlot or app.rateProfileSlot
        local label = screen.profile == "pid" and "PID profile " or "Rate profile "
        lcd.drawText(340, SUB_Y + 5, label .. slot, profileSwitchPending and COLOR_ORANGE or COLOR_DIM)
    end
end

local function handleHeaderTouch(touchState, armed)
    if app.view == "home" or leaveFlow ~= "idle" or profileFlow ~= "idle" or saveFlow == "confirming" then
        return
    end

    if tapInRect(touchState, 0, 0, LCD_W, HEADER_H) then
        tapConsumed = true
        local tx = touchState.x
        if saveFlow ~= "idle" then
            return
        end
        if tx < BACK_W then
            if app.state:isAnyDirty() then
                leaveFlow = "confirming"
            else
                navigate("home")
            end
        elseif not armed and tx >= BTN_UNDO_X and tx < BTN_UNDO_X + BTN_UNDO_W then
            discardEdits()
        elseif not armed and tx >= BTN_SAVE_X and tx < BTN_SAVE_X + BTN_SAVE_W then
            -- Only opens the confirm overlay: a write to the FC can't be
            -- undone from this tool. Not while a page load is in flight, since
            -- the msp session handles one request at a time.
            if not app.session:isPending() and (app.state:isAnyDirty() or profileSwitchPending) then
                saveFlow = "confirming"
            end
        end
        return
    end

    local tabs = SCREENS[app.view].tabs
    if tabs and #tabs > 1 then
        for i = 1, #tabs do
            if tapInRect(touchState, 4 + (i - 1) * (SUB_W + 4), SUB_Y, SUB_W, SUB_H) then
                tapConsumed = true
                app.subTab = i
                return
            end
        end
    end
end

local function handleLeaveTouch(touchState)
    if leaveFlow ~= "confirming" then
        return
    end
    local hit = confirmOverlayTap(touchState)
    if hit == "yes" then
        leaveFlow = "idle"
    elseif hit == "no" then
        leaveFlow = "idle"
        discardEdits()
        navigate("home")
    end
end

local function drawLeaveConfirm()
    drawConfirmOverlay("Leave without saving?",
        "Your changes on this screen are not",
        "on the drone yet.",
        "Stay here", 40, "Leave", 56)
end

-- Returns (mainLine, detailLine): mainLine is always plain-English and
-- actionable; detailLine, when present, carries the technical specifics (API
-- version numbers etc.) a pilot doesn't need to understand to know what to
-- do, but which is worth having on screen for a bug report/screenshot.
local function connectionMessage()
    if app.connection == "connecting" then
        return "Connecting to flight controller..."
    elseif app.connection == "unsupported" then
        return "This flight controller isn't running Betaflight."
    elseif app.connection == "unsupported_version" then
        return "Betaflight firmware is too old for this tool -- update it.",
            "(MSP API " .. tostring(apiVersionText) .. ", need "
                .. MIN_API_MAJOR .. "." .. MIN_API_MINOR .. "+)"
    end
    return "No response from flight controller.", "Check the ExpressLRS/CRSF link."
end

-- DIAGNOSTIC WRAPPER (see the setup-time one above): the real per-frame logic
-- lives in runBody(); the global run() below pcalls it so a mid-frame error
-- draws on screen instead of leaving a blank/frozen display. Remove once the
-- script is confirmed running cleanly on real hardware.
-- EdgeTX sends several events for ONE tap: finger down, finger up (reported at
-- x=0,y=0 -- which is the back button) and then "tap". Acting on all of them
-- sent the pilot home and on into whichever tile was under the same spot. Only
-- finger down counts as a tap. A slide is passed on as a drag, for the filter
-- sliders alone.
local TOUCH_FIRST = EVT_TOUCH_FIRST or 0x2674
local TOUCH_SLIDE = EVT_TOUCH_SLIDE or 0x2874

local function runBody(event, touchState)
    local drag = nil
    if touchState and event == TOUCH_SLIDE then
        drag = touchState
        drag.drag = true
    end
    if event ~= TOUCH_FIRST then
        touchState = nil
    end
    local nowMs = getTime() * 10
    pumpTelemetry(nowMs)
    pumpArmStatus()

    if app.connection == "connecting" then
        pumpConnection(nowMs)
    elseif app.connection == "disconnected" and nowMs >= nextConnectAttemptMs then
        -- Keep retrying the handshake on our own -- otherwise a flight
        -- controller that wasn't ready yet (or a freshly swapped-in one)
        -- would need a script restart to ever be noticed.
        app.connection = "connecting"
        checkConnection()
    elseif app.connection == "connected" then
        -- Watchdog: once connected, nothing else re-checks that the FC is
        -- still there. getValue("FM") going stale (via pumpArmStatus above)
        -- is the signal that its telemetry has stopped arriving -- unplugged,
        -- swapped for another FC, or powered off. Reset everything back to
        -- first-start state so a different FC can be plugged in without
        -- restarting the script, rather than carrying over the old FC's
        -- cached settings, dirty edits, or in-flight save/profile flow.
        local quiet = lastReplyMs == nil or nowMs - lastReplyMs >= 1500
        if app.arm:isStale() and quiet then
            if staleSinceMs == nil then
                staleSinceMs = nowMs
            elseif nowMs - staleSinceMs >= DISCONNECT_STALE_MS then
                resetToInitialState()
                app.linkDropped = true -- say why the screen changed
            end
        else
            staleSinceMs = nil
        end
    end

    lcd.clear(COLOR_BLACK)

    if app.connection ~= "connected" then
        lcd.drawText(10, 10, "Betaflight Dashboard", COLOR_WHITE)
        local mainLine, detailLine = connectionMessage()
        lcd.drawText(10, 40, mainLine, COLOR_WHITE)
        if detailLine then
            lcd.drawText(10, 60, detailLine, COLOR_GREY)
        end
        return
    end

    local armed = app.arm:isArmed()
    if armed then
        -- Neither confirmation overlay has sent its MSP request yet (that
        -- only happens once "Switch"/"Save" is actually tapped), so arming
        -- mid-overlay can just drop back to idle instead of needing its own
        -- failSave-style abort path. pumpSaveFlow below still separately
        -- handles aborting an ALREADY-in-flight save (sending/waitSet/eeprom)
        -- if the pilot arms mid-save, which is a different case.
        if profileFlow == "confirming" then
            profileFlow = "idle"
            pendingProfileType, pendingSlot = nil, nil
        end
        if saveFlow == "confirming" then
            saveFlow = "idle"
        end
    end

    -- Touch dispatch, highest priority first. Each handler claims the tap if it
    -- lands in its region, so a single tap can never trigger two actions. The
    -- view is captured first: a tap that changes screens must not also reach
    -- whatever is on the new one.
    tapConsumed = false
    handleProfileConfirmTouch(touchState)
    handleSaveConfirmTouch(touchState)
    handleLeaveTouch(touchState)
    handleHeaderTouch(touchState, armed)
    handleProfilesTouch(touchState, armed)
    handleHomeTouch(touchState)

    local view = app.view
    if view == "home" then
        pumpAttitude(nowMs)
        drone:update(nowMs)
        drawHome(armed)
    else
        drawHeader(armed)
    end

    if profileFlow == "confirming" then
        -- Overlay is up; don't touch the page underneath at all this tick.
        drawProfileConfirm()
    elseif saveFlow == "confirming" then
        drawSaveConfirm()
    elseif leaveFlow == "confirming" then
        drawLeaveConfirm()
    elseif pumpSaveFlow(nowMs) then
        -- save in progress; skip page update/event this tick
    elseif pumpProfileFlow(nowMs) then
        -- profile-slot switch in progress; skip page update/event this tick
    elseif view == "profiles" then
        drawProfilesScreen(armed)
    elseif view ~= "home" then
        -- The page only ever sees a tap the chrome did not already claim.
        -- NB: not `tapConsumed and nil or touchState` -- that idiom yields
        -- touchState in BOTH branches, since the true branch evaluates to nil.
        local pageTouch = touchState
        if tapConsumed then
            pageTouch = nil
        elseif drag and view == "filters" then
            pageTouch = drag
        end
        local activePage = SCREENS[view].tabs[app.subTab].page
        activePage.update(app.state, armed)
        activePage.event(event, pageTouch, app.state, app.session, nowMs, armed)
    end

    drawFooter(armed, nowMs)
end

-- IMPORTANT: EdgeTX's standalone-script host (radio/src/gui/colorlcd/
-- standalone_lua.cpp: StandaloneLuaWindow::checkEvents) calls run() expecting
-- EXACTLY ONE numeric return value: 0 means "keep running, please repaint the
-- screen", non-zero means "close this app". If run() returns nothing (nil),
-- the host never calls invalidate() and the drawn frame is silently never
-- shown -- this was the root cause of the screen appearing solid black with
-- no error. Every path below must return 0.
function run(event, touchState)
    if not setupOk then
        lcd.clear(COLOR_BLACK)
        lcd.drawText(5, 5, "BFDash failed to load:", COLOR_WHITE)
        lcd.drawText(5, 30, tostring(setupErr), COLOR_WHITE)
        return 0
    end

    local ok, runErr = pcall(runBody, event, touchState)
    if not ok then
        lcd.clear(COLOR_BLACK)
        lcd.drawText(5, 5, "BFDash crashed in run():", COLOR_WHITE)
        lcd.drawText(5, 30, tostring(runErr), COLOR_WHITE)
    end
    return 0
end

-- EdgeTX's script loader requires the top-level chunk to return a table with
-- a `run` field (required) and optionally `init`/`background` -- defining
-- these as bare globals is NOT sufficient; the loader marks the script
-- SCRIPT_SYNTAX_ERROR ("The script did not return a table") and never calls
-- run() at all, which is why nothing appeared on screen. Confirmed against
-- EdgeTX firmware source (radio/src/lua/interface.cpp).
return { init = init, run = run }
