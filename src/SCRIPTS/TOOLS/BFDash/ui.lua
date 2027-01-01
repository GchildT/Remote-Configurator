-- Small shared hit-testing/drawing helpers for pages' "whole row is
-- tappable" interaction model and PID-slider-style graphical sliders.
local M = {}

-- The home screen's look, shared by every page: dark cards with an accent bar.
M.PANEL = lcd.RGB(26, 32, 44)
M.LIT = lcd.RGB(46, 60, 88) -- the selected row
M.ACCENT = lcd.RGB(40, 170, 220)
M.TEXT = lcd.RGB(255, 255, 255)
M.DIM = lcd.RGB(160, 170, 185)
M.FOCUS = lcd.RGB(255, 210, 0)

local TEXT_H = 18

-- Where text sits to be centred in a row of height h.
function M.textY(y, h)
    return y + math.floor((h - TEXT_H) / 2)
end

function M.card(x, y, w, h, focused)
    lcd.drawFilledRectangle(x, y, w, h, focused and M.LIT or M.PANEL)
    lcd.drawFilledRectangle(x, y, 4, h, focused and M.FOCUS or M.ACCENT)
end

-- A card with its label on the left and, if given, its value on the right.
function M.row(x, y, w, h, label, value, focused)
    M.card(x, y, w, h, focused)
    local textY = M.textY(y, h)
    lcd.drawText(x + 10, textY, label, focused and M.FOCUS or M.DIM)
    if value then
        lcd.drawText(x + w - 8, textY, value, (focused and M.FOCUS or M.TEXT) + (RIGHT or 0))
    end
end

-- Whole-row tap target: spans [xMin, xMax) horizontally and [y, y+h)
-- vertically. Used so tapping anywhere on a row's label or value
-- focuses/activates it -- not just the narrow value text itself.
function M.rowTapped(touchState, xMin, xMax, y, h)
    if not touchState or touchState.drag then
        return false
    end
    local tx, ty = touchState.x, touchState.y
    return tx >= xMin and tx < xMax and ty >= y and ty < y + h
end

-- Draws a proportional-fill slider bar, matching pages/pids.lua's PID
-- slider look exactly (outlined rectangle + filled-to-value-percent
-- rectangle inside it). `value` is clamped into [min, max] before computing
-- the fill percentage, so a caller never needs to pre-clamp for display.
function M.drawSliderBar(x, y, w, h, value, min, max, outlineColor, fillColor)
    local clamped = math.max(min, math.min(max, value))
    local pct = (clamped - min) / (max - min)
    lcd.drawRectangle(x, y, w, h, outlineColor)
    lcd.drawFilledRectangle(x, y, math.floor(w * pct), h, fillColor)
end

-- Maps a touch position within a slider bar's own rectangle [x, x+w) x
-- [y, y+h) to a value in [min, max], for direct touch-drag adjustment
-- (as opposed to jog-dial stepping). Returns nil when there's no touch this
-- tick or it landed outside the bar -- callers should fall back to their
-- normal tap-to-focus handling in that case.
function M.sliderTouchValue(touchState, x, w, y, h, min, max)
    if not touchState then
        return nil
    end
    local tx, ty = touchState.x, touchState.y
    if tx < x or tx >= x + w or ty < y or ty >= y + h then
        return nil
    end
    local pct = (tx - x) / w
    pct = math.max(0, math.min(1, pct))
    return math.floor(min + pct * (max - min) + 0.5)
end

return M
