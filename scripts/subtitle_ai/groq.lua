-- groq.lua - unified Groq API client for Whisper transcription and LLM translation.

local utils = require "mp.utils"
local async, srt = require "async", require "srt"
local unpack = unpack or table.unpack

local M = {
    base = "https://api.groq.com/openai/v1/audio/",
    chat_url = "https://api.groq.com/openai/v1/chat/completions",
    tmp_dir = "/tmp",
    api_key = "",
    chat_model = "qwen/qwen3.8-27b",
    translate_context = "",
    pause = 1.0,
    max_cues = 15,
    max_chars = 1400,
    max_tokens_cap = 2400,
    ratelimit_wait = 15,
    json_mode = true,
    log_fn = nil,
    status_fn = nil,
}

local UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local LANG = {
    arabic = "ar", english = "en", japanese = "ja", korean = "ko", chinese = "zh", french = "fr", german = "de",
    spanish = "es", turkish = "tr", russian = "ru", italian = "it", portuguese = "pt", hindi = "hi", urdu = "ur",
    persian = "fa", indonesian = "id", malay = "ms", dutch = "nl", polish = "pl", ukrainian = "uk",
}
local adaptive_pause, effective_max_tokens, req_seq = 0, nil, 0

local function log(line) if M.log_fn then M.log_fn(line) end end
local function shorten(s, n) s = tostring(s or ""):gsub("%s+", " "); return #s > n and (s:sub(1, n) .. "...") or s end
function M.provider_name(u)
    return tostring(u or ""):lower():find("api%.openai%.com") and "OpenAI" or "Groq"
end
function M.reset_pacing() adaptive_pause, effective_max_tokens = 0, nil end
function M.next_pause() return math.max(M.pause, adaptive_pause) end

local function parse_duration_s(s)
    if not s then return nil end
    s = srt.trim(s):lower()
    local no_ms = s:gsub("%d+%.?%d*ms", "")
    local total, hit = 0, false
    local function take(pat, mult, src)
        local v = (src or s):match(pat)
        if v then total, hit = total + tonumber(v) * mult, true end
    end
    take("(%d+%.?%d*)h", 3600)
    take("(%d+%.?%d*)m", 60, no_ms)
    take("(%d+%.?%d*)ms", 0.001)
    take("(%d+%.?%d*)s", 1, no_ms)
    return hit and total or tonumber(s)
end

local function read_rate_headers(path)
    local f = io.open(path, "rb")
    if not f then return {} end
    local text, out = f:read("*a") or "", {}
    f:close()
    for line in text:gmatch("[^\r\n]+") do
        local k, v = line:match("^([^:]+):%s*(.-)%s*$")
        if k then
            k = k:lower()
            if k == "x-ratelimit-remaining-tokens" then out.rem_tokens = tonumber(v)
            elseif k == "x-ratelimit-reset-tokens" then out.reset_tokens = parse_duration_s(v)
            elseif k == "x-ratelimit-remaining-audio-seconds" then out.rem_audio = tonumber(v)
            elseif k == "x-ratelimit-reset-audio-seconds" then out.reset_audio = parse_duration_s(v)
            elseif k == "x-should-retry" then out.should_retry = (v:lower() ~= "false")
            elseif k == "retry-after" then out.retry_after = parse_duration_s(v) end
        end
    end
    return out
end

