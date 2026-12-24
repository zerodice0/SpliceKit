-- Normalizes media clips from the current timeline.

local u = require("skutil")

local M = {}

-----------------------------------------------------------
-- Helper: get real clips (skip gaps/transitions) with timing.
-- Returns a clean array of {name, start, duration, ending, lane, class}
-- for every media clip on the timeline. This is the foundation
-- for all structural operations in this module.
-----------------------------------------------------------
function M.get_real_clips()
    local state = sk.rpc("timeline.getDetailedState", {})
    local items = state and state.items or {}
    local clips = {}

    for _, item in ipairs(items) do
        if u.is_real_clip(item) then
            table.insert(clips, {
                name = item.name or "clip",
                start = u.clip_start(item),
                duration = u.clip_duration(item),
                ending = u.clip_end(item),
                lane = item.lane or 0,
                class = item.class or item.type or "unknown",
                handle = item.handle,
            })
        end
    end

    return clips
end

return M
