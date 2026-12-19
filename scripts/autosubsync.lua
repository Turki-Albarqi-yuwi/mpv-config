-- autosubsync.lua - non-blocking subtitle sync via alass + ffmpeg (LuaJIT 2.1).
-- Handles local/Stremio streams, embedded & Whisper/synced reference subs, CP1256 + messy-SRT recovery,
-- read-only folders, atomic same-FS saves, deduplicated track reload, and median shift OSD feedback.
-- Binding (nil default for input-default-bindings=no): script-binding autosubsync/sync

local mp, msg, utils = require "mp", require "mp.msg", require "mp.utils"

local IS_WIN = package.config:sub(1, 1) == "\\"
local PID = tostring(utils.getpid())
local TMP_ROOT = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or (IS_WIN and "C:\\Temp" or "/tmp")
local TMP = utils.join_path(TMP_ROOT, "mpv-autosubsync-" .. PID)

local function is_file(p) local info = utils.file_info(p); return info ~= nil and info.is_file end

local cmd_cache = {}
local function find_cmd(cmd)
    if type(cmd) ~= "string" or cmd == "" then return nil end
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

-- Locate alass across Linux (~/.local/bin for GUI mpv) and Windows (alass.exe / alass-cli.exe / cargo / mpv bin).
local ALASS_BIN = (function()
    local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
    if IS_WIN then
        local bin_dir = mp.command_native({ "expand-path", "~~/bin" }) or ""
        local localapp = os.getenv("LOCALAPPDATA") or ""
        local dirs = { bin_dir, home ~= "" and utils.join_path(home, ".cargo\\bin") or "", localapp ~= "" and utils.join_path(localapp, "Programs\\alass") or "" }
        for _, d in ipairs(dirs) do
            if d ~= "" then
                for _, name in ipairs({ "alass.exe", "alass-cli.exe" }) do
                    local p = utils.join_path(d, name)
                    if is_file(p) then return p end
                end
            end
        end
        return find_cmd("alass") or find_cmd("alass-cli") or "alass"
    end
    for _, p in ipairs({ home ~= "" and utils.join_path(home, ".local/bin/alass") or nil, "/usr/local/bin/alass", "/usr/bin/alass" }) do
        if is_file(p) then return p end
    end
    return find_cmd("alass") or find_cmd("alass-cli") or "alass"
end)()

local TEXT_CODECS = { subrip = true, ass = true, ssa = true, webvtt = true, mov_text = true, text = true, srt = true, ttml = true, sami = true }
local IMAGE_CODECS = { hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true, xsub = true }
local state = { gen = 0, handle = nil, running = false, tmp_ok = false, job_temps = {}, file_temps = {}, last_sync = nil }

local function is_url(s) return type(s) == "string" and s:match("^%a[%w+.-]*://") ~= nil and not s:match("^file://") end
local function ext_of(p) return tostring(p or ""):lower():gsub("[?#].*$", ""):match("%.([a-z0-9]+)$") end
local function is_ass(sub, path)
    local c, e = tostring(sub.codec or ""):lower(), ext_of(path)
    return c == "ass" or c == "ssa" or e == "ass" or e == "ssa"
end

local function is_abs(p)
    return p:match("^/") ~= nil or p:match("^%a:[/\\]") ~= nil or p:match("^[/\\][/\\]") ~= nil
end

local function norm_path(p)
    p = tostring(p or ""):gsub("^file:///+(%a:)", "%1"):gsub("^file://", "")
    if p == "" or is_url(p) then return p end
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

local function path_key(p)
    local n = norm_path(p)
    return IS_WIN and n:lower() or n
end

local function rm_all(list) for _, f in ipairs(list or {}) do os.remove(f) end end
local function clear_job_temps() rm_all(state.job_temps); state.job_temps = {} end

local function abort_job(silent)
    state.gen = state.gen + 1
    local was = state.running
    state.running = false
    if state.handle then pcall(mp.abort_async_command, state.handle); state.handle = nil end
    clear_job_temps()
    if was and not silent then mp.osd_message("AutoSubSync: cancelled", 2) end
end

local function win_path(dir) return dir:gsub("/", "\\"):gsub("\\+$", "") end

local function ensure_tmp()
    if state.tmp_ok then return true end
    local info = utils.file_info(TMP)
    if info and info.is_dir then state.tmp_ok = true; return true end
    local args = IS_WIN and { "cmd", "/C", "mkdir", win_path(TMP) } or { "mkdir", "-p", "-m", "700", TMP }
    local res = mp.command_native({ name = "subprocess", args = args, playback_only = false })
    state.tmp_ok = res ~= nil and res.status == 0
    return state.tmp_ok
end

