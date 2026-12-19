-- env.lua - shared mpv host helpers: paths, atomic I/O, OSD status overlay, and track placement.

local mp, msg, utils = require "mp", require "mp.msg", require "mp.utils"

local IS_WIN = package.config:sub(1, 1) == "\\"
local PID = tostring(utils.getpid())
local HOME = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
local TMP_ROOT = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or (IS_WIN and "C:\\Temp" or "/tmp")
local CACHE_ROOT = IS_WIN
    and (os.getenv("LOCALAPPDATA") or (HOME ~= "" and HOME or TMP_ROOT))
    or (os.getenv("XDG_CACHE_HOME") or ((HOME ~= "" and HOME or "/tmp") .. "/.cache"))
local LANG_NAME = {
    ar = "Arabic", en = "English", fr = "French", es = "Spanish", de = "German",
    ja = "Japanese", ko = "Korean", zh = "Chinese", ru = "Russian", tr = "Turkish",
    it = "Italian", pt = "Portuguese", hi = "Hindi", ur = "Urdu", fa = "Persian",
    id = "Indonesian", nl = "Dutch", pl = "Polish", uk = "Ukrainian",
}
local cmd_cache = {}

local M = {
    is_win = IS_WIN,
    cache_dir = utils.join_path(CACHE_ROOT, "mpv-subtitle-ai"),
    tmp_dir = utils.join_path(TMP_ROOT, "mpv-subtitle-ai-" .. PID),
    opts = nil,
    file_id = 0,
}
M.error_log = utils.join_path(M.cache_dir, "translate-error.log")

function M.log(line)
    local info = utils.file_info(M.error_log)
    local f = io.open(M.error_log, (info and info.size and info.size > 262144) and "w" or "a")
    if not f then return end
    f:write(os.date("%Y-%m-%d %H:%M:%S  ") .. tostring(line) .. "\n"); f:close()
end

function M.lang_name(code) return LANG_NAME[code] or code end
function M.short_model(name) return tostring(name or ""):match("([^/\\]+)$") or tostring(name or "") end

local PROVIDERS = {
    groq   = { name = "Groq",   chat = "https://api.groq.com/openai/v1/chat/completions",   model = "qwen/qwen3.8-27b", audio = "https://api.groq.com/openai/v1/audio/",   whisper = "whisper-large-v3-turbo", env = "GROQ_API_KEY" },
    openai = { name = "OpenAI", chat = "https://api.openai.com/v1/chat/completions",        model = "gpt-5-mini",       audio = "https://api.openai.com/v1/audio/",        whisper = "whisper-1",              env = "OPENAI_API_KEY" },
}

local function trim_s(s) return tostring(s or ""):match("^%s*(.-)%s*$") end

function M.provider_name(url)
    return tostring(url or ""):lower():find("api%.openai%.com") and "OpenAI" or "Groq"
end

-- Auto-detect Groq (gsk_...) vs OpenAI (sk-...) from api_key or environment variables.
function M.resolve_provider(opts, getenv)
    getenv = getenv or os.getenv
    local key = trim_s(opts.api_key)
    local pid = PROVIDERS[trim_s(opts.provider):lower()] and trim_s(opts.provider):lower() or nil
    if not pid then
        if key:match("^sk%-") then pid = "openai"
        elseif key:match("^gsk_") then pid = "groq"
        elseif key == "" then
            local g, o = trim_s(getenv("GROQ_API_KEY")), trim_s(getenv("OPENAI_API_KEY"))
            if g ~= "" then key, pid = g, "groq"
            elseif o ~= "" then key, pid = o, "openai" end
        end
        pid = pid or "groq"
    end
    local p = PROVIDERS[pid]
    if key == "" then key = trim_s(getenv(p.env)) end
    local model = trim_s(opts.model)
    opts.provider, opts.api_key = pid, key
    opts.chat_url, opts.audio_url = p.chat, p.audio
    opts.model = model ~= "" and model or p.model
    opts.whisper_api_model = p.whisper
    return pid
end

function M.exists(path)
    local info = utils.file_info(path)
    return info ~= nil and info.is_file
end

