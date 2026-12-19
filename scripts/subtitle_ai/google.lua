-- google.lua - Google Translate fallback client with multi-client rotation and recursive bisection.

local utils = require "mp.utils"
local async, srt = require "async", require "srt"
local unpack = unpack or table.unpack

local M = {
    endpoint = "https://translate.googleapis.com/translate_a/single",
    tmp_dir = "/tmp",
    clients = { "dict-chrome-ex", "at", "gtx" },
    pause = 0.8,
    max_encoded = 4500,
    log_fn = nil,
}

local UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local working = 1

local function log(line) if M.log_fn then M.log_fn(line) end end

-- Count URL-encoded byte length (unreserved ASCII stays 1 byte; all other bytes become %XX).
function M.encoded_len(s)
    local _, safe = s:gsub("[%w%-%.%_~]", "")
    return safe + (#s - safe) * 3
end

-- Supports both {"sentences":[{"trans":..}]} (dj=1) and [[["trans","orig",..],..],..].
local function parse_reply(body)
    local data = utils.parse_json(body)
    if type(data) ~= "table" then return nil end
    local parts = {}
    if type(data.sentences) == "table" then
        for _, s in ipairs(data.sentences) do
            if type(s) == "table" and type(s.trans) == "string" then parts[#parts + 1] = s.trans end
        end
    elseif type(data[1]) == "table" then
        for _, seg in ipairs(data[1]) do
            if type(seg) == "table" and type(seg[1]) == "string" then parts[#parts + 1] = seg[1] end
        end
    end
    return #parts > 0 and table.concat(parts) or nil
end

local function request(text, target)
    local qfile = utils.join_path(M.tmp_dir, "translate_q.txt")
    local f = io.open(qfile, "wb")
    if not f then return nil, "can't write " .. qfile end
    f:write(text); f:close()

    return async.with_cleanup(function() os.remove(qfile) end, function()
        local last_err, all_blocked = "no Google client configured", true
        for n = 0, #M.clients - 1 do
            local i = (working - 1 + n) % #M.clients + 1
            local client = M.clients[i]
            local ok, res = async.run({
                "curl", "-sS", "--connect-timeout", "10", "-m", "30", "-G", M.endpoint,
                "-H", "User-Agent: " .. UA, "-H", "Accept: application/json, text/plain, */*",
                "-H", "Accept-Language: en-US,en;q=0.9,ar;q=0.8", "-w", "\n%{http_code}",
                "--data-urlencode", "client=" .. client, "--data-urlencode", "sl=auto",
                "--data-urlencode", "tl=" .. target, "--data-urlencode", "dt=t",
                "--data-urlencode", "dj=1", "--data-urlencode", "q@" .. qfile,
            })
            if not ok then
                local e, offline = async.curl_err(res), async.is_offline(res.status)
                log("network error: " .. e)
                return nil, (offline and "No internet / can't reach Google: " or "Network error: ") .. e, offline
            end
            local body, code = res.stdout:match("^(.*)\n(%d%d%d)%s*$")
            if not code then body, code = res.stdout, "000" end
            if code == "200" then
                local tr = parse_reply(body)
                if tr then working = i; return tr end
                all_blocked, last_err = false, "Google sent a non-translation reply (client=" .. client .. ")"
            else
                local bot = body:find("automated queries", 1, true) or body:find("unusual traffic", 1, true) or body:find("/sorry/", 1, true)
                last_err = "Google refused the request (HTTP " .. code .. (bot and ", 'automated queries' block" or "") .. ")"
                if code ~= "429" and code ~= "403" then all_blocked = false end
            end
            log(("client=%s HTTP %s: %s"):format(client, code, (body:sub(1, 300):gsub("%s+", " "))))
        end
        return nil, last_err, all_blocked
    end)
end

-- Translate lines; recursively bisect whenever Google merges lines.
function M.translate_lines(lines, target)
    local tr, err, fatal = request(table.concat(lines, "\n"), target)
    if not tr then return nil, err, fatal end
    local out = {}
    for l in (tr:gsub("\n$", "") .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
    if #out == #lines then return out end
    if #lines == 1 then return { srt.trim((tr:gsub("\n", " "))) } end
    local mid = math.floor(#lines / 2)
    async.sleep(M.pause)
    local a, e1, f1 = M.translate_lines({ unpack(lines, 1, mid) }, target)
    if not a then return nil, e1, f1 end
    async.sleep(M.pause)
    local b, e2, f2 = M.translate_lines({ unpack(lines, mid + 1) }, target)
    if not b then return nil, e2, f2 end
    for _, x in ipairs(b) do a[#a + 1] = x end
    return a
end

return M
