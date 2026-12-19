-- subtitle_ai - speech to subtitles (Groq/local Whisper) & Arabic/English translation (Groq/Google).
-- Keys: Alt+a menu · Alt+w transcript · Alt+e English · Ctrl+t translate · Ctrl+Alt+t fresh · Alt+W stop

local mp, utils, options = require "mp", require "mp.utils", require "mp.options"
local env, async, srt, bidi = require "env", require "async", require "srt", require "bidi"
local groq, google, translate, whisper = require "groq", require "google", require "translate", require "whisper"

local opts = {
    provider = "auto", api_key = "", model = "", key_expires = "",
    engine = "auto", api_chunk_seconds = 300,
    whisper_bin = "", whisper_model = "", transcript_bidi = true, language = "auto",
    whisper_prompt = "", whisper_prompt_ar = "",
    threads = 0, use_gpu = true, first_chunk_seconds = 30, chunk_seconds = 120,
    max_line_length = 48, auto_translate_to = "", show_original = true, translate_primary = false,
    target_lang = "ar", secondary_lang = "en",
    save_to = "video", url_save_dir = "~/Downloads", ytdl_path = "yt-dlp",
    google_endpoint = "https://translate.googleapis.com/translate_a/single", google_clients = "dict-chrome-ex,at,gtx",
    translate_engine = "auto", translate_context = "", keep_terms = "off",
}
options.read_options(opts, "subtitle_ai")
env.resolve_provider(opts)

env.opts = opts
groq.base, groq.chat_url, groq.api_key, groq.chat_model, groq.translate_context, groq.tmp_dir =
    opts.audio_url, opts.chat_url, opts.api_key, opts.model, opts.translate_context, env.tmp_dir
groq.log_fn, groq.status_fn = env.log, env.status
google.endpoint, google.tmp_dir, google.log_fn, google.clients = opts.google_endpoint, env.tmp_dir, env.log, {}
for c in opts.google_clients:gmatch("[^,%s]+") do google.clients[#google.clients + 1] = c end
translate.engine, translate.keep_terms, translate.log_fn = opts.translate_engine, opts.keep_terms, env.log

local PICTURE_SUBS = { hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true, xsub = true }
local key_warned = false

local function days_until(date)
    local y, m, d = date:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    local t = y and os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 })
    return t and math.floor((t - os.time()) / 86400) or nil
end

local function check_key_expiry()
    if key_warned or opts.api_key == "" or opts.key_expires == "" then return end
    local days = days_until(opts.key_expires)
    if not days or days > 7 then return end
    key_warned = true
    local text = days < 0 and ("API key expired " .. (-days) .. " day(s) ago.")
        or (days == 0 and "API key expires today." or ("API key expires in " .. days .. " day(s)."))
    mp.osd_message(text .. "\nUpdate api_key in script-opts/subtitle_ai.conf", 8)
end

async.set_finish_handler(function(_, err, silent)
    env.status(nil)
    if err == "cancelled" then
        if not silent then mp.osd_message("Stopped (progress saved - press again to resume)", 3) end
    elseif err then
        mp.osd_message("⚠  " .. err, 8)
    end
end)

local function is_generated_translation(t)
    return ((t["external-filename"] or ""):lower():match("%.translated%.[%a%-]+%.srt$")) ~= nil
end

local function source_track(t)
    if not is_generated_translation(t) then return t end
    local sec = mp.get_property_number("secondary-sid")
    local st = sec and env.track_by_id(sec)
    if st and not is_generated_translation(st) then return st end
    local skip_lang = (opts.target_lang ~= "" and opts.target_lang or "ar"):lower()
    local fallback = nil
    for _, s in ipairs(env.sub_tracks()) do
        if not is_generated_translation(s) then
            if not (s.lang or ""):lower():match("^" .. skip_lang) then return s end
            fallback = fallback or s
        end
    end
    return fallback
end

