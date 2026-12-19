-- whisper.lua - audio-to-subtitles pipeline (Groq Whisper + local whisper.cpp fallback)
-- with playback-position chunking, fast non-HLS direct stream seeking, and resume support.

local mp, msg, utils = require "mp", require "mp.msg", require "mp.utils"
local env, async, srt, bidi = require "env", require "async", require "srt", require "bidi"
local groq, translate = require "groq", require "translate"

local M = {}
local function expand(p) return mp.command_native({ "expand-path", p }) end

local BIN_DIRS = env.is_win
    and { expand("~~/bin"), utils.join_path(os.getenv("LOCALAPPDATA") or "", "whisper") }
    or { expand("~/.local/bin"), "/usr/local/bin", "/usr/bin", "/usr/sbin" }
local YTDL_HOSTS = { "youtube%.com", "youtu%.be", "vimeo%.com", "twitch%.tv", "dailymotion%.com", "tiktok%.com", "twitter%.com", "x%.com" }
-- Whisper downsamples to 16 kHz mono anyway: prefer low-bitrate non-HLS original audio for fast HTTP range seeking.
local AUDIO_FORMAT = table.concat({
    "worstaudio[protocol!^=m3u8][format_note!*=dubbed][abr>=32]",
    "bestaudio[protocol!^=m3u8][format_note!*=dubbed]",
    "worstaudio[protocol!^=m3u8][abr>=32]", "bestaudio[protocol!^=m3u8]",
    "worstaudio[abr>=32]", "bestaudio", "best",
}, "/")

function M.find_bin(opts)
    if opts.whisper_bin ~= "" then return expand(opts.whisper_bin) end
    local names = env.is_win and { "whisper-cli.exe", "whisper-cpp.exe", "whisper.cpp.exe" } or { "whisper-cli", "whisper-cpp", "whisper.cpp" }
    for _, b in ipairs(names) do
        for _, dir in ipairs(BIN_DIRS) do
            if dir ~= "" then
                local p = utils.join_path(dir, b)
                if env.exists(p) then return p end
            end
        end
        if env.find_cmd(b) then return env.find_cmd(b) end
    end
end

function M.find_model(opts)
    if opts.whisper_model ~= "" then
        local p = expand(opts.whisper_model)
        return env.exists(p) and p or nil
    end
    local dir = expand("~~/models/whisper")
    local files = utils.readdir(dir, "files") or {}
    table.sort(files, function(a, b)
        local ta, tb = a:find("turbo") ~= nil, b:find("turbo") ~= nil
        return ta ~= tb and ta or (a < b)
    end)
    for _, f in ipairs(files) do
        if f:match("^ggml%-.*%.bin$") then return utils.join_path(dir, f) end
    end
end

local thread_count = nil
local function threads(opts)
    if opts.threads > 0 then return opts.threads end
    if not thread_count then
        local n = tonumber(os.getenv("NUMBER_OF_PROCESSORS"))
        if not n and not env.is_win then
            local r = mp.command_native({ name = "subprocess", args = { "nproc" }, capture_stdout = true, playback_only = false })
            n = tonumber((r and r.stdout or ""):match("%d+"))
        end
        thread_count = math.max(2, math.min((n or 4) - 2, 16))
    end
    return thread_count
end

