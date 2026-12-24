-- Generate social-style captions on the timeline
-- Transcribes using the user's configured engine (default: Parakeet v3),
-- then generates bold_pop captions.

-- Check if transcript already has words (from previous transcription)
local ts = sk.rpc("transcript.getState", {})
local words = ts and ts.words

if not words or #words == 0 then
    -- No words yet — start transcription if not already running
    if not ts or ts.status ~= "transcribing" then
        sk.rpc("transcript.open", {})
    end
    -- Wait up to 15 seconds for short clips
    sk.toast("Transcribing timeline...")
    for i = 1, 15 do
        sk.sleep(1)
        ts = sk.rpc("transcript.getState", {})
        if ts and ts.wordCount and ts.wordCount > 0 then
            words = ts.words
            break
        end
        if ts and ts.status == "error" then
            sk.alert("Captions", "Transcription error:\n" .. (ts.errorMessage or "unknown"))
            return
        end
    end
end

if not words or #words == 0 then
    -- Still transcribing — tell user to wait and re-run
    sk.alert("Captions",
        "Transcription in progress...\n\n" ..
        "Run this script again once transcription finishes.\n" ..
        "You can check progress in the Transcript panel (Ctrl+Option+T).")
    return
end

local function caption_request(method, params)
    local result = sk.rpc(method, params)
    if result and not result.error then return true end
    local err = result and result.error
    if type(err) == "table" then err = err.message end
    sk.alert("Captions", method .. " failed:\n" .. tostring(err or "Unknown error"))
    return false
end

-- Supply existing words before opening the panel so it does not transcribe again.
if not caption_request("captions.setWords", {words = words}) then return end
if not caption_request("captions.open", {style = "bold_pop"}) then return end
if not caption_request("captions.setGrouping", {mode = "social"}) then return end
sk.toast("Generating captions (" .. #words .. " words)...")
if not caption_request("captions.generate", {style = "bold_pop"}) then return end

-- Wait for generation
for i = 1, 30 do
    sk.sleep(1)
    local state = sk.rpc("captions.getState", {})
    if state and state.status == "ready" and state.lastGenerateResult and
        state.lastGenerateResult.status == "ok" then
        sk.alert("Captions", "Captions generated and placed on timeline")
        return
    end
    if state and state.error then
        local msg = type(state.error) == "table" and state.error.message or tostring(state.error)
        sk.alert("Captions", "Generation failed:\n" .. msg)
        return
    end
end
sk.alert("Captions", "Generation started — check timeline for results")
