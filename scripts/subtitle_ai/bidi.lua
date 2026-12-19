-- bidi.lua - Arabic/English bidirectional isolation and protected term placeholders.

local srt = require "srt"

local M = {}

local PRESETS = {
    trading = {
        "power of three", "power of 3", "Po3s", "Po3", "P03", "judas swing", "Judas swing", "Devil's Mark", "Judas",
        "internal structure", "intraday", "minis", "previous month high", "previous month low", "previous day high",
        "previous day low", "previous week high", "previous week low", "higher time frame", "higher timeframe",
        "lower time frame", "lower timeframe", "time frame", "timeframe", "two-month open", "pre-session low",
        "pre-session", "pre-market analysis", "pre-market", "draw on liquidity", "crack in correlation",
        "quarterly theory", "market maker model", "market maker models", "market maker", "smart money reversal",
        "smart money", "order block", "order blocks", "fair value gap", "fair value gaps", "points of interest",
        "point of interest", "PD Array", "PD Arrays", "engineered liquidity", "liquidity sweep",
        "sell side delivery", "buy side delivery", "sell side", "buy side", "silver bullet", "kill zone", "killzone",
        "premium", "discount", "all-time high", "all-time highs", "displacement", "imbalance", "equilibrium", "bias",
        "stop loss", "take profit", "risk reward", "break even", "SL", "TP", "trade copier",
        "SMT", "CISD", "MSS", "BOS", "CHoCH", "ICT", "NWOG", "NDOG", "AMD", "BISI", "SIBI", "MFFU", "PDA", "FVG",
        "IFVG", "OTE", "EQ", "FOMC", "CST", "EST", "PPI", "CPI", "NFP", "FOMO", "QT", "AM session", "PM session",
        "NQ", "ES", "YM", "MNQ", "MES", "Nasdaq", "New York", "a.m.", "p.m.",
        "30-minute", "15-minute", "5-minute", "1-minute", "90-minute", "15-second", "1-second",
        "4-hour", "2-hour", "1-hour", "6-hour",
    },
    trading_extra = {
        "open", "close", "high", "low", "highs", "lows", "range", "candle", "wick", "trend", "swing", "chart",
        "entry", "entries", "setup", "setups", "session", "sessions", "structure", "model", "models", "narrative",
        "correlation", "long", "longs", "short", "shorts", "daily", "weekly", "monthly", "quarterly", "yearly",
        "point", "points", "minute", "minutes", "second", "seconds", "hour", "hours", "reversal", "retracement",
        "pullback", "consolidation", "expansion", "continuation", "accumulation", "distribution", "manipulation",
        "reclaimed", "order filled", "liquidity",
    },
    tech = {
        "API", "CLI", "GPU", "CPU", "RAM", "SSD", "SSH", "Git", "GitHub", "Docker", "Linux", "Wayland", "Vulkan",
        "Python", "JavaScript", "TypeScript", "Rust", "SQL", "JSON", "HTTP", "HTTPS", "URL", "LLM", "AI", "UI",
        "UX", "SDK", "CI/CD", "mpv", "FFmpeg",
    },
}

