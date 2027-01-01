-- The home screen's drone: a wireframe ducted quad that follows the real one's
-- attitude. Seen from behind and slightly above, nose pointing away.
--
-- Angles are in degrees with Betaflight's signs (as its Configurator reads
-- MSP_ATTITUDE): positive roll = right side down, positive pitch = nose down,
-- positive heading = nose to the right.
local M = {}

local ELEVATION = math.rad(28) -- how far above the drone the viewer sits
local CAMERA_DISTANCE = 7      -- model units; smaller = stronger perspective
local SMOOTHING_MS = 150       -- telemetry is slow; glide between readings

-- Model space: x right, y forward, z up. Each segment is {from, to, isFront}.
local segments = {}

local function add(x1, y1, z1, x2, y2, z2, front)
    segments[#segments + 1] = { x1, y1, z1, x2, y2, z2, front }
end

local function ring(cx, cy, z, radius, front)
    local SIDES = 14
    for i = 0, SIDES - 1 do
        local a, b = 2 * math.pi * i / SIDES, 2 * math.pi * (i + 1) / SIDES
        add(cx + radius * math.cos(a), cy + radius * math.sin(a), z,
            cx + radius * math.cos(b), cy + radius * math.sin(b), z, front)
    end
end

local function box(x, y1, y2, z1, z2, front)
    for _, z in ipairs({ z1, z2 }) do
        add(-x, y1, z, x, y1, z, front)
        add(x, y1, z, x, y2, z, front)
        add(x, y2, z, -x, y2, z, front)
        add(-x, y2, z, -x, y1, z, front)
    end
    for _, px in ipairs({ -x, x }) do
        add(px, y1, z1, px, y1, z2, front)
        add(px, y2, z1, px, y2, z2, front)
    end
end

for _, cx in ipairs({ -1, 1 }) do
    for _, cy in ipairs({ -1, 1 }) do
        local front = cy > 0
        ring(cx, cy, 0.18, 0.74, front)
        ring(cx, cy, -0.14, 0.74, front)
        for _, d in ipairs({ { 0.74, 0 }, { -0.74, 0 }, { 0, 0.74 }, { 0, -0.74 } }) do
            add(cx + d[1], cy + d[2], 0.18, cx + d[1], cy + d[2], -0.14, front)
        end
        add(cx - 0.45, cy - 0.3, 0.05, cx + 0.45, cy + 0.3, 0.05, front) -- prop
        add(0, 0, 0, cx, cy, 0, front)                                    -- arm
    end
end
box(0.36, -0.55, 0.45, 0, 0.36, false) -- stack and canopy
box(0.18, 0.45, 0.72, 0.18, 0.56, true) -- camera, marks the nose

-- Model point -> screen offset from the drone's centre, y pointing down.
function M.project(x, y, z, roll, pitch, heading, scale)
    local r, p, h = math.rad(roll), math.rad(pitch), math.rad(heading)
    x, z = x * math.cos(r) + z * math.sin(r), -x * math.sin(r) + z * math.cos(r)
    y, z = y * math.cos(p) + z * math.sin(p), -y * math.sin(p) + z * math.cos(p)
    x, y = x * math.cos(h) + y * math.sin(h), -x * math.sin(h) + y * math.cos(h)
    local up = z * math.cos(ELEVATION) + y * math.sin(ELEVATION)
    local depth = y * math.cos(ELEVATION) - z * math.sin(ELEVATION)
    local f = scale * CAMERA_DISTANCE / (CAMERA_DISTANCE + depth)
    return x * f, -up * f
end

-- Shortest signed way round from one angle to another.
local function turn(from, to)
    return (to - from + 180) % 360 - 180
end

local View = {}
View.__index = View

function M.new()
    return setmetatable({
        roll = 0, pitch = 0, heading = 0, -- what is drawn
        target = nil,                     -- latest reading
        headingZero = nil,                -- reading that means "nose away"
        lastMs = nil,
    }, View)
end

function View:setAttitude(roll, pitch, heading)
    if self.headingZero == nil then
        self.headingZero = heading
    end
    self.target = { roll = roll, pitch = pitch, heading = heading }
end

-- The next reading (or the current one) becomes "nose pointing away".
function View:recentre()
    self.headingZero = self.target and self.target.heading
end

function View:update(nowMs)
    local dt = nowMs - (self.lastMs or nowMs)
    self.lastMs = nowMs
    local target = self.target
    if not target then
        return
    end
    local k = math.min(1, dt / SMOOTHING_MS)
    self.roll = self.roll + turn(self.roll, target.roll) * k
    self.pitch = self.pitch + turn(self.pitch, target.pitch) * k
    local heading = target.heading - (self.headingZero or target.heading)
    self.heading = self.heading + turn(self.heading, heading) * k
end

function View:draw(cx, cy, scale, color, frontColor)
    for _, s in ipairs(segments) do
        local x1, y1 = M.project(s[1], s[2], s[3], self.roll, self.pitch, self.heading, scale)
        local x2, y2 = M.project(s[4], s[5], s[6], self.roll, self.pitch, self.heading, scale)
        lcd.drawLine(math.floor(cx + x1 + 0.5), math.floor(cy + y1 + 0.5),
            math.floor(cx + x2 + 0.5), math.floor(cy + y2 + 0.5),
            SOLID, s[7] and frontColor or color)
    end
end

return M