local function run_async(args, gen, on_done)
    local h
    h = mp.command_native_async({
        name = "subprocess", args = args, capture_stdout = true, capture_stderr = true, playback_only = false,
    }, function(ok, res, err)
        if state.handle == h then state.handle = nil end
        if state.gen ~= gen then return end
        -- alass prints errors to stdout while ffmpeg/curl print to stderr; capture both.
        local txt = res and ((res.stderr or "") .. "\n" .. (res.stdout or "")) or ""
        local detail = txt:match("^%s*(.-)%s*$")
        if detail == "" then
            detail = (res and res.error_string and res.error_string ~= "" and ("subprocess " .. res.error_string))
                or tostring(err or "command failed")
        end
        on_done(ok and res ~= nil and res.status == 0, detail)
    end)
    state.handle = h
end

-- Prefer clean embedded text sub, then synced external reference (Whisper / .synced.) before audio VAD.
local function find_ref_sub(tracks, skip_id)
    local best, best_score = nil, -1
    for _, t in ipairs(tracks or {}) do
        if t.type == "sub" and t.id ~= skip_id then
            local codec, lang = tostring(t.codec or ""):lower(), tostring(t.lang or ""):lower()
            local title, ext = tostring(t.title or ""):lower(), tostring(t["external-filename"] or ""):lower()
            local score
            if not t.external and TEXT_CODECS[codec] and type(t["ff-index"]) == "number" then
                score = 100 + ((lang == "en" or lang == "eng") and 20 or 0)
                    - ((t.forced or title:find("forced") or title:find("sign") or title:find("song")) and 25 or 0)
                    - ((title:find("sdh") or title:find("cc")) and 2 or 0)
            elseif t.external and not IMAGE_CODECS[codec] and ext ~= "" and not is_url(ext) then
                score = (ext:find("%.whisper%.") or title:find("whisper")) and 60 or (ext:find("%.synced%.") and 50 or nil)
            end
            if score and score > best_score then best, best_score = t, score end
        end
    end
    return best
end

local function dir_writable(dir)
    local p = utils.join_path(dir, ".mpv-autosubsync-" .. PID)
    local f = io.open(p, "w")
    if not f then return false end
    f:close(); os.remove(p)
    return true
end

