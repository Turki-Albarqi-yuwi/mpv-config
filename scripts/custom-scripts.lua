-- Active shaders OSD readout, cross-platform smart paste, auto-restoring CPU vf toggle,
-- on-demand zero-copy GPU auto-crop, and cycle-commands.
local mp, utils = require "mp", require "mp.utils"
local IS_WIN = package.config:sub(1, 1) == "\\"

local function is_file(p) local info = utils.file_info(p); return info ~= nil and info.is_file end

local cmd_cache = {}
local function find_cmd(cmd)
    if cmd_cache[cmd] ~= nil then return cmd_cache[cmd] or nil end
    local function resolve_file(p)
        if is_file(p) then return p end
        local low = p:lower()
        if IS_WIN and not low:match("%.exe$") and not low:match("%.cmd$") and not low:match("%.bat$") then
            for _, ext in ipairs({ ".exe", ".cmd", ".bat" }) do
                if is_file(p .. ext) then return p .. ext end
            end
        end
    end
    local found = false
    local path_env = os.getenv("PATH") or os.getenv("Path") or (IS_WIN and "" or "/usr/local/bin:/usr/bin:/bin")
    for dir in path_env:gmatch(IS_WIN and "[^;]+" or "[^:]+") do
        dir = dir:gsub('^"', ""):gsub('"$', "")
        if dir ~= "" and resolve_file(utils.join_path(dir, cmd)) then found = cmd; break end
    end
    if not found and IS_WIN then
        local bin_dir = mp.command_native({ "expand-path", "~~/bin" }) or ""
        if bin_dir ~= "" then found = resolve_file(utils.join_path(bin_dir, cmd)) or false end
    end
    cmd_cache[cmd] = found
    return found or nil
end

mp.register_script_message("show-shaders", function()
    local shaders = mp.get_property_native("glsl-shaders") or {}
    if #shaders == 0 then mp.osd_message("No shaders active", 3); return end
    local names = {}
    for i, path in ipairs(shaders) do names[i] = "• " .. (path:match("([^/\\]+)$") or path) end
    mp.osd_message(table.concat(names, "\n"), 5)
end)

local paste_gen, paste_handle = 0, nil

local function first_line(raw)
    for line in tostring(raw or ""):gmatch("[^\r\n]+") do
        local s = line:match("^%s*(.-)%s*$")
        if s ~= "" then
            if #s > 1 and ((s:sub(1, 1) == '"' and s:sub(-1) == '"') or (s:sub(1, 1) == "'" and s:sub(-1) == "'")) then
                s = s:sub(2, -2)
            end
            return s
        end
    end
end

local function load_pasted(raw, append)
    local text = first_line(raw)
    if not text then mp.osd_message("Clipboard empty!"); return end
    mp.commandv("loadfile", text, append and "append-play" or "replace")
    mp.osd_message(append and "Added to playlist" or "Playing from clipboard")
end

local function clipboard_fallback_args()
    if IS_WIN then return nil end
    if os.getenv("WAYLAND_DISPLAY") and find_cmd("wl-paste") then return { "wl-paste", "--no-newline" } end
    if find_cmd("xclip") then return { "xclip", "-o", "-selection", "clipboard" } end
    if find_cmd("xsel") then return { "xsel", "-ob" } end
    if find_cmd("wl-paste") then return { "wl-paste", "--no-newline" } end
end

mp.register_script_message("smart-paste", function(mode)
    local append = (mode == "append")
    mp.commandv("update-clipboard", "text", "500")
    local raw = mp.get_property("clipboard/text") or ""
    if first_line(raw) then load_pasted(raw, append); return end
    -- GNOME Mutter lacks ext-data-control-v1, so vo clipboard can return empty when unfocused; fall back to system CLI.
    local args = clipboard_fallback_args()
    if not args then mp.osd_message("Clipboard empty!"); return end
    paste_gen = paste_gen + 1
    local gen = paste_gen
    if paste_handle then pcall(mp.abort_async_command, paste_handle) end
    paste_handle = mp.command_native_async({
        name = "subprocess", args = args, capture_stdout = true, playback_only = false,
    }, function(ok, res)
        if gen ~= paste_gen then return end
        paste_handle = nil
        load_pasted((ok and res and res.status == 0) and res.stdout or nil, append)
    end)
end)

-- Switch to copy-back hwdec only while CPU video filters are active; restore zero-copy hwdec when all are off.
local saved_hwdec = nil
local function active_vf(label)
    for _, f in ipairs(mp.get_property_native("vf") or {}) do
        if f.enabled ~= false and (not label or f.label == label) then return true end
    end
    return false
end