-- Resolve an executable from PATH (or %APPDATA%\mpv\bin on Windows); returns runnable path/name or nil.
function M.find_cmd(cmd)
    if type(cmd) ~= "string" or cmd == "" then return nil end
    if cmd_cache[cmd] ~= nil then return cmd_cache[cmd] or nil end
    local function resolve_file(p)
        if M.exists(p) then return p end
        local low = p:lower()
        if IS_WIN and not low:match("%.exe$") and not low:match("%.cmd$") and not low:match("%.bat$") then
            for _, ext in ipairs({ ".exe", ".cmd", ".bat" }) do
                if M.exists(p .. ext) then return p .. ext end
            end
        end
    end
    local found = false
    if cmd:find("[/\\]") then
        found = resolve_file(cmd) or false
    else
        local path_env = os.getenv("PATH") or os.getenv("Path") or (IS_WIN and "" or "/usr/local/bin:/usr/bin:/bin")
        for dir in path_env:gmatch(IS_WIN and "[^;]+" or "[^:]+") do
            dir = dir:gsub('^"', ""):gsub('"$', "")
            if dir ~= "" and resolve_file(utils.join_path(dir, cmd)) then found = cmd; break end
        end
        if not found and IS_WIN then
            local bin_dir = mp.command_native({ "expand-path", "~~/bin" }) or ""
            if bin_dir ~= "" then found = resolve_file(utils.join_path(bin_dir, cmd)) or false end
        end
    end
    cmd_cache[cmd] = found
    return found or nil
end

local function win_path(dir)
    return dir:gsub("/", "\\"):gsub("\\+$", "")
end

function M.mkdir(dir, mode)
    if not dir or dir == "" then return end
    local info = utils.file_info(dir)
    if info and info.is_dir then return end
    local args
    if IS_WIN then
        local wd = win_path(dir)
        if wd == "" or wd:match("^%a:$") then return end
        args = { "cmd", "/C", "mkdir", wd }
    else
        args = mode and { "mkdir", "-p", "-m", mode, dir } or { "mkdir", "-p", dir }
    end
    mp.command_native({ name = "subprocess", args = args, playback_only = false })
end

function M.rmdir(dir)
    if not dir or dir == "" then return end
    local args
    if IS_WIN then
        local wd = win_path(dir)
        if wd == "" or wd:match("^%a:$") then return end
        args = { "cmd", "/C", "rd", "/S", "/Q", wd }
    else
        args = { "rm", "-rf", dir }
    end
    mp.command_native({ name = "subprocess", args = args, playback_only = false })
end

function M.read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- Same-filesystem write prevents half-written .srt files; Windows rename requires removing an existing target.
function M.write_file(path, text)
    local tmp = path .. "." .. PID .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then error("can't write " .. path, 0) end
    local ok = f:write(text)
    f:close()
    if not ok then os.remove(tmp); error("can't write " .. path, 0) end
    if not os.rename(tmp, path) then
        if IS_WIN then os.remove(path) end
        if not os.rename(tmp, path) then os.remove(tmp); error("can't write " .. path, 0) end
    end
end

function M.cache_base(extra)
    local s = (mp.get_property("path") or "") .. "|" .. (extra or "")
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    local title = (mp.get_property("media-title") or "video"):gsub("[^%w%-_]+", "_"):sub(1, 50)
    return utils.join_path(M.cache_dir, title .. "-" .. string.format("%08x", h))
end

local overlay = mp.create_osd_overlay("ass-events")
overlay.res_x, overlay.res_y = 1280, 720

function M.status(text)
    if text then
        overlay.data = "{\\an7\\pos(24,70)\\fs20\\bord2\\shad0\\1c&HFFFFFF&\\3c&H000000&}" .. text:gsub("[{}\\]", "")
        overlay:update()
    else
        overlay:remove()
    end
end

function M.is_url(p)
    p = p or mp.get_property("path") or ""
    return p:match("^%a[%w+.-]*://") ~= nil and not p:match("^file://")
end

local function strip_file_uri(p)
    return p:gsub("^file:///+(%a:)", "%1"):gsub("^file://", "")
end

local function is_abs(p)
    return p:match("^/") ~= nil or p:match("^%a:[/\\]") ~= nil or p:match("^[/\\][/\\]") ~= nil
end

function M.normalize(p)
    p = strip_file_uri(tostring(p or ""))
    if p == "" or M.is_url(p) then return p end
    if not is_abs(p) then
        p = utils.join_path(mp.get_property("working-directory") or "", p)
    end
    p = p:gsub("\\", "/")
    local unc = p:match("^//") and "//" or ""
    local rest = unc ~= "" and p:sub(3) or p
    local prev
    repeat prev = rest; rest = rest:gsub("/%./", "/") until rest == prev
    rest = rest:gsub("//+", "/")
    p = unc .. rest
    if #p > 1 and not p:match("^%a:/$") and p ~= "//" then p = p:gsub("/$", "") end
    return p
end

function M.path_key(p)
    local n = M.normalize(p)
    return IS_WIN and n:lower() or n
end

function M.media_path() return M.normalize(mp.get_property("path")) end