-- Resolve keep_terms ("off"/"", "trading", "trading-extra", "tech", or custom CSV) indexed by first byte.
function M.resolve_terms(spec)
    local mode = srt.trim(spec):lower()
    local list = {}
    if mode == "" or mode == "off" or mode == "none" then
        return { by_byte = {} }
    elseif mode == "trading" then
        list = PRESETS.trading
    elseif mode == "trading-extra" or mode == "extra" then
        for _, t in ipairs(PRESETS.trading) do list[#list + 1] = t end
        for _, t in ipairs(PRESETS.trading_extra) do list[#list + 1] = t end
    elseif mode == "tech" then
        list = PRESETS.tech
    else
        for t in tostring(spec):gmatch("[^,]+") do list[#list + 1] = t end
    end
    local terms, seen, by_byte = {}, {}, {}
    for _, raw in ipairs(list) do
        local orig = srt.trim(raw)
        local low = orig:lower()
        if low ~= "" and not seen[low] then
            seen[low] = true
            terms[#terms + 1] = { low = low, orig = orig }
        end
    end
    -- Longest match first prevents shorter substrings from splitting multi-word terms.
    table.sort(terms, function(a, b) return #a.low > #b.low end)
    for idx, t in ipairs(terms) do
        t.idx = idx
        local b = t.low:byte(1)
        by_byte[b] = by_byte[b] or {}
        by_byte[b][#by_byte[b] + 1] = t
    end
    terms.by_byte = by_byte
    return terms
end

-- Replace protected English terms with opaque [[0]], [[1]] tokens so the LLM copies them verbatim.
function M.protect_batch(plains, terms)
    local by_byte = terms.by_byte
    local local_terms, by_term, lines = {}, {}, {}
    for li, text in ipairs(plains) do
        local out, i, n, low = {}, 1, #text, text:lower()
        while i <= n do
            local hit
            for _, t in ipairs(by_byte and by_byte[low:byte(i)] or terms) do
                local tl = #t.low
                if low:sub(i, i + tl - 1) == t.low then
                    local before = i > 1 and low:sub(i - 1, i - 1) or ""
                    local after = low:sub(i + tl, i + tl)
                    if (before == "" or not before:match("[%w_]")) and (after == "" or not after:match("[%w_]")) then
                        hit = t; break
                    end
                end
            end
            if hit then
                local lid = by_term[hit.idx]
                if not lid then
                    lid = #local_terms
                    by_term[hit.idx], local_terms[lid + 1] = lid, hit
                end
                out[#out + 1], i = "[[" .. lid .. "]]", i + #hit.low
            else
                out[#out + 1], i = text:sub(i, i), i + 1
            end
        end
        lines[li] = table.concat(out)
    end
    return lines, local_terms
end

local RLI, LRI, PDI = "\226\129\167", "\226\129\166", "\226\129\169"
local MARKS = { "\226\128\142", "\226\128\143", "\216\156", "\226\129\166", "\226\129\167", "\226\129\168", "\226\129\169" }
local ARABIC_DIGITS = {
    ["\217\160"] = "0", ["\217\161"] = "1", ["\217\162"] = "2", ["\217\163"] = "3", ["\217\164"] = "4",
    ["\217\165"] = "5", ["\217\166"] = "6", ["\217\167"] = "7", ["\217\168"] = "8", ["\217\169"] = "9",
}

local function norm_tokens(text)
    return (text:gsub("%[%[(.-)%]%]", function(inner)
        local norm = inner:gsub("\217[\160-\169]", ARABIC_DIGITS):match("^%s*(%d+)%s*$")
        return norm and ("[[" .. norm .. "]]") or nil
    end))
end

function M.strip_marks(s)
    for _, m in ipairs(MARKS) do s = s:gsub(m, "") end
    return s
end

function M.has_arabic(s) return s:find("[\216-\219][\128-\191]") ~= nil end

-- Verify every line keeps the exact multiset of [[id]] placeholders (catches swaps/drops).
function M.marks_valid(src_lines, dst_lines, max_count)
    if #src_lines ~= #dst_lines then return false end
    for i = 1, #src_lines do
        local need, got = {}, {}
        for d in src_lines[i]:gmatch("%[%[(%d+)%]%]") do need[d] = (need[d] or 0) + 1 end
        for d in norm_tokens(M.strip_marks(dst_lines[i] or "")):gmatch("%[%[(%d+)%]%]") do
            local n = tonumber(d)
            if not n or n >= max_count then return false end
            got[d] = (got[d] or 0) + 1
        end
        for k, v in pairs(need) do if got[k] ~= v then return false end end
        for k, v in pairs(got) do if need[k] ~= v then return false end end
    end
    return true
end

function M.restore(text, local_terms)
    return (norm_tokens(M.strip_marks(text)):gsub("%[%[(%d+)%]%]", function(d)
        local t = local_terms[tonumber(d) + 1]
        return t and t.orig or ""
    end))
end

local function ltr_end(s, i)
    local j = i
    while true do
        local w = s:match("^[%+%-]%d", j) and s:match("^[%+%-][%d%w%$&'%._%-%%:,/]*", j)
            or s:match("^[%a%d%$][%w%$&'%._%-%%:,/]*", j)
        local trimmed = w and w:gsub("[%.,:;!?]+$", "") or ""
        if trimmed == "" then break end
        j = j + #trimmed
        local sp = s:match("^[ \194\160]+", j)
        if sp and (s:match("^[%a%d%$]", j + #sp) or s:match("^[%+%-]%d", j + #sp)) then j = j + #sp else break end
    end
    return j
end

-- Wrap Arabic in RTL isolate and Latin/number runs (including signed numbers like -5%) in LTR isolates.
function M.bidi(text)
    text = M.strip_marks(text)
    if text == "" then return text end
    local out, i, wrapped = {}, 1, 0
    while i <= #text do
        local c = text:sub(i, i)
        local j = (c:match("[%a%d%$]") or text:match("^[%+%-]%d", i)) and ltr_end(text, i) or i
        if j > i then
            out[#out + 1], wrapped, i = LRI .. text:sub(i, j - 1) .. PDI, wrapped + 1, j
        else
            out[#out + 1], i = c, i + 1
        end
    end
    if wrapped == 0 or not M.has_arabic(text) then return text end
    return RLI .. table.concat(out) .. PDI
end

return M