local function track_to_srt(t)
    if PICTURE_SUBS[t.codec] then
        error("This subtitle is a picture (PGS/DVD), it can't be translated. Pick a text subtitle or use Alt+w", 0)
    end
    local src, map, temp_sub
    if t.external then
        local f = t["external-filename"] or ""
        if f:match("^memory://") then
            src = utils.join_path(env.tmp_dir, "sub_in.txt"); temp_sub = src
            env.write_file(src, f:sub(10))
        elseif f:match("^https?://") then
            local ext = f:lower():gsub("[?#].*$", ""):match("%.([a-z0-9]+)$")
            src = utils.join_path(env.tmp_dir, "sub_in." .. ((ext and #ext <= 5) and ext or "sub")); temp_sub = src
            local ok, res = async.run({ "curl", "-fsSL", "--compressed", "--connect-timeout", "10", "-m", "60", "-o", src, f })
            if not ok then
                os.remove(src)
                if (res.stderr or ""):find("429", 1, true) and f:find("youtube.com/api/timedtext", 1, true) then
                    error("YouTube rate-limited subtitles (HTTP 429) - press Alt+w to transcribe audio directly", 0)
                end
                error("Couldn't download the subtitle: " .. async.curl_err(res), 0)
            end
        else
            src = env.normalize(f)
            if src:lower():match("%.srt$") then
                local raw = env.read_file(src)
                if raw and raw ~= "" and srt.is_valid_utf8(raw) and raw:find("%d+:%d%d:%d%d[,.]%d+%s*%-%->") then return raw end
            end
        end
        map = "0:s:0"
    else
        src, map = env.media_path(), "0:" .. tostring(t["ff-index"])
    end

    local ffmpeg_bin = env.find_cmd("ffmpeg")
    if not ffmpeg_bin then error("ffmpeg not found - install ffmpeg to read embedded or non-UTF8 subtitles", 0) end

    return async.with_cleanup(function() if temp_sub then os.remove(temp_sub) end end, function()
        local function run_ff(charenc)
            local args = { ffmpeg_bin, "-nostdin", "-loglevel", "error", "-vn", "-an", "-dn" }
            if src:match("^https?://") then
                for _, v in ipairs({ "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "5" }) do args[#args + 1] = v end
            end
            if charenc then args[#args + 1], args[#args + 2] = "-sub_charenc", charenc end
            for _, v in ipairs({ "-i", src, "-map", map, "-f", "srt", "-" }) do args[#args + 1] = v end
            return async.run(args)
        end
        local ok, res = run_ff(nil)
        if (not ok or res.stdout == "") and t.external then ok, res = run_ff("cp1256") end
        if not ok or res.stdout == "" then error("Couldn't read this subtitle track: " .. res.stderr:sub(1, 200), 0) end
        return res.stdout
    end)
end

local function track_matches_lang(t, code, cues)
    local lg = (t.lang or ""):lower()
    if lg:match("^" .. code) then return true end
    if lg ~= "" and lg ~= "und" then return false end
    if code ~= "ar" then return false end
    if cues then
        local hits, checked = 0, math.min(#cues, 12)
        for i = 1, checked do if bidi.has_arabic(cues[i].text) then hits = hits + 1 end end
        return checked > 0 and hits * 2 >= checked
    end
    local f = t.external and env.normalize(t["external-filename"] or "") or ""
    if f ~= "" and not env.is_url(f) then
        local fh = io.open(f, "rb")
        if fh then local head = fh:read(4096) or ""; fh:close(); return bidi.has_arabic(head) end
    end
    return false
end

local function translate_action(target, force)
    if async.busy() then mp.osd_message("Busy: " .. async.name() .. "  (Alt+W to stop)", 2); return end
    if not env.find_cmd("curl") then mp.osd_message("curl not found in PATH - install curl first", 5); return end
    local sid = mp.get_property_number("sid")
    local t = sid and env.track_by_id(sid)
    if not t then mp.osd_message("No subtitle is on.\nChoose one (Y) or make one from the audio (Alt+w)", 4); return end
    if force then
        t = source_track(t)
        if not t then mp.osd_message("Can't find the original subtitle.\nChoose it with Y, then press Ctrl+Alt+t again.", 4); return end
    end
    local primary_lang = (opts.target_lang ~= "" and opts.target_lang or "ar"):lower()
    local alt_lang = (opts.secondary_lang ~= "" and opts.secondary_lang or "en"):lower()
    local auto_target = (target == "auto")
    if auto_target then target = track_matches_lang(t, primary_lang) and alt_lang or primary_lang end
    if force and not auto_target and (t.lang or ""):lower():match("^" .. target) then
        mp.osd_message("This subtitle is already " .. env.lang_name(target) .. ".", 3); return
    end

    local start_ms = (mp.get_property_number("time-pos") or 0) * 1000
    async.start("translating", function()
        env.mkdir(env.cache_dir); env.mkdir(env.tmp_dir, "700")
        local cues = nil
        if auto_target and not t.external and ((t.lang or "") == "" or (t.lang or ""):lower() == "und") then
            env.status("Reading subtitle track...")
            cues = srt.parse(track_to_srt(t))
            if #cues == 0 then error("This subtitle track is empty", 0) end
            target = track_matches_lang(t, primary_lang, cues) and alt_lang or primary_lang
        end

        local title = env.lang_name(target) .. " (" .. env.translate_engine_name() .. ")"
        local base = env.cache_base("sub" .. tostring(t.id) .. (t["external-filename"] or "") .. target)
        local marker, out = base .. ".done", env.sub_path("translated", target, base)
        local sig = table.concat({ "v5", tostring(translate.keep_terms), tostring(opts.translate_context), tostring(opts.google_clients), tostring(opts.translate_engine):lower(), tostring(opts.model) }, "|")
        local note = opts.translate_primary and "" or "  (2nd line)"

        if env.exists(marker) and not force and env.exists(out) then
            local old_style = (env.read_file(marker) or ""):sub(1, #sig) ~= sig
            env.place_translation(out, title, target, t, false)
            mp.osd_message("Translation loaded (" .. env.lang_name(target) .. ")" .. note .. env.where(out) ..
                (old_style and "\nOlder settings: Ctrl+Alt+t translates it again" or ""), old_style and 6 or 3)
            return
        end

        env.status("Translating to " .. env.lang_name(target) .. (force and " (fresh, ignoring saved copy)" or "") .. "...")
        if not cues then
            cues = srt.parse(track_to_srt(t))
            if #cues == 0 then error("This subtitle track is empty", 0) end
        end
        cues = srt.de_roll(cues)

        local existing = nil
        if not force and env.exists(out) then
            local prev = srt.parse(env.read_file(out) or "")
            if #prev > 0 then existing = prev; env.status("Resuming translation (" .. #prev .. "/" .. #cues .. " already saved)...") end
        end

        local shown = false
        if force then os.remove(marker) end
        local result, terr = translate.translate_cues(cues, target, function(done, total, partial)
            env.write_file(out, srt.format(partial))
            env.place_translation(out, title, target, t, true, shown)
            shown = true
            env.status("Translating to " .. env.lang_name(target) .. "  " .. math.floor(done * 100 / total) .. "%")
        end, start_ms, existing)
        if not result then error(env.translate_error(terr), 0) end
        env.write_file(out, srt.format(result))
        if not shown then env.place_translation(out, title, target, t, true, false) end
        env.write_file(marker, sig .. "\n" .. out)
        env.status(nil)

        local prov = env.provider_name(opts.chat_url)
        local label = translate.engine_used == "resumed" and "resumed"
            or (translate.engine_used == "groq" and (prov .. " " .. env.short_model(opts.model))
            or ((translate.fallback_reason and (opts.translate_engine or ""):lower() ~= "google") and "Google fallback" or "Google"))
        mp.osd_message("✓  Translated to " .. env.lang_name(target) .. "  (" .. label .. ")" .. note .. env.where(out), 4)
    end)
end

local function info_action()
    local mode, te = (opts.engine or "auto"):lower(), (opts.translate_engine or "auto"):lower()
    local prov = env.provider_name(opts.chat_url)
    local on_api = (mode == "groq" or mode == "api") or (mode == "auto" and opts.api_key ~= "")
    local force_llm = (te == "groq" or te == "ai" or te == "llm")
    local has_llm = opts.api_key ~= "" and opts.model ~= ""
    local tinfo = te == "google" and "Google Translate"
        or (force_llm and (prov .. " " .. env.short_model(opts.model))
        or (has_llm and (prov .. " " .. env.short_model(opts.model) .. " -> Google fallback") or "Google Translate (no API key)"))
    local en_model = opts.whisper_api_model == "whisper-large-v3-turbo" and "whisper-large-v3" or opts.whisper_api_model
    local bin, model = whisper.find_bin(opts), whisper.find_model(opts)
    local lines = {
        "AI menu (Alt+a)  ·  Auto-sync (Alt+k)  ·  Stop (Alt+W)",
        "Speech (Alt+w): " .. (on_api and (prov .. " " .. opts.whisper_api_model) or ("local whisper.cpp" .. (mode == "auto" and " (no API key)" or ""))),
        "English (Alt+e): " .. (on_api and (prov .. " " .. en_model) or "local whisper.cpp (-tr)"),
        "Text translation (Ctrl+t): " .. tinfo,
        "Languages: " .. env.lang_name(opts.target_lang) .. " <-> " .. env.lang_name(opts.secondary_lang) .. "  ·  keep_terms=" .. (opts.keep_terms ~= "" and opts.keep_terms or "off"),
        "Local Whisper: " .. (bin and model and ("ready · " .. env.short_model(model)) or "no model installed"),
    }
    if opts.key_expires ~= "" then
        local d = days_until(opts.key_expires)
        lines[#lines + 1] = prov .. " key expires: " .. opts.key_expires .. (d and ("  (" .. (d >= 0 and (d .. " days left") or ((-d) .. " days ago")) .. ")") or "")
    end
    mp.osd_message(table.concat(lines, "\n"), 12)
end

local function load_saved()
    if opts.save_to == "cache" or opts.save_to == "" then return end
    local dirs = {}
    if not env.is_url() then
        local vd = (utils.split_path(env.media_path()))
        if vd ~= "" then dirs[#dirs + 1] = vd end
    end
    if opts.save_to ~= "video" then dirs[#dirs + 1] = mp.command_native({ "expand-path", opts.save_to }) end
    dirs[#dirs + 1] = env.url_dir()

    local prefix, found, seen = env.media_name() .. ".", {}, {}
    for _, dir in ipairs(dirs) do
        for _, f in ipairs(utils.readdir(dir, "files") or {}) do
            if f:sub(1, #prefix) == prefix then
                local kind, lang = f:sub(#prefix + 1):match("^(%a+)%.([%a%-]+)%.srt$")
                local full = utils.join_path(dir, f)
                local key = env.path_key(full)
                if (kind == "whisper" or kind == "translated") and not seen[key] then
                    seen[key], found[#found + 1] = true, { file = full, kind = kind, lang = lang }
                end
            end
        end
        if #found > 0 then break end
    end
    if #found == 0 then return end

    local no_sub, pick_file, orig_file = mp.get_property_number("sid") == nil, nil, nil
    for _, s in ipairs(found) do
        local title = s.kind == "whisper" and ("Whisper (" .. env.lang_name(s.lang) .. ")") or (env.lang_name(s.lang) .. " (" .. env.translate_engine_name() .. ")")
        if not env.track_by_file(s.file) then mp.commandv("sub-add", s.file, "cached", title, s.lang) end
        if s.kind == "translated" and s.lang == opts.auto_translate_to then pick_file = pick_file or s.file end
        if s.kind == "whisper" then orig_file = orig_file or s.file end
    end
    if no_sub and (orig_file or pick_file) then
        local fid = env.file_id
        mp.add_timeout(0.2, function()
            if env.file_id ~= fid or mp.get_property_number("sid") ~= nil then return end
            local main_t = (orig_file and env.track_by_file(orig_file)) or (pick_file and env.track_by_file(pick_file))
            if not main_t then return end
            mp.set_property_number("sid", main_t.id)
            if pick_file and orig_file then
                local trk = env.track_by_file(pick_file)
                if trk then env.set_secondary(trk.id) end
            end
        end)
    end
end

local function open_menu()
    local p_name = env.lang_name(opts.target_lang ~= "" and opts.target_lang or "ar")
    local s_name = env.lang_name(opts.secondary_lang ~= "" and opts.secondary_lang or "en")
    mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json({
        type = "subtitle_ai_menu", title = "AI Subtitles & Sync",
        items = {
            { title = "Transcribe audio (Whisper)", hint = "Alt+w", icon = "record_voice_over", value = "script-binding subtitle_ai/whisper" },
            { title = "Transcribe audio (Local Whisper)", icon = "computer", value = "script-binding subtitle_ai/whisper-local" },
            { title = "Transcribe to English", hint = "Alt+e", icon = "record_voice_over", value = "script-binding subtitle_ai/whisper-en" },
            { title = "Translate (" .. p_name .. " <-> " .. s_name .. ")", hint = "Ctrl+t", icon = "translate", value = "script-binding subtitle_ai/translate", separator = true },
            { title = "Translate to " .. p_name, icon = "translate", value = "script-binding subtitle_ai/translate-ar" },
            { title = "Translate to " .. s_name, hint = "Ctrl+Shift+t", icon = "translate", value = "script-binding subtitle_ai/translate-en" },
            { title = "Translate fresh (ignore cache)", hint = "Ctrl+Alt+t", icon = "refresh", value = "script-binding subtitle_ai/translate-fresh" },
            { title = "Auto-sync subtitle (alass)", hint = "Alt+k", icon = "sync", value = "script-binding autosubsync/sync", separator = true },
            { title = "Undo last auto-sync", icon = "undo", value = "script-binding autosubsync/undo" },
            { title = "Model & engine info", hint = "Ctrl+Alt+i", icon = "info", value = "script-binding subtitle_ai/info" },
            { title = "Stop active job", hint = "Alt+W", icon = "stop_circle", value = "script-binding subtitle_ai/stop" },
        },
    }))
end

local function start_whisper(english_only, force_local)
    if async.busy() then mp.osd_message("Busy: " .. async.name() .. "  (Alt+W to stop)", 2); return end
    whisper.run(english_only, force_local)
end

mp.add_key_binding(nil, "menu", open_menu)
mp.add_key_binding(nil, "translate", function() translate_action("auto") end)
mp.add_key_binding(nil, "translate-ar", function() translate_action(opts.target_lang ~= "" and opts.target_lang or "ar") end)
mp.add_key_binding(nil, "translate-en", function() translate_action(opts.secondary_lang ~= "" and opts.secondary_lang or "en") end)
mp.add_key_binding(nil, "translate-fresh", function() translate_action("auto", true) end)
mp.add_key_binding(nil, "info", info_action)
mp.add_key_binding(nil, "whisper", function() start_whisper(false) end)
mp.add_key_binding(nil, "whisper-local", function() start_whisper(false, true) end)
mp.add_key_binding(nil, "whisper-en", function() start_whisper(true) end)
mp.add_key_binding(nil, "stop", function() if not async.cancel(false) then mp.osd_message("Nothing to stop", 1.5) end end)

mp.register_event("file-loaded", function() env.file_id = env.file_id + 1; check_key_expiry(); load_saved() end)
mp.register_event("end-file", function() env.file_id = env.file_id + 1; async.cancel(true) end)
mp.register_event("shutdown", function()
    env.file_id = env.file_id + 1; async.cancel(true)
    env.rmdir(env.tmp_dir)
end)
