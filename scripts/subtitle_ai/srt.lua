-- srt.lua - pure SRT parsing, formatting, UTF-8 validation, overlap fixing, and cleanup.

local M = {}

local TIME = "(%d+):(%d%d):(%d%d)[,.](%d+)%s*%-%->%s*(%d+):(%d%d):(%d%d)[,.](%d+)"
local ENTITIES = { amp = "&", quot = '"', apos = "'", lt = "<", gt = ">", nbsp = " ", ["#39"] = "'", ["#x27"] = "'", ["#34"] = '"' }
local FAKE = {
    "thanks for watching", "thank you for watching", "please subscribe", "subtitles by", "captioned by",
    "amara.org", "subscribe to", "اشتركوا في القناة", "اشترك في القناة", "لا تنسوا الاشتراك",
    "نانسي قنقر", "ترجمة نانسي", "شكرا للمشاهدة", "شكراً للمشاهدة", "شكرا على المشاهدة",
}

function M.trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
function M.utf8_len(s) return (select(2, tostring(s or ""):gsub("[^\128-\191]", ""))) end
function M.cue_key(c) return math.floor(c.start + 0.5) .. ":" .. math.floor(c.stop + 0.5) end

-- Strict UTF-8 check so legacy Windows-1256 .srt files route through ffmpeg cp1256 fallback.
function M.is_valid_utf8(s)
    local i, n = 1, #s
    local function cont(b) return b and b >= 0x80 and b <= 0xBF end
    while i <= n do
        local b = s:byte(i)
        if b < 0x80 then
            i = i + 1
        elseif b >= 0xC2 and b <= 0xDF then
            if not cont(s:byte(i + 1)) then return false end
            i = i + 2
        elseif b >= 0xE0 and b <= 0xEF then
            local b2, b3 = s:byte(i + 1), s:byte(i + 2)
            if not (cont(b2) and cont(b3)) or (b == 0xE0 and b2 < 0xA0) or (b == 0xED and b2 > 0x9F) then return false end
            i = i + 3
        elseif b >= 0xF0 and b <= 0xF4 then
            local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
            if not (cont(b2) and cont(b3) and cont(b4)) or (b == 0xF0 and b2 < 0x90) or (b == 0xF4 and b2 > 0x8F) then return false end
            i = i + 4
        else
            return false
        end
    end
    return true
end

local function ms(h, m, s, f)
    return ((tonumber(h) * 60 + tonumber(m)) * 60 + tonumber(s)) * 1000 + tonumber((f .. "000"):sub(1, 3))
end

local function clean(text)
    text = text:gsub("<[^>]*>", ""):gsub("{[^}]*}", ""):gsub("\\[Nn]", "\n")
    text = text:gsub("&([#a-zA-Z0-9]+);", function(e) return ENTITIES[e:lower()] end)
    return M.trim((text:gsub("[ \t]+\n", "\n"):gsub("\n[ \t]+", "\n")))
end

function M.parse(text)
    text = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    local cues, cur = {}, nil
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local h1, m1, s1, f1, h2, m2, s2, f2 = line:match(TIME)
        if h1 then
            cur = { start = ms(h1, m1, s1, f1), stop = ms(h2, m2, s2, f2), lines = {} }
            cues[#cues + 1] = cur
        elseif line:match("^%s*$") then
            cur = nil
        elseif cur then
            cur.lines[#cur.lines + 1] = line
        end
    end
    local out = {}
    for _, c in ipairs(cues) do
        local t = clean(table.concat(c.lines, "\n"))
        if t ~= "" then out[#out + 1] = { start = c.start, stop = c.stop, text = t } end
    end
    return out
end

local function ts(t)
    t = math.max(0, math.floor(t + 0.5))
    return string.format("%02d:%02d:%02d,%03d", math.floor(t / 3600000), math.floor(t / 60000) % 60, math.floor(t / 1000) % 60, t % 1000)
end

local function by_time(a, b) return a.start ~= b.start and a.start < b.start or a.stop < b.stop end

-- Clamp overlapping cues before the next strictly later cue (keeps simultaneous cues paired).
function M.fix_overlaps(cues)
    local sorted = {}
    for i, c in ipairs(cues) do sorted[i] = { start = c.start, stop = c.stop, text = c.text } end
    table.sort(sorted, by_time)
    local j = 1
    for i = 1, #sorted do
        if j <= i then j = i + 1 end
        while j <= #sorted and sorted[j].start <= sorted[i].start do j = j + 1 end
        if j <= #sorted and sorted[i].stop > sorted[j].start then sorted[i].stop = sorted[j].start end
    end
    return sorted
end

-- Sort and deduplicate exact (start, stop, text) cues before serializing to SRT.
function M.format(cues)
    local sorted = {}
    for i, c in ipairs(cues) do sorted[i] = c end
    table.sort(sorted, by_time)
    local out, idx, prev = {}, 0, nil
    for _, c in ipairs(sorted) do
        local sig = M.cue_key(c) .. "\0" .. c.text
        if sig ~= prev then
            prev, idx = sig, idx + 1
            out[idx] = idx .. "\n" .. ts(c.start) .. " --> " .. ts(c.stop) .. "\n" .. c.text .. "\n"
        end
    end
    return table.concat(out, "\n")
end

-- Drop Whisper silence hallucinations and consecutive repeat loops (ignoring case/punctuation).
function M.filter_whisper(cues)
    local out, last_norm, repeats = {}, nil, 0
    for _, c in ipairs(cues) do
        local low, fake = c.text:lower(), false
        for _, f in ipairs(FAKE) do if low:find(f, 1, true) then fake = true; break end end
        if not fake then
            local rest = low:gsub("%b[]", ""):gsub("%b()", ""):gsub("\226\153[\170\171]", ""):gsub("[%s%p]", "")
            if rest ~= "" then
                local norm = low:gsub("[%s%p]+", "")
                repeats = (norm ~= "" and norm == last_norm) and (repeats + 1) or 0
                last_norm = norm
                if repeats < 2 then out[#out + 1] = c end
            end
        end
    end
    return out
end

-- Clean YouTube rolling-window captions; leave normal (non-rolling) subtitles untouched.
function M.de_roll(cues)
    local out, rolled, prev_last = {}, 0, nil
    for _, c in ipairs(cues) do
        if c.stop - c.start > 50 then
            local lines = {}
            for l in (c.text .. "\n"):gmatch("([^\n]*)\n") do
                local t = M.trim(l)
                if t ~= "" then lines[#lines + 1] = t end
            end
            if #lines > 1 and prev_last and lines[1] == prev_last then
                table.remove(lines, 1)
                rolled = rolled + 1
            end
            if #lines > 0 then
                out[#out + 1] = { start = c.start, stop = c.stop, text = table.concat(lines, "\n") }
                prev_last = lines[#lines]
            end
        end
    end
    if #out > 0 and rolled >= math.max(2, #out * 0.2) then return M.fix_overlaps(out), true end
    return cues, false
end

function M.shift(cues, offset_ms)
    for _, c in ipairs(cues) do c.start, c.stop = c.start + offset_ms, c.stop + offset_ms end
    return cues
end

return M
