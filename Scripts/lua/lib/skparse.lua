-- Parses CSV records and timecodes.

local M = {}

-----------------------------------------------------------
-- Parse a CSV string into a table of records.
-- If the first row looks like a header (has_header ~= false),
-- it becomes the keys for each record table. Otherwise records
-- are numerically indexed.
--
-- @param csv_text    string   Raw CSV text.
-- @param has_header  boolean  Default true. Set false if no header row.
-- @return table  Array of record tables.
-----------------------------------------------------------
function M.parse_csv(csv_text, has_header)
    local lines = {}
    for line in csv_text:gmatch("[^\n]+") do
        table.insert(lines, line)
    end

    local headers = nil
    local start_idx = 1

    if has_header ~= false and #lines > 0 then
        headers = {}
        for field in lines[1]:gmatch("[^,]+") do
            table.insert(headers, field:match("^%s*(.-)%s*$"))
        end
        start_idx = 2
    end

    local records = {}
    for i = start_idx, #lines do
        local fields = {}
        local idx = 1
        for field in lines[i]:gmatch("[^,]+") do
            field = field:match("^%s*(.-)%s*$")
            -- Try to convert to number
            local num = tonumber(field)
            if headers then
                fields[headers[idx]] = num or field
            else
                fields[idx] = num or field
            end
            idx = idx + 1
        end
        table.insert(records, fields)
    end

    return records
end

-----------------------------------------------------------
-- Parse timecode string to seconds.
-- Supports multiple formats, tried in order of specificity:
--   "01:02:03:15" -> HH:MM:SS:FF (frame-based, needs fps)
--   "01:02:03.500" -> HH:MM:SS.mmm (millisecond-based)
--   "02:03.5"     -> MM:SS.mmm
--   "123.4"       -> raw seconds
--   123.4         -> passthrough (already a number)
--
-- @param tc_str  string|number  Timecode string or seconds.
-- @param fps     number         Frame rate for :FF conversion (default 30).
-- @return number  Time in seconds.
-----------------------------------------------------------
function M.parse_tc(tc_str, fps)
    fps = fps or 30
    if type(tc_str) == "number" then return tc_str end
    if not tc_str or tc_str == "" then return 0 end

    -- HH:MM:SS:FF format (4 colon-separated groups)
    local h, m, s, f = tc_str:match("(%d+):(%d+):(%d+):(%d+)")
    if h then
        return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s) + tonumber(f) / fps
    end

    -- HH:MM:SS.mmm format (3 groups, last may have decimal)
    local h2, m2, s2 = tc_str:match("(%d+):(%d+):([%d%.]+)")
    if h2 then
        return tonumber(h2) * 3600 + tonumber(m2) * 60 + tonumber(s2)
    end

    -- MM:SS format (2 groups)
    local m3, s3 = tc_str:match("(%d+):([%d%.]+)")
    if m3 then
        return tonumber(m3) * 60 + tonumber(s3)
    end

    -- Raw number (seconds)
    return tonumber(tc_str) or 0
end

return M