-- Plan chunks from current playback position to EOF, then wrap around from 0.
local function plan_chunks(duration, pos, first_sec, chunk_sec)
    local chunks, start = {}, math.max(0, math.floor(pos) - 2)
    if start >= duration - 5 then start = 0 end
    local t, size = start, first_sec
    while t < duration do
        chunks[#chunks + 1] = { from = t, len = math.min(size, duration - t) }
        t, size = t + size, chunk_sec
    end
    t = 0
    while t < start do
        chunks[#chunks + 1] = { from = t, len = math.min(chunk_sec, start - t) }
        t = t + chunk_sec
    end
    return chunks
end

local function split_remaining(chunks, from_idx, step_sec)
    local out = {}
    for k = from_idx, #chunks do
        local pos, left = chunks[k].from, chunks[k].len
        while left > 0 do
            local step = math.min(step_sec, left)
            out[#out + 1], pos, left = { from = pos, len = step }, pos + step, left - step
        end
    end
    return out
end

-- Merge contiguous/overlapping ranges so resume still matches after changing chunk size or engine.
local function filter_covered(chunks, ranges)
    local sorted = {}
    for i, r in ipairs(ranges) do sorted[i] = { from = r.from, stop = r.stop } end
    table.sort(sorted, function(a, b) return a.from < b.from end)
    local merged = {}
    for _, r in ipairs(sorted) do
        local last = merged[#merged]
        if last and r.from <= last.stop + 0.5 then
            if r.stop > last.stop then last.stop = r.stop end
        else
            merged[#merged + 1] = r
        end
    end
    local remaining, done_sec = {}, 0
    for _, ch in ipairs(chunks) do
        local covered, a, b = false, ch.from, ch.from + ch.len
        for _, r in ipairs(merged) do
            if r.from <= a + 0.5 and r.stop >= b - 0.5 then covered = true; break end
        end
        if covered then done_sec = done_sec + ch.len else remaining[#remaining + 1] = ch end
    end
    return remaining, done_sec
end

local function read_part(path)
    local raw = env.read_file(path)
    if not raw then return nil end
    local lines, ranges = {}, {}
    for l in (raw .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = l end
    for i = 4, #lines do
        local f, s = lines[i]:match("^([%d%.]+):([%d%.]+)$")
        if f and s then ranges[#ranges + 1] = { from = tonumber(f), stop = tonumber(s) } end
    end
    return { lang = lines[1] ~= "" and lines[1] or nil, out = lines[2] ~= "" and lines[2] or nil, trf = lines[3] ~= "" and lines[3] or nil, ranges = ranges }
end

local function write_part(path, lang, out, trf, ranges)
    local lines = { lang or "", out or "", trf or "" }
    for _, r in ipairs(ranges) do lines[#lines + 1] = string.format("%.3f:%.3f", r.from, r.stop) end
    env.write_file(path, table.concat(lines, "\n") .. "\n")
end

local function needs_ytdl(path)
    if path:match("^ytdl://") then return true end
    local host = path:lower():match("^https?://([^/]+)")
    if not host then return false end
    for _, pat in ipairs(YTDL_HOSTS) do if host:find(pat) then return true end end
    return false
end

local function ytdl_base_args(ytdl_bin)
    -- --no-exec keeps global yt-dlp.conf post-hooks (e.g. fix-srt-overlaps.py) from polluting stdout.
    return { ytdl_bin, "-f", AUDIO_FORMAT, "--no-playlist", "--no-exec", "--no-write-subs", "--no-write-auto-subs" }
end

local function download_audio_ytdl(url, ytdl_bin)
    env.status("Downloading the audio...")
    local args = ytdl_base_args(ytdl_bin)
    for _, v in ipairs({ "--no-simulate", "--no-progress", "--print", "after_move:filepath", "-o", utils.join_path(env.tmp_dir, "audio.%(ext)s"), url }) do
        args[#args + 1] = v
    end
    local ok, res = async.run(args)
    local file = nil
    for line in (res.stdout or ""):gmatch("[^\r\n]+") do
        local cand = srt.trim(line)
        if cand ~= "" and env.exists(cand) then file = cand end
    end
    if not file then
        for _, f in ipairs(utils.readdir(env.tmp_dir, "files") or {}) do
            if f:match("^audio%.") then
                local cand = utils.join_path(env.tmp_dir, f)
                if env.exists(cand) then file = cand; break end
            end
        end
    end
    if not ok or not file then
        local detail = srt.trim(res.stderr ~= "" and res.stderr or (res.stdout ~= "" and res.stdout or (res.error_string or "unknown error")))
        error("Couldn't download the audio with yt-dlp: " .. detail:sub(-200), 0)
    end
    return file
end

local function get_audio_source()
    local path = mp.get_property("path") or ""
    if not needs_ytdl(path) then return env.media_path(), nil, nil end
    local ytdl_bin = env.find_cmd(env.opts.ytdl_path)
    if not ytdl_bin then error("yt-dlp not found - install yt-dlp to transcribe web videos", 0) end
    local url = path:match("^ytdl://(.+)") or path
    env.status("Resolving direct audio stream...")
    local args = ytdl_base_args(ytdl_bin)
    args[#args + 1], args[#args + 2], args[#args + 3] = "--print", "%(url)s", url
    local ok, res = async.run(args)
    if ok then
        for line in (res.stdout or ""):gmatch("[^\r\n]+") do
            local direct = srt.trim(line)
            local low = direct:lower()
            if direct:match("^https?://") and not low:find("%.m3u8") and not low:find("/hls_playlist/", 1, true) then
                return direct, url, ytdl_bin
            end
        end
    end
    return download_audio_ytdl(url, ytdl_bin), nil, nil
end

local function extract_chunk(ffmpeg_bin, src, ch, fmt, dest, allow_fail)
    local args = { ffmpeg_bin, "-nostdin", "-loglevel", "error", "-y" }
    if src:match("^https?://") then
        for _, v in ipairs({ "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "5" }) do args[#args + 1] = v end
    end
    for _, v in ipairs({ "-ss", tostring(ch.from), "-t", tostring(ch.len), "-i", src, "-vn", "-ac", "1", "-ar", "16000" }) do args[#args + 1] = v end
    if fmt == "ogg" then
        for _, v in ipairs({ "-c:a", "libopus", "-b:a", "32k", dest }) do args[#args + 1] = v end
    elseif fmt == "flac" then
        for _, v in ipairs({ "-sample_fmt", "s16", "-c:a", "flac", "-compression_level", "5", dest }) do args[#args + 1] = v end
    else
        for _, v in ipairs({ "-c:a", "pcm_s16le", dest }) do args[#args + 1] = v end
    end
    local ok, res = async.run(args)
    if not ok then
        if allow_fail then return false end
        error("ffmpeg couldn't read the audio: " .. res.stderr:sub(1, 200), 0)
    end
    return true
end

local function run_local_whisper(bin, model, wav, wbase, spoken, english_only, prompt)
    os.remove(wbase .. ".srt")
    local args = env.is_win and {} or { "nice", "-n", "10" }
    for _, v in ipairs({
        bin, "-m", model, "-f", wav, "-osrt", "-of", wbase,
        "-l", spoken or "auto", "-t", tostring(threads(env.opts)),
        -- Greedy decoding cuts local iGPU/CPU decoder latency significantly with minimal quality impact.
        "-bs", "1", "-bo", "1",
        "-ml", tostring(env.opts.max_line_length), "-sow", "-sns",
    }) do args[#args + 1] = v end
    if prompt ~= "" then args[#args + 1], args[#args + 2] = "--prompt", prompt end
    if english_only then args[#args + 1] = "-tr" end
    if not env.opts.use_gpu then args[#args + 1] = "-ng" end
    local ok, res = async.run(args)
    local text = env.read_file(wbase .. ".srt")
    if not ok and not text then error("Whisper failed: " .. res.stderr:sub(-250), 0) end
    local c, p = res.stderr:match("auto%-detected language: (%a+) %(p = ([%d%.]+)%)")
    return srt.parse(text or ""), (c and (tonumber(p) or 0) >= 0.5) and c or nil
end

function M.run(english_only, force_local)
    local ffmpeg_bin = env.find_cmd("ffmpeg")
    if not ffmpeg_bin then mp.osd_message("ffmpeg not found - install ffmpeg first", 5); return end
    local opts = env.opts
    local key = opts.api_key:gsub("%s", "")
    local api_name = env.provider_name(opts.audio_url)
    local want_api = (not force_local) and (opts.engine == "groq" or opts.engine == "api")
    local use_groq = (not force_local) and (want_api or (opts.engine == "auto" and key ~= ""))
    if use_groq and key == "" then
        mp.osd_message("Whisper needs an API key.\nAdd api_key= in script-opts/subtitle_ai.conf", 6); return
    end
    if use_groq and not env.find_cmd("curl") then mp.osd_message("curl not found in PATH - install curl first", 5); return end
    local bin = (not want_api) and M.find_bin(opts) or nil
    local model = bin and M.find_model(opts) or nil
    local can_local = bin ~= nil and model ~= nil
    if not use_groq and not bin then
        local hint = env.is_win
            and "Put whisper-cli.exe in %APPDATA%\\mpv\\bin\\ (or PATH), or set api_key= in script-opts\\subtitle_ai.conf"
            or "Install whisper.cpp, or set api_key= in script-opts/subtitle_ai.conf"
        mp.osd_message("Whisper is not installed.\n" .. hint, 6); return
    end
    if not use_groq and not model then
        local mdir = env.is_win and "%APPDATA%\\mpv\\models\\whisper\\" or "~/.config/mpv/models/whisper/"
        mp.osd_message("No Whisper model found.\nPut a ggml-*.bin model in " .. mdir, 6); return
    end
    local duration = mp.get_property_number("duration")
    if not duration or duration <= 0 then mp.osd_message("Can't make subtitles for live streams", 3); return end

    async.start("making subtitles", function()
        env.mkdir(env.cache_dir); env.mkdir(env.tmp_dir, "700")
        local base = env.cache_base(english_only and "whisper-en" or "whisper")
        local marker, part_path = base .. ".done", base .. ".part"
        local tr_target = (not english_only) and opts.auto_translate_to or ""

        local saved = env.read_file(marker)
        if saved then
            local lang, wpath, tpath = saved:match("^([^\n]*)\n?([^\n]*)\n?([^\n]*)")
            lang = (lang ~= "" and lang) or "und"
            if wpath ~= "" and env.exists(wpath) then
                local id = env.show_file(wpath, "Whisper (" .. env.lang_name(lang) .. ")", lang, true)
                if tr_target ~= "" and tpath and tpath ~= "" and env.exists(tpath) then
                    env.place_translation(tpath, env.lang_name(tr_target) .. " (" .. env.translate_engine_name() .. ")", tr_target, { id = id }, false)
                end
                mp.osd_message("Saved subtitles loaded" .. env.where(wpath), 3)
                return
            end
        end

        local wav, ogg, flac, wbase =
            utils.join_path(env.tmp_dir, "chunk.wav"), utils.join_path(env.tmp_dir, "chunk.ogg"),
            utils.join_path(env.tmp_dir, "chunk.flac"), utils.join_path(env.tmp_dir, "chunk")
        local function cleanup_tmp()
            os.remove(wav); os.remove(ogg); os.remove(flac); os.remove(wbase .. ".srt")
            for _, f in ipairs(utils.readdir(env.tmp_dir, "files") or {}) do
                if f:match("^audio%.") then os.remove(utils.join_path(env.tmp_dir, f)) end
            end
        end

        async.with_cleanup(cleanup_tmp, function()
            local src, ytdl_fallback, ytdl_bin = get_audio_source()
            local function read_chunk(ch, fmt, dest)
                if not extract_chunk(ffmpeg_bin, src, ch, fmt, dest, ytdl_fallback ~= nil) and ytdl_fallback then
                    src, ytdl_fallback = download_audio_ytdl(ytdl_fallback, ytdl_bin), nil
                    extract_chunk(ffmpeg_bin, src, ch, fmt, dest, false)
                end
            end
            local function split_chunk(list, idx, fit)
                local cur = list[idx]
                if fit < 30 or fit >= cur.len then return cur end
                list[idx] = { from = cur.from, len = fit }
                table.insert(list, idx + 1, { from = cur.from + fit, len = cur.len - fit })
                return list[idx]
            end

            local chunks = plan_chunks(duration, mp.get_property_number("time-pos") or 0,
                opts.first_chunk_seconds, use_groq and opts.api_chunk_seconds or opts.chunk_seconds)
            local lang, spoken = english_only and "en" or opts.language, (opts.language ~= "auto") and opts.language or nil
            local all, all_tr, done_ranges = {}, {}, {}
            local out, trf, track_id, tr_id, done_sec, translate_ok = nil, nil, nil, nil, 0, true
            local api_model, rem_audio = opts.whisper_api_model, nil
            local status_engine = use_groq and api_name or "this computer"

            local prev = read_part(part_path)
            if prev and prev.out and env.exists(prev.out) and #prev.ranges > 0 then
                local parsed = srt.parse(env.read_file(prev.out) or "")
                if #parsed > 0 then
                    all, out, done_ranges = parsed, prev.out, prev.ranges
                    if not english_only and prev.lang and prev.lang ~= "auto" then lang, spoken = prev.lang, prev.lang end
                    if prev.trf and env.exists(prev.trf) then all_tr, trf = srt.parse(env.read_file(prev.trf) or ""), prev.trf end
                    chunks, done_sec = filter_covered(chunks, done_ranges)
                    track_id = env.show_file(out, "Whisper (" .. env.lang_name(lang) .. ")", lang, true)
                    mp.osd_message("Resuming subtitles from " .. math.floor(done_sec * 100 / duration) .. "%", 3)
                end
            end

            env.status("Making subtitles from the audio...  " .. math.floor(done_sec * 100 / duration) .. "%")
            local ci = 1
            while ci <= #chunks do
                local ch, cues, code = chunks[ci], nil, nil
                local prompt = (english_only or spoken == "en") and opts.whisper_prompt or (spoken == "ar" and opts.whisper_prompt_ar or "")
                local tried_flac, trimmed_once = false, false
                while use_groq do
                    -- Proactively switch from turbo to v3 when turbo's hourly pool is nearly empty.
                    if rem_audio and rem_audio < 45 and api_name == "Groq" and not english_only and api_model == "whisper-large-v3-turbo" then
                        api_model, rem_audio, tried_flac, trimmed_once = "whisper-large-v3", nil, false, false
                        mp.osd_message("Groq turbo hourly limit reached - continuing with whisper-large-v3", 4)
                    end
                    if rem_audio and rem_audio >= 45 and rem_audio - 15 < ch.len and not trimmed_once then
                        ch, trimmed_once = split_chunk(chunks, ci, math.min(300, math.floor(rem_audio - 15))), true
                    end
                    -- Groq's turbo gateway estimates 600s for .ogg; switch to 16-bit FLAC (<=300s ~6 MB) when remaining ASPH < 610s.
                    local use_flac = tried_flac or (api_name == "Groq" and api_model == "whisper-large-v3-turbo" and rem_audio and rem_audio < 610 and ch.len <= 300)
                    read_chunk(ch, use_flac and "flac" or "ogg", use_flac and flac or ogg)
                    local can_fallback, hdr, reason
                    cues, code, can_fallback, hdr, reason = groq.transcribe(use_flac and flac or ogg, {
                        key = key, model = api_model, language = spoken, translate = english_only, prompt = prompt,
                    })
                    if cues then
                        if hdr and hdr.rem_audio then rem_audio = hdr.rem_audio end
                        status_engine = (api_name == "Groq" and api_model == "whisper-large-v3" and not english_only) and "Groq v3" or api_name
                        break
                    end
                    local gerr = code; code = nil
                    if hdr and hdr.rem_audio then rem_audio = hdr.rem_audio end
                    local is_limit = (reason == "quota" or reason == "ratelimit")
                    if is_limit and not use_flac and not tried_flac and gerr:find("Requested 600", 1, true) and rem_audio and rem_audio >= 45 then
                        local cap = math.min(300, math.floor(rem_audio - 15))
                        if cap < ch.len and not trimmed_once then ch, trimmed_once = split_chunk(chunks, ci, cap), true end
                        tried_flac = true
                    elseif is_limit and not trimmed_once and rem_audio and rem_audio >= 45 and rem_audio - 15 < ch.len then
                        ch, trimmed_once = split_chunk(chunks, ci, math.min(300, math.floor(rem_audio - 15))), true
                    elseif is_limit and api_name == "Groq" and not english_only and api_model == "whisper-large-v3-turbo" then
                        -- whisper-large-v3 has its own separate 1800s/hr free quota pool on Groq.
                        api_model, rem_audio, tried_flac, trimmed_once = "whisper-large-v3", nil, false, false
                        mp.osd_message("Groq turbo hourly limit reached - continuing with whisper-large-v3", 4)
                    elseif can_fallback and can_local then
                        use_groq = false
                        if opts.chunk_seconds > 0 then chunks, ci = split_remaining(chunks, ci, opts.chunk_seconds), 1; ch = chunks[1] end
                        local why = gerr:find("invalid or expired") and (api_name .. " key expired")
                            or (reason == "offline" and "No internet"
                            or (is_limit and (api_name .. " hourly limit reached") or (api_name .. " unavailable")))
                        mp.osd_message(why .. " - continuing with Whisper on this computer", 5)
                    else
                        error(gerr, 0)
                    end
                end
                if not ch then break end
                if not use_groq then
                    read_chunk(ch, "wav", wav)
                    cues, code = run_local_whisper(bin, model, wav, wbase, spoken, english_only, prompt)
                    status_engine = "this computer"
                end

                if not spoken and code and #cues > 0 then spoken = code end
                if not english_only then lang = spoken or "auto" end

                cues = srt.filter_whisper(srt.shift(cues, ch.from * 1000))
                if opts.transcript_bidi and not english_only then
                    for _, c in ipairs(cues) do c.text = bidi.bidi(c.text) end
                end
                for _, c in ipairs(cues) do all[#all + 1] = c end
                if #all > 0 then
                    out = out or env.sub_path("whisper", lang, base)
                    env.write_file(out, srt.format(srt.fix_overlaps(all)))
                    track_id = env.show_file(out, "Whisper (" .. env.lang_name(lang) .. ")", lang, track_id == nil and tr_id == nil)
                end

                if tr_target ~= "" and #cues > 0 and translate_ok and spoken and spoken ~= tr_target then
                    local tr, terr = translate.translate_cues(cues, tr_target)
                    if tr then
                        for _, c in ipairs(tr) do all_tr[#all_tr + 1] = c end
                        trf = trf or env.sub_path("translated", tr_target, base)
                        env.write_file(trf, srt.format(srt.fix_overlaps(all_tr)))
                        local tid = env.place_translation(trf, env.lang_name(tr_target) .. " (" .. env.translate_engine_name() .. ")", tr_target, track_id and { id = track_id } or nil, true, tr_id ~= nil)
                        tr_id = tid or tr_id
                    else
                        translate_ok = false
                        msg.warn("translation failed: " .. tostring(terr))
                        mp.osd_message(env.translate_error(terr) .. "\nSubtitles from the audio continue.", 6)
                    end
                end

                done_ranges[#done_ranges + 1] = { from = ch.from, stop = ch.from + ch.len }
                if out then write_part(part_path, lang, out, trf, done_ranges) end
                done_sec, ci = done_sec + ch.len, ci + 1
                env.status("Making subtitles from the audio  " .. math.min(100, math.floor(done_sec * 100 / duration)) .. "%" ..
                    (spoken and ("  ·  " .. env.lang_name(spoken)) or "") .. "  ·  " .. status_engine)
            end

            if out then env.write_file(marker, lang .. "\n" .. out .. "\n" .. (translate_ok and trf or "")) end
            os.remove(part_path)
            env.status(nil)
            mp.osd_message(#all == 0 and "No speech found in this video" or ("✓  Subtitles ready" .. env.where(out)), 4)
        end)
    end)
end

return M