function M.media_name()
    local raw = M.is_url() and mp.get_property("media-title") or mp.get_property("filename/no-ext")
    -- Strip characters forbidden on Windows & POSIX (: * ? " < > | / \) and trailing dots/spaces.
    local name = (raw or "video"):gsub('[%c/\\:%*%?"<>|]', " "):gsub("%s+", " "):gsub("^[%s%.]+", ""):gsub("[%.%s]+$", "")
    if #name > 150 then name = name:sub(1, 150):gsub("[\128-\191]+$", ""):gsub("[\192-\255]$", ""):gsub("[%.%s]+$", "") end
    return name ~= "" and name or "video"
end

function M.url_dir() return mp.command_native({ "expand-path", M.opts.url_save_dir }) end

local function dir_writable(dir)
    local test = utils.join_path(dir, ".mpv-subtitle-ai-" .. PID)
    local f = io.open(test, "w")
    if not f then return false end
    f:close(); os.remove(test)
    return true
end

function M.sub_path(kind, lang, base)
    local mode, d = M.opts.save_to, nil
    if mode == "video" then
        d = (not M.is_url()) and (utils.split_path(M.media_path())) or nil
        if not d or d == "" or not dir_writable(d) then
            if d and d ~= "" then msg.warn("video folder is read-only, saving in " .. M.url_dir()) end
            d = M.url_dir()
        end
    elseif mode ~= "" and mode ~= "cache" then
        d = mp.command_native({ "expand-path", mode })
    end
    if d and d ~= "" then
        M.mkdir(d)
        if not dir_writable(d) then msg.warn("can't write to " .. d .. ", using cache"); d = nil end
    else
        d = nil
    end
    local file = M.media_name() .. "." .. kind .. "." .. (lang ~= "auto" and lang or "und") .. ".srt"
    return d and utils.join_path(d, file) or (base .. "." .. kind .. "." .. lang .. ".srt")
end

function M.where(path)
    if not path then return "" end
    local dir, file = utils.split_path(path)
    local dir_n = M.normalize(dir)
    local place = (not M.is_url() and M.path_key(dir) == M.path_key((utils.split_path(M.media_path()))))
        and "next to the video" or ("in " .. (dir_n:match("([^/\\]+)$") or dir_n))
    return "\nSaved: " .. file .. "  (" .. place .. ")"
end

function M.translate_engine_name()
    local mode = (M.opts.translate_engine or "auto"):lower()
    local force_llm = (mode == "groq" or mode == "ai" or mode == "llm")
    local has_llm = M.opts.api_key ~= "" and M.opts.model ~= ""
    return (force_llm or (mode == "auto" and has_llm))
        and M.provider_name(M.opts.chat_url) or "Google"
end

function M.translate_error(err)
    local shown = HOME ~= "" and M.error_log:gsub("^" .. HOME:gsub("%p", "%%%0"), "~") or M.error_log
    return "Translation failed: " .. tostring(err) .. "\nDetails: " .. shown
end

function M.sub_tracks()
    local out = {}
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "sub" then out[#out + 1] = t end
    end
    return out
end

function M.track_by_id(id)
    for _, t in ipairs(M.sub_tracks()) do if t.id == id then return t end end
end

function M.track_by_file(file)
    local want = M.path_key(file)
    for _, t in ipairs(M.sub_tracks()) do
        if t.external and M.path_key(t["external-filename"]) == want then return t end
    end
end

function M.show_file(file, title, lang, select_track)
    local t = M.track_by_file(file)
    if t then mp.commandv("sub-reload", tostring(t.id))
    else mp.commandv("sub-add", file, select_track and "select" or "auto", title, lang) end
    t = M.track_by_file(file)
    if t and select_track then mp.set_property_number("sid", t.id) end
    return t and t.id
end

function M.set_secondary(id)
    if M.opts.show_original and id then
        mp.set_property_number("secondary-sid", id)
        mp.set_property_bool("secondary-sub-visibility", true)
    end
end

-- Place a translated track once; on subsequent live batch updates, only reload without hijacking sid.
function M.place_translation(file, title, lang, src, reload, already_shown)
    local keep, sec = mp.get_property_number("sid"), mp.get_property_number("secondary-sid")
    local id
    if reload then
        id = M.show_file(file, title, lang, false)
        if already_shown then return id end
    else
        local t = M.track_by_file(file)
        if not t then mp.commandv("sub-add", file, "cached", title, lang); t = M.track_by_file(file) end
        id = t and t.id
    end
    if not id then return end
    local primary, fid = (M.opts.translate_primary or keep == nil), M.file_id
    local function apply()
        if M.file_id ~= fid then return end
        if primary then
            mp.set_property_number("sid", id)
            local other = (src and src.id ~= id and src.id) or (sec and sec ~= id and sec) or nil
            if other then M.set_secondary(other) end
        elseif keep ~= id then
            if keep ~= nil then mp.set_property_number("sid", keep) end
            mp.set_property_number("secondary-sid", id)
            mp.set_property_bool("secondary-sub-visibility", true)
        end
    end
    if reload then mp.add_timeout(0.1, apply) else apply() end
    return id
end

return M