mp.register_script_message("toggle-cpu-vf", function(label, filter, title)
    if not label or not filter then return end
    if active_vf(label) then
        mp.commandv("vf", "remove", "@" .. label)
        if saved_hwdec and not active_vf() then
            mp.set_property("hwdec", saved_hwdec)
            saved_hwdec = nil
        end
        mp.osd_message((title or label) .. ": OFF", 2)
    else
        local cur = mp.get_property("hwdec") or ""
        local active = mp.get_property("hwdec-current") or ""
        local copy_mode = active == "vaapi" and "vaapi-copy" or (active == "d3d11va" and "d3d11va-copy" or "auto-copy")
        local shown = cur
        if cur ~= "vaapi-copy" and cur ~= "d3d11va-copy" and cur ~= "auto-copy" and cur ~= "no" then
            saved_hwdec = saved_hwdec or cur
            mp.set_property("hwdec", copy_mode)
            shown = copy_mode
        end
        mp.commandv("vf", "add", "@" .. label .. ":" .. filter)
        mp.osd_message((title or label) .. ": ON (hwdec=" .. shown .. ")", 2)
    end
end)

local YTDL_HOSTS = { "youtube%.com", "youtu%.be", "vimeo%.com", "twitch%.tv", "dailymotion%.com", "tiktok%.com" }
local function is_ytdl_url(p)
    if p:match("^ytdl://") then return true end
    local host = p:lower():match("^https?://([^/]+)")
    if not host then return false end
    for _, pat in ipairs(YTDL_HOSTS) do if host:find(pat) then return true end end
    return false
end

-- On-demand black-bar detection via async ffmpeg cropdetect -> native GPU video-crop (never drops hwdec).
local crop_gen, crop_handle = 0, nil
local function cancel_crop()
    crop_gen = crop_gen + 1
    if crop_handle then pcall(mp.abort_async_command, crop_handle); crop_handle = nil end
end

mp.register_script_message("auto-crop", function()
    if (mp.get_property("video-crop") or "") ~= "" then
        cancel_crop()
        mp.set_property("video-crop", "")
        mp.osd_message("Auto-crop: OFF", 2)
        return
    end
    local ffmpeg_bin = find_cmd("ffmpeg")
    if not ffmpeg_bin then mp.osd_message("Auto-crop: ffmpeg not found - install ffmpeg first", 3); return end
    local path = (mp.get_property("path") or ""):gsub("^file:///+(%a:)", "%1"):gsub("^file://", "")
    local pos = mp.get_property_number("time-pos") or 0
    local vw, vh = mp.get_property_number("width"), mp.get_property_number("height")
    if path == "" or not vw or not vh then mp.osd_message("Auto-crop: no active video", 2); return end
    if is_ytdl_url(path) then mp.osd_message("Auto-crop: use Alt+9 (Fill Video) on YouTube/web streams", 2.5); return end

    cancel_crop()
    local gen = crop_gen
    mp.osd_message("Auto-crop: detecting bars...", 2)
    local args = { ffmpeg_bin, "-nostdin", "-hide_banner", "-loglevel", "info" }
    if path:match("^https?://") then
        for _, v in ipairs({ "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "5" }) do args[#args + 1] = v end
    end
    for _, v in ipairs({ "-ss", string.format("%.2f", math.max(0, pos)), "-i", path, "-frames:v", "8", "-vf", "cropdetect=24:2:0", "-f", "null", "-" }) do
        args[#args + 1] = v
    end
    crop_handle = mp.command_native_async({
        name = "subprocess", args = args, capture_stderr = true, playback_only = true,
    }, function(ok, res)
        if gen ~= crop_gen then return end
        crop_handle = nil
        local w, h, x, y
        for cw, ch, cx, cy in ((res and res.stderr) or ""):gmatch("crop=(%d+):(%d+):(%d+):(%d+)") do
            w, h, x, y = tonumber(cw), tonumber(ch), tonumber(cx), tonumber(cy)
        end
        if not ok or not w or not h or w < 64 or h < 64 then
            mp.osd_message("Auto-crop: detection failed", 2.5); return
        end
        if math.abs(w - vw) <= 4 and math.abs(h - vh) <= 4 then
            mp.osd_message("Auto-crop: no black bars detected", 2); return
        end
        local spec = string.format("%dx%d+%d+%d", w, h, x, y)
        mp.set_property("video-crop", spec)
        mp.osd_message("Auto-crop: " .. spec, 2.5)
    end)
end)

mp.register_event("end-file", function()
    cancel_crop()
    if (mp.get_property("video-crop") or "") ~= "" then mp.set_property("video-crop", "") end
    if saved_hwdec and not active_vf() then
        mp.set_property("hwdec", saved_hwdec)
        saved_hwdec = nil
    end
end)

mp.register_event("shutdown", function()
    cancel_crop()
    paste_gen = paste_gen + 1
    if paste_handle then pcall(mp.abort_async_command, paste_handle); paste_handle = nil end
end)

local cycle_state = {}
mp.register_script_message("cycle-commands", function(...)
    local cmds = { ... }
    if #cmds == 0 then return end
    local key = table.concat(cmds, "\0")
    local idx = (cycle_state[key] or 0) % #cmds + 1
    cycle_state[key] = idx
    mp.command(cmds[idx])
end)
