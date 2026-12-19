-- translate.lua - subtitle translation orchestrator (Groq LLM -> Google fallback),
-- playback-position batch ordering, term protection, bidi formatting, and resume.

local utils = require "mp.utils"
local async, srt, bidi = require "async", require "srt", require "bidi"
local groq, google = require "groq", require "google"

local M = { engine = "auto", keep_terms = "", log_fn = nil, engine_used = nil, fallback_reason = nil }
local PERMANENT_FALLBACK = { key = true, offline = true, fatal = true, quota = true }

local function log(line) if M.log_fn then M.log_fn(line) end end

-- Translate cues prioritizing current playback position (`start_ms`) and resuming `existing_cues`.
function M.translate_cues(cues, target, on_progress, start_ms, existing_cues)
    M.engine_used, M.fallback_reason = nil, nil
    groq.reset_pacing()

    local terms = (target == "ar") and bidi.resolve_terms(M.keep_terms) or {}
    local mode = (M.engine or "auto"):lower()
    local force_llm = (mode == "groq" or mode == "ai" or mode == "llm")
    local has_llm = groq.api_key ~= "" and groq.chat_model ~= ""
    if force_llm and not has_llm then
        return nil, groq.provider_name(groq.chat_url) .. " translation needs api_key and model"
    end
    local use_groq = force_llm or (mode == "auto" and has_llm)
    local max_cues, max_len = use_groq and groq.max_cues or math.huge, use_groq and groq.max_chars or google.max_encoded

    local have = {}
    for _, c in ipairs(existing_cues or {}) do
        if c.text and srt.trim(c.text) ~= "" then have[srt.cue_key(c)] = c.text end
    end

    local out, batches, cur, cur_len = {}, {}, {}, 0
    for i, c in ipairs(cues) do
        local prev = have[srt.cue_key(c)]
        if prev then
            out[#out + 1] = { start = c.start, stop = c.stop, text = prev }
        else
            local plain = bidi.strip_marks(c.text:gsub("%s*\n%s*", " "))
            local len = use_groq and srt.utf8_len(plain) or (google.encoded_len(plain) + 3)
            if #cur > 0 and (#cur >= max_cues or cur_len + len > max_len) then
                batches[#batches + 1], cur, cur_len = cur, {}, 0
            end
            cur[#cur + 1], cur_len = { index = i, plain = plain }, cur_len + len
        end
    end
    if #cur > 0 then batches[#batches + 1] = cur end

    local done = #out
    if #batches == 0 then M.engine_used = "resumed"; return out end

    -- Start from the batch at the current playback position, then wrap around.
    local start_b = 1
    if start_ms and start_ms > 5000 and #batches > 1 then
        for bi, batch in ipairs(batches) do
            local last_cue = cues[batch[#batch].index]
            if last_cue and last_cue.stop >= start_ms - 3000 then start_b = bi; break end
        end
    end
    local order = {}
    for bi = start_b, #batches do order[#order + 1] = bi end
    for bi = 1, start_b - 1 do order[#order + 1] = bi end

    local function run_batch(src_lines, context_lines)
        if use_groq then
            local r, err, reason = groq.translate_lines(src_lines, target, context_lines)
            if r then M.engine_used = "groq"; return r end
            if force_llm then return nil, groq.provider_name(groq.chat_url) .. " translation failed: " .. tostring(err), reason end
            if reason == "ratelimit" then return nil, tostring(err), "ratelimit" end
            if PERMANENT_FALLBACK[reason] then use_groq = false end
            M.fallback_reason = err
            log("groq failed (" .. tostring(reason) .. "), using Google: " .. tostring(err))
        end
        local g, gerr = google.translate_lines(src_lines, target)
        if g then M.engine_used = "google" end
        return g, gerr, nil
    end

    for step, bi in ipairs(order) do
        local batch, plains, context_lines = batches[bi], {}, nil
        for i, item in ipairs(batch) do plains[i] = item.plain end
        local first_idx = batch[1].index
        if first_idx > 1 then
            context_lines = {}
            for ci = math.max(1, first_idx - 2), first_idx - 1 do
                context_lines[#context_lines + 1] = bidi.strip_marks(cues[ci].text:gsub("%s*\n%s*", " "))
            end
        end

        local lines, local_terms = plains, {}
        if #terms > 0 then lines, local_terms = bidi.protect_batch(plains, terms) end

        local result, err, reason = run_batch(lines, context_lines)
        if not result then
            async.sleep(reason == "ratelimit" and groq.ratelimit_wait or 2)
            result, err = run_batch(lines, context_lines)
            if not result then return nil, err end
        end

        local restore_terms = #local_terms > 0
        if restore_terms and not bidi.marks_valid(lines, result, #local_terms) then
            local again, e2 = run_batch(plains, context_lines)
            if not again then return nil, e2 end
            result, restore_terms = again, false
        end

        for i, item in ipairs(batch) do
            local c = cues[item.index]
            local text = srt.trim(restore_terms and bidi.restore(result[i] or "", local_terms) or (result[i] or ""))
            if target == "ar" and text ~= "" then text = bidi.bidi(text) end
            out[#out + 1] = { start = c.start, stop = c.stop, text = text }
        end
        done = done + #batch
        if on_progress then on_progress(done, #cues, out) end
        if step < #order then async.sleep(use_groq and groq.next_pause() or google.pause) end
    end
    return out
end

return M