-- Shared authenticated curl runner: curl -K hides API key from process argv.
local function groq_curl(key, extra_args, timeout_s, extra_cleanup, max_wait_s)
    local prov = M.provider_name(extra_args[1])
    local wait_cap = max_wait_s or 45
    req_seq = req_seq + 1
    local auth_cfg, hfile = nil, utils.join_path(M.tmp_dir, "groq_hdr_" .. tostring(req_seq) .. ".txt")
    local args = { "curl", "-sS", "--connect-timeout", "15", "-m", tostring(timeout_s), "-D", hfile }
    if tostring(key or "") ~= "" then
        auth_cfg = utils.join_path(M.tmp_dir, "groq_auth_" .. tostring(req_seq) .. ".cfg")
        local f = io.open(auth_cfg, "wb")
        if not f then
            if extra_cleanup then pcall(extra_cleanup) end
            return nil, prov .. ": can't write temp auth config", "fatal"
        end
        f:write('header = "Authorization: Bearer ' .. tostring(key):gsub('["\\\r\n]', "") .. '"\n')
        f:close()
        args[#args + 1], args[#args + 2] = "-K", auth_cfg
    end
    for _, v in ipairs({ "-H", "User-Agent: " .. UA, "-w", "\n%{http_code}" }) do args[#args + 1] = v end
    for _, v in ipairs(extra_args) do args[#args + 1] = v end

    return async.with_cleanup(function()
        if auth_cfg then os.remove(auth_cfg) end
        os.remove(hfile)
        if extra_cleanup then pcall(extra_cleanup) end
    end, function()
        local last_err, last_hdr
        for attempt = 1, 3 do
            local ok, res = async.run(args)
            if not ok then
                local e, offline = async.curl_err(res), async.is_offline(res.status)
                last_err = (offline and ("No internet / can't reach " .. prov .. ": ") or "Network error: ") .. e
                log("api network error: " .. e)
                if not offline and attempt < 3 then async.sleep(attempt * 2)
                else return nil, last_err, offline and "offline" or "network" end
            else
                local hdr = read_rate_headers(hfile)
                last_hdr = hdr
                local reply, code = res.stdout:match("^(.*)\n(%d%d%d)%s*$")
                if not code then reply, code = res.stdout, "000" end
                local data = utils.parse_json(reply)
                if code == "200" and type(data) == "table" and type(data.error) ~= "table" then return data, hdr, nil end
                last_err = (type(data) == "table" and type(data.error) == "table")
                    and tostring(data.error.message or data.error.type or (prov .. " error"))
                    or (prov .. " refused the request (HTTP " .. code .. ")")
                log(("api HTTP %s: %s"):format(code, shorten(reply, 300)))
                local low = last_err:lower()
                if code == "413" or low:find("request too large", 1, true) or low:find("exceeds the enforced limit", 1, true) then
                    return nil, last_err, "too_large", hdr
                end
                local wait_str = last_err:match("try again in ([%d%.]+[hms][%dhms%.]*)")
                local wait = (wait_str and parse_duration_s(wait_str:gsub("%.+$", ""))) or hdr.retry_after
                if code == "429" or wait then
                    -- Long/hourly quotas (e.g. ASPH/TPD) won't clear in seconds: fail fast so callers can failover.
                    if (wait and wait > wait_cap) or (hdr.should_retry == false and (not wait or wait > 10)) then
                        return nil, last_err, "quota", hdr
                    elseif attempt < 3 then
                        local delay = math.min((wait or 5) + 0.5, wait_cap)
                        if M.status_fn and delay >= 3 then M.status_fn(prov .. " rate limit - waiting " .. math.ceil(delay) .. "s...") end
                        async.sleep(delay)
                    else
                        return nil, last_err, "ratelimit", hdr
                    end
                elseif code == "401" or code == "403" or low:find("invalid api key", 1, true) or low:find("expired", 1, true) then
                    return nil, prov .. " API key is invalid or expired - update api_key in script-opts/subtitle_ai.conf", "key", hdr
                elseif code == "400" and (low:find("response_format", 1, true) or low:find("json", 1, true)) then
                    return nil, last_err, "json_mode", hdr
                elseif (code ~= "200" and code ~= "000") or attempt >= 3 then
                    return nil, last_err, "fatal", hdr
                else
                    async.sleep(attempt * 2)
                end
            end
        end
        return nil, last_err or (prov .. ": request failed"), "fatal", last_hdr
    end)
end

-- ---------------------------------------------------------------- Whisper (Audio -> SRT)
local function add_cue(out, start, stop, text, depth)
    text = srt.trim(text)
    if text == "" or stop <= start then return end
    depth = depth or 0
    if depth < 4 and srt.utf8_len(text) > 76 and stop - start > 2000 then
        local mid, best = math.floor(#text / 2), nil
        for i = 2, #text - 1 do
            if text:sub(i, i) == " " and (not best or math.abs(i - mid) < math.abs(best - mid)) then best = i end
        end
        if best then
            local left, right = srt.trim(text:sub(1, best - 1)), srt.trim(text:sub(best + 1))
            if left ~= "" and right ~= "" then
                local cut = start + (stop - start) * best / #text
                add_cue(out, start, cut, left, depth + 1)
                add_cue(out, cut, stop, right, depth + 1)
                return
            end
        end
    end
    out[#out + 1] = { start = start, stop = stop, text = text }
end

-- Returns (cues, lang_or_err, can_fallback_local, headers, reason).
function M.transcribe(file, o)
    -- Groq's turbo model doesn't support /translations; keep whisper-1/custom models intact for OpenAI & others.
    local model = (o.translate and o.model == "whisper-large-v3-turbo") and "whisper-large-v3" or o.model
    local args = {
        M.base .. (o.translate and "translations" or "transcriptions"),
        "-F", "file=@" .. file, "-F", "model=" .. model,
        "-F", "response_format=verbose_json", "-F", "temperature=0",
    }
    if o.language and not o.translate then args[#args + 1], args[#args + 2] = "-F", "language=" .. o.language end
    if o.prompt and o.prompt ~= "" then args[#args + 1], args[#args + 2] = "-F", "prompt=" .. o.prompt end

    local data, err_or_hdr, reason, hdr = groq_curl(o.key, args, 180, nil, 15)
    if not data then
        return nil, err_or_hdr, (reason == "offline" or reason == "network" or reason == "key" or reason == "ratelimit" or reason == "quota"), hdr, reason
    end
    local cues = {}
    for _, seg in ipairs(data.segments or {}) do
        local text, ns, lp = srt.trim(seg.text), tonumber(seg.no_speech_prob) or 0, tonumber(seg.avg_logprob) or 0
        if not (ns > 0.85 or (ns > 0.65 and lp < -1.0)) and text ~= "" and seg.start and seg["end"] then
            add_cue(cues, seg.start * 1000, seg["end"] * 1000, text)
        end
    end
    local lang = type(data.language) == "string" and data.language:lower() or nil
    return cues, lang and (LANG[lang] or lang) or nil, nil, err_or_hdr, nil
end

-- ---------------------------------------------------------------- Chat (Subtitle Translation)
local function strip_thinking(s)
    return s:gsub("<think>.-</think>", ""):gsub("```%a*", ""):gsub("```", "")
end

local function parse_chat_json(content, count)
    local clean = strip_thinking(content)
    local data = utils.parse_json(clean)
    if type(data) ~= "table" then
        for obj in clean:gmatch("(%b{})") do
            local p = utils.parse_json(obj)
            if type(p) == "table" then data = p; break end
        end
    end
    if type(data) ~= "table" then return nil end
    local got, list = {}, (data.lines or data.translations or data.result)
    if type(list) == "table" then
        for idx, item in ipairs(list) do
            if type(item) == "table" then
                local n, txt = tonumber(item.n or item.index or item.id), item.text or item.translation or item.t
                if n and n >= 1 and n <= count and type(txt) == "string" then got[n] = srt.trim(txt) end
            elseif type(item) == "string" and idx >= 1 and idx <= count then
                got[idx] = srt.trim(item)
            end
        end
    else
        for k, v in pairs(data) do
            local n = tonumber(k)
            if n and n >= 1 and n <= count and type(v) == "string" then got[n] = srt.trim(v) end
        end
    end
    return next(got) and got or nil
end

-- Arabic tokenizes at ~1.3-1.8 tokens/char; generous headroom prevents mid-JSON truncation.
local function est_tokens(ncues, input_chars)
    return math.floor((input_chars or (ncues * 55)) * 1.4 + (ncues or M.max_cues) * 24 + 200)
end

local function chat_request(user_text, target, ncues, input_chars)
    local prov = M.provider_name(M.chat_url)
    if M.api_key == "" then return nil, prov .. " translation needs api_key", "key" end
    if M.chat_model == "" then return nil, prov .. " translation needs model", "fatal" end

    local lang = target == "ar" and "clear, natural Modern Standard Arabic" or (target == "en" and "clear, natural English" or target)
    local ctx = srt.trim(M.translate_context)
    local system = "You are an expert subtitle translator. Translate each numbered line into " .. lang .. ". "
        .. "Lines are consecutive speech." .. (ctx ~= "" and (" " .. ctx) or "") .. " "
        .. "Keep each subtitle concise. Never merge, split, skip, reorder, or output Context lines. "
        .. "Copy every [[n]] placeholder verbatim in its natural place; never translate, expand, remove, or renumber it. "
        .. 'Reply ONLY with single-line JSON: {"1":"...","2":"..."}'

    local token_budget = math.min(effective_max_tokens or M.max_tokens_cap, math.max(300, est_tokens(ncues, input_chars)))
    local base_model = tostring(M.chat_model or ""):lower():match("([^/]+)$") or ""
    -- OpenAI GPT-5 & o-series models reject max_tokens and custom temperature.
    local reasoning_api = base_model:match("^gpt%-5") ~= nil or base_model:match("^o[1-9]") ~= nil
    local params = {
        model = M.chat_model,
        messages = { { role = "system", content = system }, { role = "user", content = user_text } },
    }
    if reasoning_api then
        params.max_completion_tokens = token_budget
    else
        params.temperature = 0
        params.max_tokens = token_budget
    end
    if M.json_mode then params.response_format = { type = "json_object" } end

    local qfile = utils.join_path(M.tmp_dir, "groq_q.json")
    local f = io.open(qfile, "wb")
    if not f then return nil, "can't write " .. qfile, "fatal" end
    f:write(utils.format_json(params)); f:close()

    local data, hdr_or_err, reason = groq_curl(M.api_key, {
        M.chat_url, "-H", "Content-Type: application/json", "--data-binary", "@" .. qfile,
    }, 90, function() os.remove(qfile) end)

    if not data then
        if reason == "json_mode" and M.json_mode then
            M.json_mode = false
            log(prov .. " rejected JSON mode, retrying as plain text")
            return chat_request(user_text, target, ncues, input_chars)
        end
        return nil, hdr_or_err, reason
    end
    local mobj = type(data.choices) == "table" and data.choices[1] and data.choices[1].message
    local content = type(mobj) == "table" and mobj.content or nil
    if type(content) ~= "string" or srt.trim(content) == "" then return nil, prov .. " sent an empty reply", "missed" end
    adaptive_pause = (hdr_or_err.rem_tokens and hdr_or_err.rem_tokens < 1200 and hdr_or_err.reset_tokens)
        and math.min(hdr_or_err.reset_tokens + 0.5, 15) or 0
    return content
end

local function split_translate(lines, target, context_lines)
    local mid = math.floor(#lines / 2)
    local a, e1, r1 = M.translate_lines({ unpack(lines, 1, mid) }, target, context_lines)
    if not a then return nil, e1, r1 end
    async.sleep(M.next_pause())
    local b, e2, r2 = M.translate_lines({ unpack(lines, mid + 1, #lines) }, target, nil)
    if not b then return nil, e2, r2 end
    for i = 1, #b do a[mid + i] = b[i] end
    return a
end

function M.translate_lines(lines, target, context_lines)
    local parts, input_chars = {}, 0
    if context_lines and #context_lines > 0 then
        parts[#parts + 1] = "Context (already translated, do not output):"
        for _, c in ipairs(context_lines) do parts[#parts + 1] = "- " .. c end
    end
    for i, l in ipairs(lines) do
        parts[#parts + 1] = i .. "|" .. l
        input_chars = input_chars + srt.utf8_len(l)
    end
    if effective_max_tokens and #lines > 1 and est_tokens(#lines, input_chars) > effective_max_tokens then
        return split_translate(lines, target, context_lines)
    end

    local content, err, reason = chat_request(table.concat(parts, "\n"), target, #lines, input_chars)
    if not content then
        if reason == "too_large" and #lines > 1 then
            local lim = tonumber(tostring(err):match("Limit%s+(%d+)"))
            if lim and lim >= 300 then
                effective_max_tokens = math.min(effective_max_tokens or M.max_tokens_cap, math.max(300, math.floor(lim * 0.9)))
            end
            log(("api batch too large (%d lines), splitting"):format(#lines))
            return split_translate(lines, target, context_lines)
        end
        return nil, err, reason
    end

    local got, layout = parse_chat_json(content, #lines), "json"
    if not got then
        layout, got = "numbered", {}
        local last = nil
        for line in strip_thinking(content):gmatch("[^\n]+") do
            local n, txt = line:match("^%s*(%d+)%s*[|:%.%-]%s*(.-)%s*$")
            if n then
                n = tonumber(n)
                if n and n >= 1 and n <= #lines then got[n], last = txt, n end
            elseif last then
                got[last] = srt.trim((got[last] or "") .. " " .. line)
            end
        end
    end

    local out, missing = {}, 0
    for i = 1, #lines do
        if got[i] and got[i] ~= "" then out[i] = got[i] else missing = missing + 1 end
    end
    if missing > 0 then
        log(("llm reply missing %d/%d lines (%s): %s"):format(missing, #lines, layout, shorten(content, 300)))
        if #lines > 1 then async.sleep(M.next_pause()); return split_translate(lines, target, context_lines) end
        return nil, M.provider_name(M.chat_url) .. " reply missed " .. missing .. " of " .. #lines .. " line(s)", "missed"
    end
    return out
end

return M