local function output_path_for(sub, sub_path, out_ext, gen)
    if not sub.external or is_url(sub_path) or not dir_writable((utils.split_path(sub_path))) then
        local p = utils.join_path(TMP, string.format("synced_%d.%s", gen, out_ext))
        state.file_temps[#state.file_temps + 1] = p
        return p
    end
    local stem = (sub_path:match("^(.*)%.[^./\\]+$") or sub_path):gsub("%.synced$", "")
    return stem .. ".synced." .. out_ext
end

local function ffmpeg_extract_args(ffmpeg_bin, media_path, ff_index, codec_out, out_file)
    local args = { ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y", "-vn", "-an", "-dn" }
    if media_path:match("^https?://") then
        for _, v in ipairs({ "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "5" }) do args[#args + 1] = v end
    end
    for _, v in ipairs({ "-i", media_path, "-map", "0:" .. tostring(ff_index), "-c:s", codec_out, out_file }) do args[#args + 1] = v end
    return args
end

local function normalize_sub(ffmpeg_bin, src, codec_out, dst, gen, on_done)
    run_async({ ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y", "-i", src, "-c:s", codec_out, dst }, gen, function(ok)
        if ok then on_done(true, dst); return end
        -- Retry with Windows-1256 for legacy Arabic subtitles that aren't valid UTF-8.
        run_async({ ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y", "-sub_charenc", "cp1256", "-i", src, "-c:s", codec_out, dst }, gen, function(ok2, d2)
            on_done(ok2, ok2 and dst or d2)
        end)
    end)
end

local function shift_hint(before_path, after_path)
    if ext_of(before_path) ~= "srt" or ext_of(after_path) ~= "srt" then return "" end
    local function starts(p)
        local f = io.open(p, "rb")
        if not f then return nil end
        local txt, out = f:read("*a") or "", {}
        f:close()
        for h, m, s, ms in txt:gmatch("(%d+):(%d%d):(%d%d)[,.](%d+)%s*%-%->") do
            out[#out + 1] = ((tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s)) * 1000 + tonumber((ms .. "000"):sub(1, 3))) / 1000
            if #out >= 80 then break end
        end
        return out
    end
    local a, b = starts(before_path), starts(after_path)
    local n = (a and b) and math.min(#a, #b) or 0
    if n == 0 then return "" end
    local diffs = {}
    for i = 1, n do diffs[i] = b[i] - a[i] end
    table.sort(diffs)
    local med = diffs[math.ceil(n / 2)]
    return math.abs(med) < 0.05 and " (aligned)" or string.format(" (%+.2fs)", med)
end

local function find_ext_sub(want)
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "sub" and t.external and path_key(t["external-filename"]) == want then return t end
    end
end

local function load_synced(out_path, orig_sub)
    local want = path_key(out_path)
    local t = find_ext_sub(want)
    if t then
        mp.commandv("sub-reload", tostring(t.id))
        t = find_ext_sub(want) or t
        mp.set_property_number("sid", t.id)
        return
    end
    local base = tostring(orig_sub.title or ""):gsub("%s*%[synced%]%s*$", "")
    local title = base ~= "" and (base .. " [synced]") or "Synced"
    if (orig_sub.lang or "") ~= "" then mp.commandv("sub-add", out_path, "select", title, orig_sub.lang)
    else mp.commandv("sub-add", out_path, "select", title) end
end

local function prepare_input(ffmpeg_bin, media_path, sub, sub_path, out_ext, gen, on_ready)
    local e = ext_of(sub_path)
    if sub.external and not is_url(sub_path) and (e == "srt" or e == "ass" or e == "ssa") then
        on_ready(true, sub_path, false); return
    end
    local norm = utils.join_path(TMP, string.format("in_%d.%s", gen, out_ext))
    state.job_temps[#state.job_temps + 1] = norm
    local codec_out = out_ext == "ass" and "ass" or "srt"
    if not sub.external then
        if type(sub["ff-index"]) ~= "number" then on_ready(false, "Embedded subtitle has no stream index"); return end
        run_async(ffmpeg_extract_args(ffmpeg_bin, media_path, sub["ff-index"], codec_out, norm), gen, function(ok, d) on_ready(ok, ok and norm or d, true) end)
    elseif sub_path:match("^memory://") then
        local raw = utils.join_path(TMP, string.format("raw_%d.sub", gen))
        state.job_temps[#state.job_temps + 1] = raw
        local f = io.open(raw, "wb")
        if not f then on_ready(false, "Failed to buffer memory subtitle"); return end
        f:write(sub_path:sub(10)); f:close()
        normalize_sub(ffmpeg_bin, raw, codec_out, norm, gen, function(ok2, r2) on_ready(ok2, r2, true) end)
    elseif is_url(sub_path) then
        local curl_bin = find_cmd("curl")
        if not curl_bin then on_ready(false, "curl not found - install curl first"); return end
        local raw = utils.join_path(TMP, string.format("raw_%d.%s", gen, (e and #e <= 5) and e or "sub"))
        state.job_temps[#state.job_temps + 1] = raw
        mp.osd_message("AutoSubSync: downloading subtitle...", 3)
        run_async({ curl_bin, "-fsSL", "--compressed", "--connect-timeout", "10", "-m", "15", "-o", raw, sub_path }, gen, function(ok, d)
            if not ok then on_ready(false, "Download failed: " .. d); return end
            normalize_sub(ffmpeg_bin, raw, codec_out, norm, gen, function(ok2, r2) on_ready(ok2, r2, true) end)
        end)
    else
        normalize_sub(ffmpeg_bin, sub_path, codec_out, norm, gen, function(ok, r) on_ready(ok, r, true) end)
    end
end

local function sync_subtitles()
    if state.running then abort_job(false); return end
    local alass_bin = find_cmd(ALASS_BIN)
    if not alass_bin then
        local hint = IS_WIN and "put alass.exe in %APPDATA%\\mpv\\bin\\ or PATH" or "install alass into ~/.local/bin or PATH"
        mp.osd_message("AutoSubSync: alass not found - " .. hint, 5); return
    end
    local ffmpeg_bin = find_cmd("ffmpeg")
    if not ffmpeg_bin then mp.osd_message("AutoSubSync: ffmpeg not found - install ffmpeg first", 5); return end
    local media_path = norm_path(mp.get_property("path") or "")
    if media_path == "" then mp.osd_message("AutoSubSync: no active media", 2); return end
    local sub = mp.get_property_native("current-tracks/sub")
    if not sub then mp.osd_message("AutoSubSync: no active subtitle track", 2.5); return end
    if IMAGE_CODECS[tostring(sub.codec or ""):lower()] then
        mp.osd_message("AutoSubSync: image subtitles (PGS/DVD) cannot be synced", 3.5); return
    end
    local sub_path = sub.external and norm_path(sub["external-filename"] or "") or ""
    if sub.external and sub_path == "" then mp.osd_message("AutoSubSync: active subtitle has no file path", 3); return end

    local is_remote = is_url(media_path)
    local ref_sub = find_ref_sub(mp.get_property_native("track-list"), sub.id)
    if is_remote and not ref_sub then
        mp.osd_message("AutoSubSync: remote streams need an embedded or Whisper reference sub", 3.5); return
    end
    if not ensure_tmp() then mp.osd_message("AutoSubSync: failed to create temp directory", 3); return end

    state.gen, state.running, state.job_temps = state.gen + 1, true, {}
    local gen = state.gen
    local out_ext = is_ass(sub, sub_path) and "ass" or "srt"
    local out_path = output_path_for(sub, sub_path, out_ext, gen)
    -- Write to same-filesystem .tmp first so cancelling never leaves a corrupt .synced.srt.
    local tmp_out = out_path .. "." .. PID .. ".tmp." .. out_ext
    state.job_temps[#state.job_temps + 1] = tmp_out

    local function fail(stage, detail)
        clear_job_temps()
        state.running = false
        msg.warn("AutoSubSync (" .. stage .. "): " .. tostring(detail))
        mp.osd_message("AutoSubSync failed: " .. tostring(detail):sub(1, 80), 4)
    end

    local function run_alass(ref_path, in_sub, mode, encoding, normalized)
        mp.osd_message("AutoSubSync: aligning via " .. mode .. "...", 4)
        local args = { alass_bin }
        if encoding then args[#args + 1], args[#args + 2] = "--encoding-inc", encoding end
        args[#args + 1], args[#args + 2], args[#args + 3] = ref_path, in_sub, tmp_out
        run_async(args, gen, function(ok, detail)
            if not ok then
                local low = tostring(detail):lower()
                if not encoding and (low:find("encoding") or low:find("utf%-8") or low:find("invalid")) then
                    run_alass(ref_path, in_sub, mode, "windows-1256", normalized); return
                end
                if not normalized then
                    local clean_in = utils.join_path(TMP, string.format("clean_%d.%s", gen, out_ext))
                    state.job_temps[#state.job_temps + 1] = clean_in
                    normalize_sub(ffmpeg_bin, in_sub, out_ext == "ass" and "ass" or "srt", clean_in, gen, function(ok_n, res_n)
                        if ok_n then run_alass(ref_path, res_n, mode, nil, true) else fail("alass", detail) end
                    end)
                    return
                end
                fail("alass", detail); return
            end
            local hint = shift_hint(in_sub, tmp_out)
            if not os.rename(tmp_out, out_path) then
                if IS_WIN then os.remove(out_path) end
                if not os.rename(tmp_out, out_path) then fail("save", "failed to move synced subtitle"); return end
            end
            state.last_sync = { prev_sid = sub.id, prev_delay = mp.get_property_number("sub-delay") or 0 }
            clear_job_temps()
            state.running = false
            mp.set_property_number("sub-delay", 0)
            load_synced(out_path, sub)
            msg.info("AutoSubSync synced (" .. mode .. hint .. ") -> " .. out_path)
            mp.osd_message("AutoSubSync: synced via " .. mode .. hint, 3.5)
        end)
    end

    prepare_input(ffmpeg_bin, media_path, sub, sub_path, out_ext, gen, function(ok, in_sub, normalized)
        if not ok then fail("input", in_sub); return end
        if ref_sub and not ref_sub.external then
            local ref_srt = utils.join_path(TMP, string.format("ref_%d.srt", gen))
            state.job_temps[#state.job_temps + 1] = ref_srt
            mp.osd_message("AutoSubSync: extracting reference subtitle (Alt+k to cancel)...", 4)
            run_async(ffmpeg_extract_args(ffmpeg_bin, media_path, ref_sub["ff-index"], "srt", ref_srt), gen, function(ok_r, d)
                if ok_r then run_alass(ref_srt, in_sub, "embedded sub", nil, normalized)
                elseif not is_remote then os.remove(ref_srt); run_alass(media_path, in_sub, "audio", nil, normalized)
                else fail("extract", d) end
            end)
        elseif ref_sub then
            run_alass(norm_path(ref_sub["external-filename"]), in_sub, "reference sub", nil, normalized)
        else
            run_alass(media_path, in_sub, "audio", nil, normalized)
        end
    end)
end

local function undo_sync()
    if not state.last_sync then mp.osd_message("AutoSubSync: nothing to undo", 2); return end
    local prev = state.last_sync
    state.last_sync = nil
    mp.set_property_number("sid", prev.prev_sid)
    mp.set_property_number("sub-delay", prev.prev_delay)
    mp.osd_message("AutoSubSync: restored original subtitle", 2.5)
end

mp.add_key_binding(nil, "sync", sync_subtitles)
mp.add_key_binding(nil, "undo", undo_sync)
mp.register_event("end-file", function() abort_job(true); rm_all(state.file_temps); state.file_temps, state.last_sync = {}, nil end)
mp.register_event("shutdown", function()
    abort_job(true)
    if state.tmp_ok then
        local args = IS_WIN and { "cmd", "/C", "rd", "/S", "/Q", win_path(TMP) } or { "rm", "-rf", TMP }
        mp.command_native({ name = "subprocess", args = args, playback_only = false })
        state.tmp_ok = false
    end
end)
