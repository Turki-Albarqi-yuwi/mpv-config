--[[
    mpv-jumpskip (single-file LuaJIT 2.1 fork of JumpSkip/mpv-jumpskip v2.5)
    =========================================================================
    Multi-provider segment skipper for mpv:
      - Providers: TheIntroDB, IntroDB, SkipDB, AniSkip, SponsorBlock + Chapters
      - Persistent atomic disk cache (~/.cache/mpv-jumpskip/) for segments, titles, and AniSkip mappings
      - YouTube fast-path (skips Cinemeta/TV lookups on YouTube URLs and [VIDEOID] files)
      - Stremio ttID:season:episode direct extraction
      - Pause-aware auto-skip countdown and instant Undo Skip (Ctrl+z)
      - Auth headers passed via curl -K temp config files (never in process argv)

    Each subsystem is wrapped in its own function scope so the single file stays
    far below LuaJIT's 200-local chunk limit with zero leaked globals.

    License: MIT
--]]

local ok_mp, mp       = pcall(require, "mp")
local ok_utils, utils = pcall(require, "mp.utils")

-- ============================================================================
-- 1. Disk Cache (atomic write + TTL)
-- ============================================================================
local cache = (function()
    local M = {}


    local IS_WIN = package.config:sub(1, 1) == "\\"

    local function default_cache_dir()
        if IS_WIN then
            local root = os.getenv("LOCALAPPDATA") or os.getenv("USERPROFILE") or os.getenv("TEMP") or "C:\\Temp"
            return root .. "\\mpv-jumpskip"
        end
        local xdg = os.getenv("XDG_CACHE_HOME")
        local home = os.getenv("HOME") or "/tmp"
        local root = (xdg and xdg ~= "") and xdg or (home .. "/.cache")
        return root .. "/mpv-jumpskip"
    end

    M.dir = default_cache_dir()
    M.enabled = true
    M.ttl_seconds = 7 * 86400
    M.pid = (ok_utils and utils.getpid and utils.getpid()) or 0

    -- Injectable JSON serializer/parser so pure-LuaJIT tests work without mpv.
    M.format_json = ok_utils and utils.format_json or nil
    M.parse_json  = ok_utils and utils.parse_json  or nil

    local ensured_dirs = {}

    local function win_path(dir) return dir:gsub("/", "\\"):gsub("\\+$", "") end

    local function ensure_dir(dir)
        if ensured_dirs[dir] then return true end
        if ok_utils and utils.file_info then
            local info = utils.file_info(dir)
            if info and info.is_dir then ensured_dirs[dir] = true; return true end
        end
        if ok_mp and mp.command_native then
            local wd = IS_WIN and win_path(dir) or dir
            if IS_WIN and (wd == "" or wd:match("^%a:$")) then ensured_dirs[dir] = true; return true end
            local args = IS_WIN and { "cmd", "/C", "mkdir", wd } or { "mkdir", "-p", dir }
            local r = mp.command_native({ name = "subprocess", args = args, playback_only = false })
            if r and r.status == 0 then
                ensured_dirs[dir] = true
                return true
            end
            return false
        end
        local cmd = IS_WIN and ('mkdir "' .. win_path(dir) .. '"') or ('mkdir -p "' .. dir:gsub('"', '\\"') .. '"')
        local ok = os.execute(cmd)
        local good = (ok == 0 or ok == true)
        if good then ensured_dirs[dir] = true end
        return good
    end

    -- Deterministic djb2 hash keeps filenames short, safe, and filesystem-portable.
    function M.hash(s)
        local h = 5381
        s = tostring(s or "")
        for i = 1, #s do
            h = (h * 33 + s:byte(i)) % 4294967296
        end
        return string.format("%08x", h)
    end

    local function write_atomic(path, content)
        local tmp = path .. "." .. tostring(M.pid) .. ".tmp"
        local f = io.open(tmp, "wb")
        if not f then return false end
        local ok = f:write(content)
        f:close()
        if not ok then
            os.remove(tmp)
            return false
        end
        local renamed = os.rename(tmp, path)
        if not renamed and IS_WIN then
            os.remove(path)
            renamed = os.rename(tmp, path)
        end
        if not renamed then
            os.remove(tmp)
            return false
        end
        return true
    end

    local function read_all(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local data = f:read("*a")
        f:close()
        return data
    end

    local function entry_path(namespace, key)
        local subdir = M.dir .. "/" .. namespace
        return subdir, subdir .. "/" .. M.hash(key) .. ".json"
    end

    local function read_entry(path, key, ttl_override)
        local raw = read_all(path)
        if not raw or raw == "" then return nil end
        local entry = M.parse_json(raw)
        if type(entry) ~= "table" or type(entry.saved_at) ~= "number" then return nil end
        -- 32-bit djb2 filenames can collide; entries record their full key so a collision reads as a miss.
        if key ~= nil and entry.key ~= nil and entry.key ~= tostring(key) then return nil end
        local ttl = ttl_override or entry.ttl or M.ttl_seconds
        if ttl > 0 and (os.time() - entry.saved_at) > ttl then return nil end
        return entry.data
    end

    local function write_entry(dir, path, key, data, ttl_override)
        if not ensure_dir(dir) then return false end
        local payload = { saved_at = os.time(), data = data }
        if key ~= nil then payload.key = tostring(key) end
        if ttl_override then payload.ttl = ttl_override end
        local encoded = M.format_json(payload)
        return encoded ~= nil and write_atomic(path, encoded)
    end

    function M.get(namespace, key, ttl_override)
        if not M.enabled or not M.parse_json then return nil end
        local _, path = entry_path(namespace, key)
        return read_entry(path, key, ttl_override)
    end

    function M.set(namespace, key, data, ttl_override)
        if not M.enabled or not M.format_json then return false end
        local subdir, path = entry_path(namespace, key)
        return write_entry(subdir, path, key, data, ttl_override)
    end

    -- Named JSON file cache (used for large static lists like Fribb anime-list-mini.json).
    function M.get_file(filename, ttl_override)
        if not M.enabled or not M.parse_json then return nil end
        return read_entry(M.dir .. "/" .. filename, nil, ttl_override)
    end

    function M.set_file(filename, data)
        if not M.enabled or not M.format_json then return false end
        return write_entry(M.dir, M.dir .. "/" .. filename, nil, data, nil)
    end

    return M
end)()

-- ============================================================================
-- 2. Media, YouTube, Stremio & Title Parser (pure LuaJIT)
-- ============================================================================
local parser = (function()
    local M = {}

    local SPECIAL_TERMS = {
        "rifftrax", "commentary", "reaction", "re edit", "re-edit",
        "behind the scenes", "featurette", "making of", "interview",
        "deleted scenes", "bonus", "short", "documentary",
    }

    local MEDIA_EXTENSIONS = {
        mkv=true, mp4=true, m4v=true, avi=true, mov=true, wmv=true, webm=true,
        flv=true, mpg=true, mpeg=true, ts=true, m2ts=true, mts=true, vob=true,
        ogv=true, m3u8=true, m3u=true, mpd=true, m4s=true, mp3=true, flac=true,
        ogg=true, opus=true, wav=true, m4a=true, aac=true, iso=true,
    }

    local RELEASE_PATTERNS = {
        "%d%d%d[pi]", "%d%d%d%d[pi]", "[48]k", "uhd", "fhd", "[xh]26[45]",
        "h[ .]26[45]", "hevc", "avc", "av1", "xvid", "divx", "10bit", "8bit",
        "blu[ ._-]*ray", "[bd]drip", "brrip", "web[ ._-]*dl", "web[ ._-]*rip",
        "hdtv", "pdtv", "dvdrip", "remux", "dts", "truehd", "atmos", "eac3",
        "ac3", "aac", "flac", "ddp%d", "dd%+%d",
        "dual[ ._-]+audio", "multi[ ._-]*audio",
    }

    local YT_URL_PATTERNS = {
        "ytdl://youtu%.be/([%w_%-]+)",
        "ytdl://w?w?w?%.?youtube%.com/v/([%w_%-]+)",
        "https?://youtu%.be/([%w_%-]+)",
        "https?://[%w%.%-]*youtube%.com/v/([%w_%-]+)",
        "https?://[%w%.%-]*youtube%.com/shorts/([%w_%-]+)",
        "https?://[%w%.%-]*youtube%.com/embed/([%w_%-]+)",
        "youtube%.com/watch%?[^#%s]*v=([%w_%-]+)",
        "youtube%.com/watch%?v=([%w_%-]+)",
        "^ytdl://([%w_%-]+)$",
    }

    function M.max_release_year()
        return (tonumber(os.date("%Y")) or 2026) + 1
    end

    local function trim_title(s)
        return (s:gsub("%s+", " "):gsub("^[%s%._%-:]+", ""):gsub("[%s%._%-:]+$", ""))
    end

    function M.has_title(s)
        return s ~= nil and s:find("[%w\128-\255]") ~= nil
    end

    function M.integer(value, minimum)
        local n = tonumber(value)
        if n and n >= minimum and n <= 999999999 and n == math.floor(n) then return n end
    end

    function M.imdb_id(value)
        local id = tostring(value or ""):lower():match("%f[%w](tt%d+)%f[%W]")
        if id and #id >= 9 then return id end
    end

    local function strip_media_extension(s)
        local ext = s:match("%.([%w]+)$")
        if ext and MEDIA_EXTENSIONS[ext:lower()] then return s:sub(1, -#ext - 2) end
        return s
    end

    function M.is_url(s)
        return s ~= nil and s:match("^%a[%w+.-]*://") ~= nil
    end

    local function media_basename(s, url_context)
        s = s or ""
        local encoded = url_context or M.is_url(s)
        if encoded then s = s:gsub("[?#].*$", "") end
        s = s:match("([^/\\]*)$") or ""
        if encoded then
            s = s:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
        end
        return s:gsub("%c", " ")
    end

    local function has_release_token(s)
        local low = tostring(s or ""):lower()
        for _, pat in ipairs(RELEASE_PATTERNS) do
            if low:find("%f[%w]" .. pat .. "%f[%W]") then return true end
        end
        return false
    end

    -- Detect a YouTube 11-character video ID from URLs, referer, yt-dlp metadata, or `[VIDEOID]` filenames.
    function M.extract_youtube_id(path, referer, metadata)
        path, referer = path or "", referer or ""
        local candidates = { path, referer }
        if type(metadata) == "table" then
            for k, v in pairs(metadata) do
                local lk = tostring(k):lower()
                if (lk == "purl" or lk == "comment" or lk == "description") and type(v) == "string" then
                    candidates[#candidates + 1] = v
                end
            end
        end
        for _, text in ipairs(candidates) do
            for _, pat in ipairs(YT_URL_PATTERNS) do
                local id = text:match(pat)
                if id and #id >= 11 then return id:sub(1, 11) end
            end
        end
        -- yt-dlp default downloaded filename pattern: "Video Title [dQw4w9WgXcQ].mp4".
        -- Reject TV episode names, IMDb IDs, release tags (e.g. [1080p-10bit]), and pure lowercase words.
        local bracketed = path:match("%[([%w_%-]+)%]%.[%w]+$")
        local low_path = path:lower()
        if bracketed and #bracketed == 11
            and not bracketed:match("^tt%d+$")
            and not bracketed:match("^[a-z]+$")
            and not has_release_token(bracketed)
            and not low_path:find("%f[%w]s%d%d?[%s%._%-]*e%d+")
            and not low_path:find("%f[%w]%d%d?x%d+") then
            return bracketed
        end
        return nil
    end

    function M.contains_special(str)
        if not str then return false end
        local low = str:lower()
        local prefixed = " " .. low .. " "
        for _, term in ipairs(SPECIAL_TERMS) do
            local esc = term:gsub("%-", "%%-")
            if prefixed:find("[%s%p]" .. esc .. "[%s%p]") then
                return true, term
            end
        end
        return false, nil
    end

    local function release_start(s)
        local low, first = s:lower(), nil
        for _, pat in ipairs(RELEASE_PATTERNS) do
            local pos = low:find("%f[%w]" .. pat .. "%f[%W]")
            if pos and M.has_title(s:sub(1, pos - 1)) and (not first or pos < first) then first = pos end
        end
        return first
    end

    local function prepare_title(raw)
        local s = strip_media_extension(raw or "")
        while true do
            local group, rest = s:match("^%s*(%b[])%s*(.*)$")
            if not group or not M.has_title(rest) then break end
            if rest:match("^[%(%[]?%d%d%d%d[%s%p]") or rest:match("^[%(%[]?%d%d%d%d[%]%)]?$") then break end
            s = rest
        end
        local group, rest = s:match("^%s*%((.-)%)%s*[_%-]?%s*(.*)$")
        if group and (group:lower() == "hi10" or group:lower() == "hi10p") and M.has_title(rest) then s = rest end
        s = s:gsub("%b{}", function(block)
            local low = block:lower()
            if low:match("imdb") or low:match("tmdb") or low:match("tvdb")
                or low:match("^%{mal[%s:=_-]") or low:match("^%{anilist[%s:=_-]") then return " " end
            return block
        end)
        for _, pattern in ipairs({ "%b[]", "%b()" }) do
            s = s:gsub(pattern, function(block)
                local inner = block:sub(2, -2)
                local low = inner:lower()
                if (#inner >= 8 and inner:match("^%x+$")) or low:match("^imdb[%s:=_-]")
                    or low:match("^t[mv]db[%s:=_-]") or low:match("^mal[%s:=_-]")
                    or low:match("^anilist[%s:=_-]") then return " " end
                return block
            end)
        end
        local cut = release_start(s)
        if cut then
            for _, pattern in ipairs({ "%b[]", "%b()" }) do
                for a, b in s:gmatch("()" .. pattern .. "()") do
                    if a < cut and cut < b then cut = a; break end
                end
            end
            s = s:sub(1, cut - 1):gsub("[%s%._%-%[%({]+$", "")
        end
        for _, edition in ipairs({ "extended", "unrated", "uncut", "remastered", "proper", "repack", "directors[ ._-]+cut" }) do
            local pos = s:lower():find("%f[%w]" .. edition .. "%f[%W]")
            if pos and s:sub(1, pos - 1):match("%d%d%d%d[%s._%-%]%)]*$") then s = s:sub(1, pos - 1); break end
        end
        return trim_title(s)
    end

    function M.clean_title(raw)
        local s = prepare_title(raw)
        s = s:gsub("[%._%-]", " "):gsub("%(%s*%)", " "):gsub("%[%s*%]", " ")
        return trim_title(s)
    end

    local function parse_title_year(raw)
        local clean = M.clean_title(raw)
        local years, pos = {}, 1
        while true do
            local a, b, value = clean:find("%f[%d](%d%d%d%d)%f[%D]", pos)
            if not a then break end
            local year = tonumber(value)
            local before, after = clean:sub(1, a - 1), clean:sub(b + 1)
            local wrapped = (before:sub(-1) == "(" and after:sub(1, 1) == ")")
                or (before:sub(-1) == "[" and after:sub(1, 1) == "]")
            if year >= 1888 and year <= M.max_release_year()
                and not before:match("[%w]$") and not after:match("^[%w]") then
                years[#years + 1] = { a = a, b = b, year = year, wrapped = wrapped }
            end
            pos = b + 1
        end
        local chosen
        for _, y in ipairs(years) do
            if y.wrapped and M.has_title(clean:sub(1, y.a - 2)) then chosen = y end
        end
        if not chosen then
            local last = years[#years]
            if last and clean:sub(last.b + 1):match("^%s*$") and M.has_title(clean:sub(1, last.a - 1)) then
                chosen = last
                local prev = years[#years - 1]
                if prev and M.has_title(clean:sub(1, prev.a - 1)) and math.abs(prev.year - last.year) <= 1
                    and prev.year ~= last.year and clean:sub(prev.b + 1, last.a - 1):match("^%s+$") then
                    return clean, nil, clean, true
                end
            end
        end
        if chosen then
            local before = clean:sub(1, chosen.a - (chosen.wrapped and 2 or 1))
            return trim_title(before), chosen.year, clean, false
        end
        return clean, nil, clean, false
    end

    local function valid_bare_episode(value)
        local n = tonumber(value)
        return n and n > 0 and n <= 2000 and (n < 1888 or n > M.max_release_year())
    end

    function M.parse_season_episode(str)
        if not str or #str == 0 then return nil, nil, nil, false end
        str = prepare_title(str)
        local low = str:lower()
        local sep = "[%s%._%-%[%]():]*"
        local a, b, season, episode
        for _, pat in ipairs({
            "%f[%w]s(%d%d?)" .. sep .. "e[p]?" .. sep .. "(%d+)",
            "%f[%w](%d%d?)x(%d+)",
        }) do
            a, b, season, episode = low:find(pat)
            if a then break end
        end
        if not a then
            local season_patterns = {
                "%f[%w]season" .. sep .. "(%d%d?)",
                "%f[%w](%d%d?)st" .. sep .. "season",
                "%f[%w](%d%d?)nd" .. sep .. "season",
                "%f[%w](%d%d?)rd" .. sep .. "season",
                "%f[%w](%d%d?)th" .. sep .. "season",
                "%f[%w]s(%d%d?)",
            }
            for _, sp in ipairs(season_patterns) do
                for _, marker in ipairs({ "episode", "ep", "e", "" }) do
                    local ep_pat = marker == "" and "[%s%._%-%[%]():]+(%d+)" or (sep .. marker .. sep .. "(%d+)")
                    local s1, e1, sn, ep = low:find(sp .. ep_pat)
                    if s1 and (marker ~= "" or valid_bare_episode(ep)) then
                        a, b, season, episode = s1, e1, sn, ep
                        break
                    end
                end
                if a then break end
            end
        end
        local missing = false
        if not a then
            for _, pat in ipairs({ "%f[%w]episode" .. sep .. "(%d+)", "%f[%w]ep" .. sep .. "(%d+)", "%f[%w]e(%d+)" }) do
                a, b, episode = low:find(pat)
                if a then season, missing = "1", true; break end
            end
        end
        if not a then
            a, b, episode = low:find("[%s_]+%-[%s_]+(%d+)")
            if not a then a, b, episode = low:find("[%s._]+(0%d%d?)v?%d*$") end
            if a then
                if not valid_bare_episode(episode) then a = nil end
                season, missing = "1", true
            end
        end
        if not a then return nil, nil, nil, false end
        local tail = low:sub(b + 1):gsub("^v%d+", "")
        local ep_ambig = tail:match("^%.%d") ~= nil or tail:match("^e%d") ~= nil or tail:match("^%s*[%-%+]%s*e?%d") ~= nil
        if tail:match("^[%w]") and not tail:match("^e%d+") then return nil, nil, nil, false end
        if tonumber(episode) > 9999 then return nil, nil, nil, false end
        local prefix = str:sub(1, a - 1):gsub("[%s%._%-%[(:]+$", "")
        local title, year, title_with_year = parse_title_year(prefix)
        return title, tonumber(season), tonumber(episode), missing, year, title_with_year, ep_ambig
    end

    local CANON_RULES = {
        { "part%s+one%f[%W]", "part 1" }, { "part%s+two%f[%W]", "part 2" },
        { "part%s+three%f[%W]", "part 3" }, { "part%s+four%f[%W]", "part 4" },
        { "part%s+i%f[%W]", "part 1" }, { "part%s+ii%f[%W]", "part 2" },
        { "part%s+iii%f[%W]", "part 3" }, { "part%s+iv%f[%W]", "part 4" },
        { "%s*&%s*", " and " }, { "%s*%+%s*", " plus " }, { "%s*@%s*", " at " },
        { "%f[%w]versus%f[%W]", "vs" }, { "%s*vs%.%s*", " vs " },
        { "[%p]", " " }, { "%s+", " " },
    }

    function M.canonical_title(str)
        if not str then return "" end
        local s = str:lower()
        for _, r in ipairs(CANON_RULES) do s = s:gsub(r[1], r[2]) end
        return s:match("^%s*(.-)%s*$") or ""
    end

    local function strip_articles(s)
        return (s or ""):gsub("^the%s+", ""):gsub("^a%s+", ""):gsub("^an%s+", "")
    end

    local function candidate_release_year(candidate)
        for _, value in ipairs({ candidate.year or "", candidate.releaseInfo or "" }) do
            local year = tonumber(tostring(value):match("^(%d%d%d%d)%f[%D]"))
            if year then return year end
        end
        return tonumber((candidate.name or ""):match("%((%d%d%d%d)%)%s*$"))
    end

    function M.validate_series_seasons(meta_videos, media_info)
        if not media_info.is_tv or not media_info.season_missing then return true end
        if type(meta_videos) ~= "table" then return false, 0 end
        local seasons_set, count = {}, 0
        for _, v in ipairs(meta_videos) do
            local s = type(v) == "table" and tonumber(v.season)
            if s and s > 0 and s == math.floor(s) and not seasons_set[s] then
                seasons_set[s] = true
                count = count + 1
            end
        end
        if count ~= 1 then return false, count end
        media_info.season = next(seasons_set)
        media_info.season_missing = false
        return true, count
    end

    -- Shared word-overlap scorer used by both movie and series candidate matching.
    local function word_overlap(q_clean, c_clean, ignore_part_and_nums)
        local q_words, c_words, extra, matched, total = {}, {}, 0, 0, 0
        for w in q_clean:gmatch("%S+") do q_words[w] = true; total = total + 1 end
        for w in c_clean:gmatch("%S+") do
            c_words[w] = true
            if not q_words[w] and not (ignore_part_and_nums and (w == "part" or tonumber(w))) then
                extra = extra + 1
            end
        end
        for w in pairs(q_words) do if c_words[w] then matched = matched + 1 end end
        return matched, total, extra
    end

    local function score_candidate(is_tv, candidate, query_title, target_year)
        if type(candidate) ~= "table" or type(candidate.name) ~= "string" then return -99999 end
        if type(candidate.aliases) == "table" then
            local entry = {}
            for k, v in pairs(candidate) do if k ~= "aliases" then entry[k] = v end end
            entry.year = candidate_release_year(candidate)
            local best = score_candidate(is_tv, entry, query_title, target_year)
            if M.contains_special(candidate.name) and not M.contains_special(query_title) then return best end
            for _, alias in ipairs(candidate.aliases) do
                if type(alias) == "string" and M.has_title(alias) then
                    entry.name = alias
                    best = math.max(best, score_candidate(is_tv, entry, query_title, target_year))
                end
            end
            return best
        end

        local q_canon, c_canon = M.canonical_title(query_title), M.canonical_title(candidate.name)
        if q_canon == "" or c_canon == "" then return -99999 end
        local q_clean, c_clean = strip_articles(q_canon), strip_articles(c_canon)
        local cand_year = candidate_release_year(candidate)
        local q_special, c_special = M.contains_special(query_title), M.contains_special(candidate.name)
        local score = 0

        if not is_tv then
            local is_doc_short = false
            for _, g in ipairs(type(candidate.genres) == "table" and candidate.genres or {}) do
                local gl = tostring(g):lower()
                if gl == "short" or gl == "documentary" then is_doc_short = true end
            end
            local exact = (q_canon == c_canon)
            if not exact and not q_special and (c_special or is_doc_short) then return -99999 end
            if target_year and cand_year and math.abs(cand_year - target_year) > 1 then return -99999 end

            local q_seq = (q_canon:gsub("part%s+(%d+)", "%1"):gsub("%s+", " "))
            local c_seq = (c_canon:gsub("part%s+(%d+)", "%1"):gsub("%s+", " "))
            for _, pair in ipairs({ { c_seq, q_seq }, { q_seq, c_seq } }) do
                for num in pair[1]:gmatch("%f[%w](%d+)%f[%W]") do
                    local n = tonumber(num)
                    if n and n > 1 and n < 1900 and not pair[2]:find("%f[%w]" .. num .. "%f[%W]") then return -99999 end
                end
            end

            if exact or q_seq == c_seq or q_clean == c_clean then
                score = 1000
            else
                local matched, total, extra = word_overlap(q_clean, c_clean, true)
                if total > 0 and matched == total and extra == 0 then score = 800 end
            end
            if score > 0 and target_year and cand_year then
                local diff = math.abs(cand_year - target_year)
                score = score + (diff == 0 and 200 or (diff == 1 and 100 or 0))
            end
            if score > 0 and q_special and c_special then score = score + 500 end
            return score
        end

        local compat = not c_special or q_special
        if q_canon == c_canon or q_clean == c_clean then
            score = 1000
        elseif compat and q_clean:gsub(" ", "") == c_clean:gsub(" ", "") then
            score = 950
        else
            local matched, total, extra = word_overlap(q_clean, c_clean, false)
            if total > 0 and matched == total and extra == 0 then score = 800 + matched * 10
            elseif total > 0 and matched == total and extra <= 1 then score = 400 + matched * 10
            else score = matched * 10 end
        end
        if score > 0 and target_year and cand_year then
            if math.abs(cand_year - target_year) == 0 then score = score + 200 else return -99999 end
        end
        return score
    end

    function M.score_movie_candidate(candidate, query_title, target_year)
        return score_candidate(false, candidate, query_title, target_year)
    end

    function M.score_series_candidate(candidate, query_title, target_year)
        return score_candidate(true, candidate, query_title, target_year)
    end

    local function generic_media_name(s, remote)
        local base = strip_media_extension(s):lower()
        local generic = {
            index=true, master=true, playlist=true, stream=true, video=true,
            audio=true, media=true, live=true, manifest=true, init=true, videoplayback=true,
        }
        if base == "" or generic[base] then return true end
        if base:match("^seg%-%d+$") or base:match("^segment%-%d+$") or base:match("^chunk%-%d+$") then return true end
        if remote and ((#base >= 16 and base:match("^%x+$")) or base:match("^%x+%-%x+%-%x+%-%x+%-%x+$")) then return true end
        return not M.has_title(base)
    end

    -- Extract normalized media identity from path, filename, media-title, metadata, and referer.
    function M.extract(path, filename, raw_media_title, metadata, referer)
        path, filename, raw_media_title = path or "", filename or "", raw_media_title or ""
        local tags = {}
        for k, v in pairs(metadata or {}) do
            local key = tostring(k):lower():gsub("[%s_-]", "")
            if type(v) == "string" or type(v) == "number" then tags[key] = tostring(v) end
        end
        local function tag(...)
            for _, key in ipairs({ ... }) do
                if tags[key] and tags[key]:match("%S") then return tags[key] end
            end
        end

        local info = { is_tv = false, season_missing = false, year_ambiguous = false }
        info.youtube_id = M.extract_youtube_id(path, referer, metadata)

        local stremio_ep = false
        -- Stremio streams often encode `tt1234567:season:episode` in path or title.
        for _, text in ipairs({ path, raw_media_title, filename }) do
            local st_imdb, st_s, st_e = text:lower():match("(tt%d+):(%d+):(%d+)")
            if st_imdb and #st_imdb >= 9 then
                info.imdb_id = st_imdb
                info.season = tonumber(st_s)
                info.episode = tonumber(st_e)
                info.is_tv = true
                info.season_missing = false
                stremio_ep = true
                break
            end
        end

        info.imdb_id = info.imdb_id or M.imdb_id(tag("imdbid", "imdb"))
        for _, prov in ipairs({ "tmdb", "tvdb", "mal", "anilist" }) do
            local val = tag(prov .. "id", prov)
            info[prov .. "_id"] = val and M.integer(val:match("%d+"), 1) or nil
        end

        local meta_season = M.integer(tag("seasonnumber", "season", "tvsn"), 0)
        local meta_episode = M.integer(tag("episodenumber", "episodesort", "episode", "episodeid", "tves"), 0)
        local show = tag("show", "tvshow", "series", "seriestitle")
        local remote = M.is_url(path) or M.is_url(filename)
        local source_name = filename ~= "" and filename or path
        local fn = (not source_name:match("^av://") and not source_name:match("^lavfi:"))
            and media_basename(source_name, remote) or ""
        local ext = fn:lower():match("%.([%w]+)$")
        local manifest = (ext == "m3u8" or ext == "m3u" or ext == "mpd")

        for _, val in ipairs({ fn, path, raw_media_title }) do
            local low = val:lower()
            info.imdb_id = info.imdb_id or M.imdb_id(low)
            for _, prov in ipairs({ "tmdb", "tvdb", "mal", "anilist" }) do
                local id = low:match("%f[%w]" .. prov .. "id[%s:=_-]+(%d+)%f[%W]")
                    or low:match("%f[%w]" .. prov .. "[%s:=_-]+(%d+)%f[%W]")
                info[prov .. "_id"] = info[prov .. "_id"] or M.integer(id, 1)
            end
        end

        local function parse_source(value)
            if not value or value == "" or value:match("^av://") or value:match("^lavfi:") then return nil end
            if M.is_url(value) then value = media_basename(value, true) end
            if generic_media_name(value, remote) then return nil end
            local title, season, episode, missing, year, full, ep_ambig = M.parse_season_episode(value)
            if title ~= nil then
                return {
                    title = title, season = season, episode = episode, season_missing = missing,
                    year = year, title_with_year = full, is_tv = true, year_ambiguous = false,
                    anime_episode_ambiguous = ep_ambig,
                }
            end
            local ambig
            title, year, full, ambig = parse_title_year(value)
            if not M.has_title(title) then return nil end
            return { title = title, year = year, title_with_year = full, is_tv = false, season_missing = false, year_ambiguous = ambig }
        end

        local file_info = parse_source(fn)
        local raw_info  = parse_source(raw_media_title)
        local tag_info  = parse_source(tag("title"))
        local chosen = file_info or (raw_info and raw_info.is_tv and raw_info) or tag_info or raw_info
        if remote or manifest then
            local display_is_fn = raw_media_title == path or media_basename(raw_media_title, remote) == fn
            local stream_title = (not display_is_fn and raw_info) or tag_info
            if tag_info and tag_info.is_tv and (not stream_title or not stream_title.is_tv) then stream_title = tag_info end
            if stream_title and (manifest or not file_info or not file_info.is_tv or stream_title.is_tv) then chosen = stream_title end
        end
        if chosen then
            for k, v in pairs(chosen) do
                -- Preserve explicit Stremio ttID:S:E coordinates when present.
                if not (stremio_ep and (k == "is_tv" or k == "season" or k == "episode" or k == "season_missing")) then
                    info[k] = v
                end
            end
        end
        if show then
            local st, sy, sf = parse_title_year(show)
            if M.has_title(st) then
                info.title, info.year, info.title_with_year, info.is_tv, info.year_ambiguous = st, sy, sf, true, false
            end
        end
        if meta_season ~= nil then info.season, info.season_missing, info.is_tv = meta_season, false, true end
        if meta_episode ~= nil then info.episode, info.is_tv = meta_episode, true end
        if info.is_tv and not info.season then info.season, info.season_missing = 1, true end

        if not remote and path ~= "" then
            local dir = path:gsub("\\", "/"):match("^(.*)/[^/]*$") or ""
            local parent = dir:match("([^/]+)$") or ""
            local parent_season = parent:lower():match("^season[%s._%-]*(%d+)$") or parent:lower():match("^s(%d+)$")
            if parent:lower() == "specials" then parent_season = "0" end
            if parent_season and not info.is_tv then
                local stem = strip_media_extension(fn)
                local ep = stem:match("^(%d+)$") or stem:match("^(%d+)%s+%-%s+")
                if ep and tonumber(ep) < 1888 then
                    info.title, info.is_tv, info.episode = nil, true, tonumber(ep)
                    info.season, info.season_missing = tonumber(parent_season), false
                end
            end
            if info.is_tv and info.season_missing and parent_season then
                info.season, info.season_missing = tonumber(parent_season), false
            end
            if info.is_tv and not M.has_title(info.title) then
                if parent_season then parent = dir:match("([^/]+)/[^/]+$") or "" end
                local folder = parse_source(parent)
                if folder then info.title, info.year, info.title_with_year = folder.title, folder.year, folder.title_with_year end
            end
        end

        local date = tag("year") or (not info.is_tv and tag("date", "releasedate", "originaldate") or nil)
        local year = date and tonumber(date:match("^(%d%d%d%d)%f[%D]"))
        if year and year >= 1888 and year <= M.max_release_year() then info.year, info.year_ambiguous = year, false end
        if not M.has_title(info.title) then info.title = nil end
        info.general_id_supplied = info.imdb_id ~= nil or info.tmdb_id ~= nil or info.tvdb_id ~= nil
        info.source_season_missing = info.season_missing
        info.mal_episode = tonumber(tag("malepisode") or "")
        info.episode_numbering = tag("episodenumbering")
        return info
    end

    return M
end)()

-- ============================================================================
-- 3. Segment Validation, Merging & Chapter Detection (pure LuaJIT)
-- ============================================================================
local segments = (function()
    local M = {}

    local BOUNDARY_TOLERANCE = 3.0

    local SPONSORBLOCK_CHAPTER_MAP = {
        ["Sponsor"]                       = { kind = "sponsor", label = "Sponsor" },
        ["Unpaid/Self Promotion"]         = { kind = "selfpromo", label = "Self-Promo" },
        ["Intermission/Intro Animation"]  = { kind = "intro", label = "Intro" },
        ["Endcards/Credits"]              = { kind = "outro", label = "Outro" },
        ["Preview/Recap"]                 = { kind = "preview", label = "Preview" },
        ["Interaction Reminder"]          = { kind = "interaction", label = "Interaction" },
        ["Filler Tangent"]                = { kind = "filler", label = "Filler" },
    }

    function M.finite(v)
        return type(v) == "number" and v == v and v < math.huge and v > -math.huge
    end

    function M.copy(value)
        if type(value) ~= "table" then return value end
        local out = {}
        for k, v in pairs(value) do out[k] = M.copy(v) end
        return out
    end

    function M.format_hms(sec)
        if not M.finite(sec) or sec < 0 then sec = 0 end
        local total = math.floor(sec)
        return string.format("%d:%02d:%02d", math.floor(total / 3600), math.floor((total % 3600) / 60), total % 60)
    end

    function M.time_sec(seconds, milliseconds, fallback)
        if seconds ~= nil then return M.finite(seconds) and seconds or nil end
        if milliseconds ~= nil then return M.finite(milliseconds) and (milliseconds / 1000) or nil end
        return fallback
    end

    local function bounded_end(kind, provider, start_sec, end_sec, duration, min_dur)
        if M.finite(duration) and duration > 0 and end_sec > duration then
            local tail = (kind == "outro" or kind == "preview" or kind == "post_credits")
            if provider == "AniSkip" or not tail or (end_sec - duration) > BOUNDARY_TOLERANCE
                or (duration - start_sec) < min_dur then
                return nil
            end
            return duration
        end
        return end_sec
    end

    function M.make(seg_type, label, start_sec, end_sec, provider, duration, opts)
        local min_dur = (opts and opts.min_segment_duration) or 3.0
        local s_off   = (opts and opts.start_offset) or 0.0
        local e_off   = (opts and opts.end_offset) or 0.0
        if not M.finite(start_sec) or not M.finite(end_sec) or start_sec < 0 or (end_sec - start_sec) < min_dur then
            return nil
        end
        end_sec = bounded_end(seg_type, provider, start_sec, end_sec, duration, min_dur)
        if not end_sec then return nil end
        start_sec = math.max(0, start_sec + s_off)
        end_sec = end_sec + e_off
        if M.finite(duration) and duration > 0 then end_sec = math.min(end_sec, duration) end
        if not M.finite(start_sec) or not M.finite(end_sec) or end_sec <= start_sec then return nil end
        return {
            type      = seg_type,
            label     = label,
            start_sec = start_sec,
            end_sec   = end_sec,
            provider  = provider,
            skipped   = false,
        }
    end

    -- Merge segments from a secondary provider without duplicating types or overlapping AniSkip bounds.
    function M.merge(primary, secondary, min_dur)
        min_dur = min_dur or 3.0
        local result, primary_types = {}, {}
        for _, s in ipairs(primary) do
            result[#result + 1] = s
            primary_types[s.type] = true
        end
        for _, s in ipairs(secondary) do
            local overlap, trimmed_start = false, s.start_sec
            for _, p in ipairs(primary) do
                if s.start_sec < p.end_sec and s.end_sec > p.start_sec then
                    local tail = (s.type == "preview" or s.type == "post_credits")
                    if (s.provider == "AniSkip" or p.provider == "AniSkip") and tail and p.type == "outro"
                        and s.start_sec >= p.start_sec and s.end_sec > p.end_sec
                        and (p.end_sec - s.start_sec) <= BOUNDARY_TOLERANCE then
                        trimmed_start = math.max(trimmed_start, p.end_sec)
                    elseif s.provider == "AniSkip" or p.provider == "AniSkip" or s.type == p.type then
                        overlap = true
                        break
                    end
                end
            end
            if not primary_types[s.type] and not overlap then
                if trimmed_start == s.start_sec or (s.end_sec - trimmed_start) >= min_dur then
                    local seg = trimmed_start == s.start_sec and s or M.copy(s)
                    seg.start_sec = trimmed_start
                    result[#result + 1] = seg
                end
            end
        end
        table.sort(result, function(a, b) return a.start_sec < b.start_sec end)
        return result
    end

    function M.fill_outro_gap(segments, duration, max_gap)
        max_gap = tonumber(max_gap) or 0
        duration = tonumber(duration) or 0
        if not (max_gap > 0 and M.finite(duration) and duration > 0) then return end
        for i, seg in ipairs(segments) do
            local gap = duration - seg.end_sec
            if seg.type == "outro" and seg.provider ~= "AniSkip" and gap > 0 and gap <= max_gap then
                local occupied = false
                for _, other in ipairs(segments) do
                    if other ~= seg and other.start_sec < duration and other.end_sec > seg.end_sec then
                        occupied = true
                        break
                    end
                end
                if not occupied then
                    local ext = M.copy(seg)
                    ext.end_sec = duration
                    segments[i] = ext
                end
            end
        end
    end

    local function parse_keywords(str)
        local out = {}
        for kw in tostring(str or ""):gmatch("[^,]+") do
            local t = kw:match("^%s*(.-)%s*$"):lower()
            if t ~= "" then out[#out + 1] = t end
        end
        return out
    end

    local function normalize_ch(title)
        return (tostring(title or ""):lower():gsub("[%p]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or "")
    end

    local function chapter_matches(title, keywords)
        local norm = normalize_ch(title)
        if norm == "" then return false end
        for _, kw in ipairs(keywords) do
            local nkw = normalize_ch(kw)
            if #nkw > 0 then
                if #nkw <= 3 then
                    if norm == nkw or (norm:sub(1, #nkw) == nkw and norm:sub(#nkw + 1):match("^ ?%d+$")) then
                        return true
                    end
                elseif (" " .. norm .. " "):find(" " .. nkw .. " ", 1, true) then
                    return true
                end
            end
        end
        return false
    end

    local function overlaps_existing(s, e, existing, threshold)
        local dur = e - s
        if dur <= 0 then return true end
        for _, seg in ipairs(existing) do
            local ov = math.max(0, math.min(e, seg.end_sec) - math.max(s, seg.start_sec))
            if (ov / dur) >= threshold then return true end
        end
        return false
    end

    -- Extract segments from embedded chapters (including yt-dlp `[SponsorBlock]:` chapters).
    function M.detect_chapters(chapters, duration, existing, media_info, opts)
        local detected = {}
        if type(chapters) ~= "table" or #chapters == 0 or not M.finite(duration) or duration <= 0 then
            return detected
        end

        local sorted = {}
        for _, ch in ipairs(chapters) do
            if type(ch) == "table" and ch.time ~= nil then
                sorted[#sorted + 1] = { time = tonumber(ch.time) or 0, title = tostring(ch.title or "") }
            end
        end
        table.sort(sorted, function(a, b) return a.time < b.time end)

        local kw_lists = {
            intro   = parse_keywords(opts.chapter_skip_keywords_intro),
            outro   = parse_keywords(opts.chapter_skip_keywords_outro),
            recap   = parse_keywords(opts.chapter_skip_keywords_recap),
            preview = parse_keywords(opts.chapter_skip_keywords_preview),
        }
        local sb_allowed = {}
        for cat in tostring(opts.sponsorblock_categories or ""):gmatch("[^,%s;]+") do
            sb_allowed[cat:lower()] = true
        end
        local threshold = opts.chapter_skip_overlap_threshold or 0.5

        for i, ch in ipairs(sorted) do
            local start_t = ch.time
            local end_t = (i < #sorted) and sorted[i + 1].time or duration
            local dur = end_t - start_t

            -- Handle embedded `[SponsorBlock]: Sponsor` chapters written by yt-dlp first.
            local sb_cats = ch.title:match("%[SponsorBlock%]:%s*(.+)")
            if sb_cats and opts.sponsorblock_enabled then
                for name in sb_cats:gmatch("[^,]+") do
                    local mapped = SPONSORBLOCK_CHAPTER_MAP[name:match("^%s*(.-)%s*$")]
                    if mapped and sb_allowed[mapped.kind] and not overlaps_existing(start_t, end_t, existing, threshold) then
                        local seg = M.make(mapped.kind, mapped.label, start_t, end_t, "SponsorBlock (Chapter)", duration, opts)
                        if seg then detected[#detected + 1] = seg end
                        break
                    end
                end
            else
                for _, cat in ipairs({ "intro", "recap", "outro", "preview" }) do
                    if opts["chapter_skip_" .. cat] and opts["skip_" .. cat]
                        and chapter_matches(ch.title, kw_lists[cat]) then
                        if dur >= opts.chapter_skip_min_duration and dur <= opts.chapter_skip_max_duration
                            and not overlaps_existing(start_t, end_t, existing, threshold) then
                            local label = (cat == "outro" and media_info and not media_info.is_tv)
                                and "Credits" or cat:gsub("^%l", string.upper)
                            local seg = M.make(cat, label, start_t, end_t, "Chapters", duration, opts)
                            if seg then detected[#detected + 1] = seg end
                        end
                        break
                    end
                end
            end
        end
        return detected
    end

    return M
end)()

-- Allow standalone luajit unit tests to load pure modules without mpv.
if not ok_mp then
    return { cache = cache, parser = parser, segments = segments }
end

local msg     = require "mp.msg"
local options = require "mp.options"
local assdraw = require "mp.assdraw"

-- ============================================================================
-- 4. Non-Blocking HTTP Client (curl async + -K auth config)
-- ============================================================================
local http = (function()
    local M = {}

    local IS_WIN = package.config:sub(1, 1) == "\\"
    local TMP_ROOT = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or (IS_WIN and "C:\\Temp" or "/tmp")
    local TMP_DIR = utils.join_path(TMP_ROOT, "mpv-jumpskip-" .. tostring(utils.getpid()))
    local tmp_ready = false
    local req_seq = 0

    local function win_path(dir) return dir:gsub("/", "\\"):gsub("\\+$", "") end

    local function ensure_tmp()
        if tmp_ready then return true end
        local info = utils.file_info(TMP_DIR)
        if info and info.is_dir then tmp_ready = true; return true end
        -- 0700: -K files hold API keys; TMP_DIR includes our PID so a single mkdir -m 700 sets exact mode.
        local args = IS_WIN and { "cmd", "/C", "mkdir", win_path(TMP_DIR) } or { "mkdir", "-p", "-m", "700", TMP_DIR }
        local res = mp.command_native({
            name = "subprocess",
            args = args,
            playback_only = false,
        })
        tmp_ready = res ~= nil and res.status == 0
        return tmp_ready
    end

    local function write_file(path, content)
        local f = io.open(path, "wb")
        if not f then return false end
        f:write(content)
        f:close()
        return true
    end

    function M.url_encode(str)
        if not str then return "" end
        return (tostring(str):gsub("([^%w%-_%.~])", function(c)
            return string.format("%%%02X", string.byte(c))
        end))
    end

    function M.cancel(context)
        if not context then return end
        context.cancelled = true
        for _, t in ipairs(context.timers or {}) do
            t:kill()
        end
        context.timers = {}
        local reqs = context.requests or {}
        context.requests = {}
        for handle in pairs(reqs) do
            pcall(mp.abort_async_command, handle)
        end
    end

    function M.cleanup()
        if tmp_ready then
            local args = IS_WIN and { "cmd", "/C", "rd", "/S", "/Q", win_path(TMP_DIR) } or { "rm", "-rf", TMP_DIR }
            mp.command_native({
                name = "subprocess",
                args = args,
                playback_only = false,
            })
            tmp_ready = false
        end
    end

    -- Execute an async HTTP request and decode JSON response (unless raw=true).
    -- callback(ok, data_or_body, err, http_code)
    function M.request(opts, callback, context)
        if context and context.cancelled then return end
        local method  = opts.method or "GET"
        local url     = opts.url
        local timeout = tonumber(opts.timeout) or 10
        local headers = opts.headers or {}
        local payload = opts.body
        local raw     = opts.raw == true

        req_seq = req_seq + 1
        local temp_files = {}
        local args = {
            "curl", "-sS", "-L",
            "-m", tostring(timeout),
            "-X", method,
            "-H", "Accept: application/json",
            "-H", "User-Agent: mpv-jumpskip/3.0",
            "-w", "\n%{http_code}",
        }

        -- Write custom/auth headers (and URLs carrying api_key=) to a curl -K file so keys stay out of ps aux.
        local hide_url = type(url) == "string" and url:find("api_key=", 1, true) ~= nil
        local url_in_cfg = false
        if (#headers > 0 or hide_url) and ensure_tmp() then
            local cfg_path = utils.join_path(TMP_DIR, "hdr_" .. tostring(req_seq) .. ".cfg")
            local lines = {}
            for _, h in ipairs(headers) do
                lines[#lines + 1] = 'header = "' .. tostring(h):gsub('["\\]', "") .. '"'
            end
            if hide_url then lines[#lines + 1] = 'url = "' .. url:gsub('["\\]', "") .. '"' end
            if write_file(cfg_path, table.concat(lines, "\n") .. "\n") then
                temp_files[#temp_files + 1] = cfg_path
                args[#args + 1], args[#args + 2] = "-K", cfg_path
                url_in_cfg = hide_url
            end
        end

        if payload ~= nil then
            local json_str = type(payload) == "string" and payload or utils.format_json(payload)
            args[#args + 1], args[#args + 2] = "-H", "Content-Type: application/json"
            local body_path = ensure_tmp() and utils.join_path(TMP_DIR, "body_" .. tostring(req_seq) .. ".json")
            if body_path and write_file(body_path, json_str) then
                temp_files[#temp_files + 1] = body_path
                args[#args + 1], args[#args + 2] = "--data-binary", "@" .. body_path
            else
                args[#args + 1], args[#args + 2] = "--data-raw", json_str
            end
        end

        if not url_in_cfg then args[#args + 1] = url end

        local handle
        handle = mp.command_native_async({
            name = "subprocess",
            args = args,
            capture_stdout = true,
            capture_stderr = true,
            playback_only = false,
        }, function(success, res, err)
            for _, f in ipairs(temp_files) do os.remove(f) end
            if context and context.requests and handle then
                context.requests[handle] = nil
            end
            if context and context.cancelled then return end
            if not success or not res or res.status ~= 0 then
                local errmsg = (res and res.stderr and res.stderr:match("^%s*(.-)%s*$")) or tostring(err or "curl failed")
                callback(false, nil, errmsg, 0)
                return
            end
            local stdout = res.stdout or ""
            local body, code_str = stdout:match("^(.*)\n(%d%d%d)%s*$")
            local code = tonumber(code_str) or 0
            body = body or stdout
            if code < 200 or code >= 300 then
                local parsed = utils.parse_json(body)
                local detail = type(parsed) == "table" and (parsed.error or parsed.message) or ("HTTP " .. tostring(code))
                callback(false, parsed, tostring(detail), code)
                return
            end
            if raw then
                callback(true, body, nil, code)
                return
            end
            local parsed = utils.parse_json(body)
            if type(parsed) ~= "table" then
                callback(false, nil, "Invalid JSON response", code)
                return
            end
            callback(true, parsed, nil, code)
        end)

        if context and handle then
            context.requests = context.requests or {}
            context.requests[handle] = true
        end
        return handle
    end

    function M.get(url, headers, timeout, callback, context)
        return M.request({ method = "GET", url = url, headers = headers, timeout = timeout }, callback, context)
    end

    return M
end)()

-- ============================================================================
-- 5. Providers (TheIntroDB, IntroDB, SkipDB, AniSkip, SponsorBlock)
-- ============================================================================
local providers = (function()
    local M = {}

    local FRIBB_URL = "https://raw.githubusercontent.com/Fribb/anime-lists/master/anime-list-mini.json"
    local FRIBB_CACHE_FILE = "anime-list-mini.json"

    local SB_LABELS = {
        sponsor = "Sponsor", selfpromo = "Self-Promo", intro = "Intro", outro = "Outro",
        preview = "Preview", interaction = "Interaction", filler = "Filler", music_offtopic = "Non-Music",
    }

    local anime_state = { rows = nil, mem_cache = {}, mem_order = {}, next_anilist = 0, cooldown = {} }

    local function auth_headers(key, prefix)
        return (key and key ~= "") and { prefix .. key } or {}
    end

    local function is_valid_num(v) return segments.finite(v) and v >= 0 end

    -- ---------------------------------------------------------------- Title -> IMDb / TMDb resolution
    function M.resolve_title(media_info, opts, callback, ctx)
        local function has_id()
            return media_info.imdb_id ~= nil or media_info.tmdb_id ~= nil or media_info.tvdb_id ~= nil
        end

        local function req(url, done)
            http.get(url, nil, math.min(opts.request_timeout, 8), function(ok, data)
                if ctx and ctx.cancelled then return end
                done(ok and type(data) == "table", type(data) == "table" and data or nil)
            end, ctx)
        end

        local function validate_cinemeta_season(id, done)
            if not media_info.is_tv or not media_info.season_missing then done(true); return end
            local ckey = "cinemeta-meta:" .. id
            local cached = cache.get("meta", ckey)
            if cached then
                done(parser.validate_series_seasons(cached, media_info) == true)
                return
            end
            req("https://v3-cinemeta.strem.io/meta/series/" .. id .. ".json", function(ok, data)
                local videos = ok and data and type(data.meta) == "table" and data.meta.videos or nil
                if type(videos) == "table" then cache.set("meta", ckey, videos) end
                local valid = videos and parser.validate_series_seasons(videos, media_info) or false
                done(valid == true)
            end)
        end

        if media_info.imdb_id then
            validate_cinemeta_season(media_info.imdb_id, callback)
            return
        end
        if media_info.year_ambiguous or not parser.has_title(media_info.title) then
            callback(has_id() and not media_info.season_missing)
            return
        end

        -- Check disk cache for previous title resolution so re-opens skip Cinemeta/TMDb completely.
        local title_key = table.concat({
            media_info.is_tv and "tv" or "movie",
            parser.canonical_title(media_info.title),
            tostring(media_info.year or ""),
        }, "|")
        local cached_id = cache.get("titles", title_key)
        if type(cached_id) == "table" and (cached_id.imdb_id or cached_id.tmdb_id) then
            media_info.imdb_id = media_info.imdb_id or cached_id.imdb_id
            media_info.tmdb_id = media_info.tmdb_id or cached_id.tmdb_id
            media_info.tvdb_id = media_info.tvdb_id or cached_id.tvdb_id
            if media_info.imdb_id then
                validate_cinemeta_season(media_info.imdb_id, callback)
            else
                -- TMDb-only cache entry: no IMDb ID to validate seasons against (previously crashed on nil concat).
                callback(not media_info.season_missing)
            end
            return
        end

        local function pick_best(candidates, query, year)
            local best, best_score = nil, 0
            for rank, cand in ipairs(candidates) do
                local score = media_info.is_tv
                    and parser.score_series_candidate(cand, query, year)
                    or parser.score_movie_candidate(cand, query, year)
                score = score - (rank - 1) * 0.5
                if score > best_score then best, best_score = cand, score end
            end
            if best_score >= 300 then return best, best_score end
        end

        local queries = { { title = media_info.title, year = media_info.year } }
        if media_info.title_with_year and media_info.title_with_year ~= media_info.title then
            queries[#queries + 1] = { title = media_info.title_with_year }
        end

        local function search_cinemeta(idx)
            idx = idx or 1
            local q = queries[idx]
            if not q or not parser.has_title(q.title) then
                callback(has_id() and not media_info.season_missing)
                return
            end
            local kind = media_info.is_tv and "series" or "movie"
            local url = string.format("https://v3-cinemeta.strem.io/catalog/%s/top/search=%s.json",
                kind, http.url_encode(q.title))
            req(url, function(ok, data)
                local cands = ok and data and type(data.metas) == "table" and data.metas or {}
                local best = pick_best(cands, q.title, q.year)
                local id = best and parser.imdb_id(best.imdb_id or best.id)
                if not id then search_cinemeta(idx + 1); return end
                validate_cinemeta_season(id, function(valid)
                    if not valid then callback(false); return end
                    media_info.imdb_id = id
                    cache.set("titles", title_key, { imdb_id = id })
                    msg.info(string.format("Resolved '%s' -> %s via Cinemeta", q.title, id))
                    callback(true)
                end)
            end)
        end

        if not opts.tmdb_api_key or opts.tmdb_api_key == "" then
            search_cinemeta(1)
            return
        end

        local kind = media_info.is_tv and "tv" or "movie"
        local api_key = http.url_encode(opts.tmdb_api_key)

        local function on_tmdb_match(id)
            local function fetch_ext()
                media_info.tmdb_id = id
                local url = string.format("https://api.themoviedb.org/3/%s/%d/external_ids?api_key=%s", kind, id, api_key)
                req(url, function(ok, data)
                    if ok and data then
                        media_info.imdb_id = parser.imdb_id(data.imdb_id)
                        media_info.tvdb_id = media_info.tvdb_id or parser.integer(data.tvdb_id, 1)
                    end
                    cache.set("titles", title_key, {
                        imdb_id = media_info.imdb_id,
                        tmdb_id = media_info.tmdb_id,
                        tvdb_id = media_info.tvdb_id,
                    })
                    callback(true)
                end)
            end
            if not media_info.is_tv or not media_info.season_missing then fetch_ext(); return end
            req(string.format("https://api.themoviedb.org/3/tv/%d?api_key=%s", id, api_key), function(ok, data)
                if not ok or not data or tonumber(data.number_of_seasons) ~= 1 then callback(false); return end
                media_info.season, media_info.season_missing = 1, false
                fetch_ext()
            end)
        end

        if media_info.tmdb_id then on_tmdb_match(media_info.tmdb_id); return end

        local function search_tmdb(idx, no_year)
            idx = idx or 1
            local q = queries[idx]
            if not q or not parser.has_title(q.title) then search_cinemeta(1); return end
            local url = string.format("https://api.themoviedb.org/3/search/%s?api_key=%s&query=%s",
                kind, api_key, http.url_encode(q.title))
            if q.year and not no_year then
                url = url .. (media_info.is_tv and "&first_air_date_year=" or "&primary_release_year=") .. q.year
            end
            req(url, function(ok, data)
                local cands = {}
                for _, r in ipairs(ok and data and type(data.results) == "table" and data.results or {}) do
                    if type(r) == "table" and parser.integer(r.id, 1) then
                        local dt = tostring(r.release_date or r.first_air_date or "")
                        cands[#cands + 1] = { id = r.id, name = r.title or r.name, year = tonumber(dt:match("^(%d%d%d%d)")) }
                    end
                end
                local best = pick_best(cands, q.title, q.year)
                if best then on_tmdb_match(best.id)
                elseif q.year and not no_year then search_tmdb(idx, true)
                else search_tmdb(idx + 1) end
            end)
        end
        search_tmdb(1, false)
    end

    -- Shared JSON GET wrapper for segment providers (handles 404 -> empty list & API errors).
    local function fetch_json(name, url, hdrs, timeout, callback, ctx, extract_fn)
        http.get(url, hdrs, timeout, function(ok, data, err, code)
            if code == 404 then callback(true, {}); return end
            if not ok or type(data) ~= "table" or data.error then
                callback(false, nil, (type(data) == "table" and data.error) or err or (name .. " failed")); return
            end
            callback(true, extract_fn(data) or {})
        end, ctx)
    end

    local function missing_tv_ep(info)
        return info.is_tv and (info.season_missing or not info.season or not info.episode)
    end

    local function seg_label(kind, is_tv)
        if kind == "outro" then return is_tv and "Outro" or "Credits" end
        if kind == "post_credits" then return "Post-Credits" end
        return kind:gsub("^%l", string.upper)
    end

    -- Shared segment collector for TheIntroDB (array items), IntroDB, and SkipDB (single object items).
    local function collect_fields(src, specs, provider, info, dur, opts, parse_item)
        local out = {}
        if type(src) ~= "table" then return out end
        for _, sp in ipairs(specs) do
            local raw, kind = src[sp[1]], sp[2]
            if opts["skip_" .. kind] and type(raw) == "table" then
                local items = sp[3] and raw or { raw }
                local label = seg_label(kind, info.is_tv)
                for _, item in ipairs(items) do
                    local s, e = parse_item(item, kind)
                    local seg = (s ~= nil) and segments.make(kind, label, s, e, provider, dur, opts)
                    if seg then out[#out + 1] = seg end
                end
            end
        end
        return out
    end

    -- ---------------------------------------------------------------- TheIntroDB
    local function query_theintrodb(info, opts, callback, ctx)
        local dur = ctx.duration or 0
        if not info.tvdb_id and not info.tmdb_id and not info.imdb_id then callback(false, nil, "Missing media ID"); return end
        if missing_tv_ep(info) then callback(false, nil, "Missing season/episode"); return end
        local params = {
            info.tvdb_id and ("tvdb_id=" .. info.tvdb_id)
                or (info.tmdb_id and ("tmdb_id=" .. info.tmdb_id) or ("imdb_id=" .. info.imdb_id)),
        }
        if info.is_tv then params[#params + 1] = "season=" .. info.season; params[#params + 1] = "episode=" .. info.episode end
        if dur > 0 then params[#params + 1] = "duration_ms=" .. math.floor(dur * 1000 + 0.5) end
        local url = "https://api.theintrodb.org/v4/media?" .. table.concat(params, "&")
        fetch_json("TheIntroDB", url, auth_headers(opts.theintrodb_api_key, "Authorization: Bearer "), opts.request_timeout, callback, ctx, function(data)
            return collect_fields(data, {
                { "intro", "intro", true }, { "recap", "recap", true },
                { "credits", "outro", true }, { "preview", "preview", true },
            }, "TheIntroDB", info, dur, opts, function(item, kind)
                if type(item) ~= "table" or (item.start_ms == nil and item.end_ms == nil) then return nil end
                local tail = (kind == "outro" or kind == "preview")
                if (not tail and item.end_ms == 0) or (tail and (item.start_ms == 0 or item.end_ms == 0)) then return nil end
                return segments.time_sec(nil, item.start_ms, 0), segments.time_sec(nil, item.end_ms, tail and dur or nil)
            end)
        end)
    end

    -- ---------------------------------------------------------------- IntroDB
    local function query_introdb(info, opts, callback, ctx)
        local dur = ctx.duration or 0
        if not info.imdb_id then callback(false, nil, "Missing imdb_id"); return end
        if missing_tv_ep(info) then callback(false, nil, "Missing season/episode"); return end
        local url = (not info.is_tv)
            and ("https://api.introdb.app/segments?imdb_id=" .. info.imdb_id .. "&is_movie=true")
            or string.format("https://api.introdb.app/segments?imdb_id=%s&season=%d&episode=%d", info.imdb_id, info.season, info.episode)
        fetch_json("IntroDB", url, auth_headers(opts.introdb_api_key, "X-API-Key: "), opts.request_timeout, callback, ctx, function(data)
            return collect_fields(data, {
                { "intro", "intro" }, { "recap", "recap" },
                { "outro", "outro" }, { "post_credits", "post_credits" },
            }, "IntroDB", info, dur, opts, function(item)
                return segments.time_sec(item.start_sec, item.start_ms, 0), segments.time_sec(item.end_sec, item.end_ms)
            end)
        end)
    end

    -- ---------------------------------------------------------------- SkipDB
    local function query_skipdb(info, opts, callback, ctx)
        local dur = ctx.duration or 0
        if not info.imdb_id then callback(false, nil, "Missing imdb_id"); return end
        if missing_tv_ep(info) then callback(false, nil, "Missing season/episode"); return end
        local url = "https://api.skipdb.tv/api/segments?imdb_id=" .. info.imdb_id
            .. (info.is_tv and ("&season=" .. info.season .. "&episode=" .. info.episode) or "")
            .. (dur > 0 and ("&duration=" .. math.floor(dur)) or "")
        fetch_json("SkipDB", url, auth_headers(opts.skipdb_api_key, "Authorization: Bearer "), opts.request_timeout, callback, ctx, function(data)
            return collect_fields(data.segments, {
                { "intro", "intro" }, { "recap", "recap" },
                { "outro", "outro" }, { "preview", "preview" },
            }, "SkipDB", info, dur, opts, function(item)
                if item.start_ms == 0 and item.end_ms == 0 then return nil end
                return segments.time_sec(nil, item.start_ms, 0), segments.time_sec(nil, item.end_ms)
            end)
        end)
    end

    -- ---------------------------------------------------------------- SponsorBlock (YouTube)
    local function query_sponsorblock(info, opts, callback, ctx)
        if not info.youtube_id then callback(true, {}); return end
        local cats = {}
        for cat in tostring(opts.sponsorblock_categories or "sponsor,intro,preview"):gmatch("[^,%s;]+") do
            cats[#cats + 1] = cat:lower()
        end
        if #cats == 0 then callback(true, {}); return end
        local dur = ctx.duration or 0
        local url = (opts.sponsorblock_server or "https://sponsor.ajay.app/api/skipSegments")
            .. "?videoID=" .. http.url_encode(info.youtube_id)
            .. "&categories=" .. http.url_encode(utils.format_json(cats))
        fetch_json("SponsorBlock", url, nil, math.min(opts.request_timeout, 10), callback, ctx, function(data)
            local out = {}
            for _, item in ipairs(data) do
                if type(item) == "table" and type(item.segment) == "table" then
                    local kind = tostring(item.category or "sponsor"):lower()
                    local seg = segments.make(kind, SB_LABELS[kind] or kind:gsub("^%l", string.upper),
                        item.segment[1], item.segment[2], "SponsorBlock", dur, opts)
                    if seg then out[#out + 1] = seg end
                end
            end
            return out
        end)
    end

    -- ---------------------------------------------------------------- AniSkip (with disk-cached mappings)
    local function anime_req(url, payload, opts, ctx, done)
        if ctx.cancelled then return end
        local key = url .. (payload and utils.format_json(payload) or "")
        if anime_state.mem_cache[key] then done(true, anime_state.mem_cache[key]); return end
        local host = url:match("^https://([^/]+)")
        local function send()
            if ctx.cancelled then return end
            if (anime_state.cooldown[host] or 0) > mp.get_time() then
                done(false, nil, "Anime service cooling down"); return
            end
            if host == "graphql.anilist.co" then
                local now = mp.get_time()
                local delay = math.max(0, anime_state.next_anilist - now)
                if delay > 0 then
                    ctx.timers = ctx.timers or {}
                    ctx.timers[#ctx.timers + 1] = mp.add_timeout(delay, send)
                    return
                end
                anime_state.next_anilist = now + 2.1
            end
            http.request({
                method = payload and "POST" or "GET",
                url = url,
                body = payload,
                timeout = opts.request_timeout,
            }, function(ok, data, err, code)
                if ctx.cancelled then return end
                if code == 404 then ok, data = true, { found = false } end
                if type(data) ~= "table" or data.errors then ok = false end
                if ok then
                    anime_state.mem_cache[key] = data
                    anime_state.mem_order[#anime_state.mem_order + 1] = key
                    if #anime_state.mem_order > 128 then
                        anime_state.mem_cache[table.remove(anime_state.mem_order, 1)] = nil
                    end
                else
                    anime_state.cooldown[host] = mp.get_time() + (code == 429 and 60 or 10)
                end
                done(ok, data, err)
            end, ctx)
        end
        send()
    end

    local function load_anime_mappings(opts, ctx, done)
        if anime_state.rows then done(true, anime_state.rows); return end
        local disk = cache.get_file(FRIBB_CACHE_FILE, opts.cache_ttl_days * 86400)
        if type(disk) == "table" and type(disk[1]) == "table" then
            anime_state.rows = disk
            done(true, anime_state.rows)
            return
        end
        anime_req(FRIBB_URL, nil, opts, ctx, function(ok, rows, err)
            if not ok or type(rows) ~= "table" or type(rows[1]) ~= "table" then
                done(false, {}, err or "Anime mapping download failed"); return
            end
            local slim = {}
            for _, r in ipairs(rows) do
                if type(r) == "table" and parser.integer(r.mal_id, 1) then
                    slim[#slim + 1] = {
                        mal_id = r.mal_id, type = r.type, imdb_id = r.imdb_id,
                        themoviedb_id = r.themoviedb_id, tvdb_id = r.tvdb_id,
                        season = r.season, episode_offset = r.episode_offset,
                    }
                end
            end
            anime_state.rows = slim
            anime_state.mem_cache[FRIBB_URL] = nil
            cache.set_file(FRIBB_CACHE_FILE, slim)
            done(true, slim)
        end)
    end

    local function anime_contains(list, val)
        if type(list) ~= "table" or val == nil then return false end
        for _, v in ipairs(list) do if v == val then return true end end
        return false
    end

    local function anime_matches(row, info)
        local tmdb = type(row.themoviedb_id) == "table" and row.themoviedb_id or {}
        return anime_contains(row.imdb_id, info.imdb_id)
            or (info.tvdb_id ~= nil and row.tvdb_id == info.tvdb_id)
            or (info.tmdb_id ~= nil and ((info.is_tv and tmdb.tv == info.tmdb_id)
                or (not info.is_tv and anime_contains(tmdb.movie, info.tmdb_id))))
    end

    local function anime_numbering(info, opts)
        if info.episode_numbering == "absolute" or info.episode_numbering == "tvdb"
            or info.episode_numbering == "tmdb" then return info.episode_numbering end
        if info.source_season_missing then return "absolute" end
        return opts.anime_episode_numbering or "tvdb"
    end

    local function choose_anime_mapping(rows, info, opts, anchor)
        local numbering = anime_numbering(info, opts)
        local best, best_ep, best_off
        for _, row in ipairs(rows) do
            local rel = anime_matches(row, info)
            if anchor then
                local a = type(anchor.themoviedb_id) == "table" and anchor.themoviedb_id or {}
                local b = type(row.themoviedb_id) == "table" and row.themoviedb_id or {}
                rel = (numbering == "tvdb" and anchor.tvdb_id ~= nil and anchor.tvdb_id == row.tvdb_id)
                    or (numbering == "tmdb" and a.tv ~= nil and a.tv == b.tv)
            end
            if rel then
                if not info.is_tv and row.type == "MOVIE" then
                    if best and best.mal_id ~= row.mal_id then return nil, nil end
                    best, best_ep = row, 1
                end
                local season = type(row.season) == "table" and row.season[numbering]
                local offset = type(row.episode_offset) == "table" and row.episode_offset[numbering] or 0
                if numbering ~= "absolute" and info.is_tv and info.season ~= 0 and season == info.season
                    and is_valid_num(info.episode) and type(offset) == "number" and info.episode > offset then
                    if not best_off or offset > best_off then
                        best, best_ep, best_off = row, info.episode - offset, offset
                    elseif offset == best_off and best.mal_id ~= row.mal_id then
                        best_ep = nil
                    end
                end
            end
        end
        return best, best_ep
    end

    local function anilist_query(vars, opts, ctx, done)
        local fields = "id idMal type format episodes title { romaji english native } synonyms startDate { year }"
        local q = vars.search
            and ("query($search:String!){Page(perPage:25){media(search:$search,type:ANIME){" .. fields .. "}}}")
            or ("query($id:Int,$idMal:Int){Media(id:$id,idMal:$idMal,type:ANIME){" .. fields .. "}}")
        anime_req("https://graphql.anilist.co", { query = q, variables = vars }, opts, ctx, function(ok, data, err)
            local root = ok and type(data.data) == "table" and data.data or {}
            local res = vars.search and (type(root.Page) == "table" and root.Page.media or nil)
                or (type(root.Media) == "table" and { root.Media } or nil)
            done(ok and type(res) == "table", res or {}, err)
        end)
    end

    local function resolve_anime(info, opts, ctx, done)
        if info.mal_id and info.mal_episode then
            done(true, { mal_id = info.mal_id, episode = info.mal_episode, title = info.title }); return
        end
        if info.year_ambiguous or info.anime_episode_ambiguous then
            done(false, nil, "Ambiguous anime filename"); return
        end
        if info.is_tv and (not is_valid_num(info.episode) or info.episode < 1 or info.season == 0) then
            done(false, nil, "Missing anime episode"); return
        end

        local function finish_entry(entry, ep)
            if type(entry) ~= "table" or entry.type ~= "ANIME" or not parser.integer(entry.idMal, 1) then
                done(false, nil, "Invalid AniList entry"); return
            end
            local count = tonumber(entry.episodes)
            if count and count > 0 and ep > count then
                done(false, nil, "Episode exceeds anime length"); return
            end
            local title = type(entry.title) == "table" and (entry.title.english or entry.title.romaji)
            done(true, { mal_id = entry.idMal, episode = ep, title = title })
        end

        local function resolve_mal_id(mal_id, ep)
            anilist_query({ idMal = mal_id }, opts, ctx, function(ok2, entries)
                if ok2 then finish_entry(entries[1], ep) else done(false, nil, "AniList lookup failed") end
            end)
        end

        local function use_entry(entry, explicit)
            if not entry then done(false, nil, "No anime match"); return end
            local ep = info.is_tv and info.episode or 1
            if explicit or not info.is_tv or anime_numbering(info, opts) == "absolute" then
                finish_entry(entry, ep); return
            end
            load_anime_mappings(opts, ctx, function(ok, rows)
                if not ok then done(false, nil, "Mappings unavailable"); return end
                local anchor
                for _, r in ipairs(rows) do if r.mal_id == entry.idMal then anchor = r; break end end
                local row, mapped = choose_anime_mapping(rows, info, opts, anchor)
                if row and mapped then resolve_mal_id(row.mal_id, mapped) else done(false, nil, "No season mapping") end
            end)
        end

        if info.mal_id or info.anilist_id then
            anilist_query(info.mal_id and { idMal = info.mal_id } or { id = info.anilist_id }, opts, ctx, function(ok, entries)
                if ok then use_entry(entries[1], true) else done(false, nil, "Anime ID lookup failed") end
            end)
            return
        end

        local function search_title()
            if not parser.has_title(info.title) then done(false, nil, "No anime title"); return end
            anilist_query({ search = info.title }, opts, ctx, function(ok, entries)
                if not ok then done(false, nil, "AniList search failed"); return end
                local best, best_score = nil, 299
                local score_fn = info.is_tv and parser.score_series_candidate or parser.score_movie_candidate
                for rank, entry in ipairs(entries) do
                    if type(entry) == "table" and entry.type == "ANIME" and parser.integer(entry.idMal, 1)
                        and ((info.is_tv and entry.format ~= "MOVIE") or (not info.is_tv and entry.format == "MOVIE")) then
                        local names = {}
                        for _, n in pairs(type(entry.title) == "table" and entry.title or {}) do
                            if type(n) == "string" then names[#names + 1] = n end
                        end
                        for _, n in ipairs(type(entry.synonyms) == "table" and entry.synonyms or {}) do
                            if type(n) == "string" then names[#names + 1] = n end
                        end
                        local yr = type(entry.startDate) == "table" and entry.startDate.year
                        local sc = -1
                        for _, n in ipairs(names) do
                            sc = math.max(sc, score_fn({ name = n, year = yr }, info.title, info.year))
                        end
                        sc = sc - (rank - 1) * 0.5
                        if sc > best_score then best, best_score = entry, sc end
                    end
                end
                use_entry(best, false)
            end)
        end

        if info.imdb_id or info.tmdb_id or info.tvdb_id then
            load_anime_mappings(opts, ctx, function(ok, rows)
                if ok and anime_numbering(info, opts) ~= "absolute" then
                    local row, ep = choose_anime_mapping(rows, info, opts)
                    if row and ep then resolve_mal_id(row.mal_id, ep); return end
                end
                search_title()
            end)
        else
            search_title()
        end
    end

    local function query_aniskip(info, opts, callback, ctx)
        local dur = ctx.duration or 0
        if not is_valid_num(dur) or dur <= 0 then callback(true, {}); return end
        resolve_anime(info, opts, ctx, function(ok, id, err)
            if ctx.cancelled then return end
            if not ok then callback(false, nil, err); return end
            info.anime = id
            if (anime_state.cooldown["api.aniskip.com"] or 0) > mp.get_time() then
                callback(false, nil, "AniSkip cooling down"); return
            end
            local url = string.format(
                "https://api.aniskip.com/v2/skip-times/%d/%s?types=op&types=ed&types=recap&episodeLength=%s",
                id.mal_id, tostring(id.episode), tostring(dur)
            )
            http.get(url, nil, opts.request_timeout, function(ok2, data, err2, code)
                if ctx.cancelled then return end
                if code == 429 then anime_state.cooldown["api.aniskip.com"] = mp.get_time() + 60 end
                if code == 404 or (ok2 and type(data) == "table" and data.found == false) then
                    callback(true, {}); return
                end
                if not ok2 or type(data) ~= "table" or data.found ~= true or type(data.results) ~= "table" then
                    callback(false, nil, err2 or "Invalid AniSkip response"); return
                end
                local chosen, dists = {}, {}
                local map = { op = "intro", ed = "outro", recap = "recap" }
                local tol = opts.aniskip_duration_tolerance or 15
                for _, item in ipairs(data.results) do
                    if type(item) == "table" and type(item.interval) == "table" then
                        local kind = map[item.skipType]
                        local s, e, len = item.interval.startTime, item.interval.endTime, item.episodeLength
                        if kind and opts["skip_" .. kind] and is_valid_num(s) and is_valid_num(e) and is_valid_num(len)
                            and len > 0 and e > s and e <= dur and math.abs(len - dur) <= tol then
                            local d = math.abs(len - dur)
                            if not dists[kind] or d < dists[kind] then
                                local seg = segments.make(kind, seg_label(kind, info.is_tv), s, e, "AniSkip", dur, opts)
                                if seg then chosen[kind], dists[kind] = seg, d end
                            end
                        end
                    end
                end
                local out = {}
                for _, k in ipairs({ "intro", "recap", "outro" }) do
                    if chosen[k] then out[#out + 1] = chosen[k] end
                end
                callback(true, out)
            end, ctx)
        end)
    end

    M.registry = {
        theintrodb   = query_theintrodb,
        introdb      = query_introdb,
        skipdb       = query_skipdb,
        aniskip      = query_aniskip,
        sponsorblock = query_sponsorblock,
    }

    return M
end)()

-- ============================================================================
-- 6. On-Screen Button & uosc / Seekbar Markers
-- ============================================================================
local ui_mod = (function()
    local M = {}

    local SEGMENT_COLORS = {
        intro        = "8416FF", recap        = "FF7F2B", outro       = "FF46AD",
        preview      = "A7BB00", post_credits = "A7BB00", sponsor     = "00D400",
        selfpromo    = "00D4FF", interaction  = "CC00FF", filler      = "FF8800",
    }

    local function round(v) return math.floor(v + 0.5) end
    local function opacity_to_alpha(op) return math.max(0, math.min(255, round((1.0 - op) * 255))) end
    local function sanitize_ass(s) return tostring(s or ""):gsub("[{}\\]", "") end

    local function same_markers(a, b)
        if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
        for i, x in ipairs(a) do
            local y = b[i]
            if type(x) ~= "table" or type(y) ~= "table"
                or x.start ~= y.start or x["end"] ~= y["end"] or x.kind ~= y.kind then return false end
        end
        return true
    end

    local function same_chapters(a, b)
        if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
        for i, x in ipairs(a) do
            local y = b[i]
            if type(x) ~= "table" or type(y) ~= "table"
                or (x.title or "") ~= (y.title or "")
                or math.abs((x.time or 0) - (y.time or 0)) >= 0.01 then return false end
        end
        return true
    end

    -- Build virtual chapters compatible with uosc's timeline chapter_ranges (openings/endings/ads)
    -- without duplicating or overwriting chapters already embedded in the file.
    local function build_uosc_chapters(orig, seg_list, duration)
        local merged, added, ad_idx = {}, 0, 0
        for _, ch in ipairs(orig or {}) do
            if type(ch) == "table" and type(ch.time) == "number" then
                merged[#merged + 1] = { time = ch.time, title = ch.title or "" }
            end
        end
        local function has_near(t)
            for _, ch in ipairs(merged) do
                if math.abs(ch.time - t) < 1.5 then return true end
            end
            return false
        end
        for _, s in ipairs(seg_list or {}) do
            if s.provider ~= "Chapters" and s.provider ~= "SponsorBlock (Chapter)" and not has_near(s.start_sec) then
                if s.type == "intro" then
                    merged[#merged + 1] = { time = s.start_sec, title = "Opening" }
                    if (not duration or duration <= 0 or s.end_sec < duration - 1) and not has_near(s.end_sec) then
                        merged[#merged + 1] = { time = s.end_sec, title = "Resume" }
                    end
                    added = added + 1
                elseif s.type == "outro" then
                    merged[#merged + 1] = { time = s.start_sec, title = "Ending" }
                    if duration and duration > 0 and s.end_sec < duration - 2 and not has_near(s.end_sec) then
                        merged[#merged + 1] = { time = s.end_sec, title = "Resume" }
                    end
                    added = added + 1
                else
                    ad_idx = ad_idx + 1
                    merged[#merged + 1] = { time = s.start_sec, title = string.format("Segment start (js%d)", ad_idx) }
                    merged[#merged + 1] = { time = s.end_sec, title = string.format("Segment end (js%d)", ad_idx) }
                    added = added + 1
                end
            end
        end
        if added == 0 then return nil end
        table.sort(merged, function(a, b) return a.time < b.time end)
        return merged
    end

    function M.new(opts, on_click)
        local ui = {
            opts              = opts,
            on_click          = on_click,
            overlay           = nil,
            display_w         = 1920,
            display_h         = 1080,
            box               = { x1 = 0, y1 = 0, x2 = 0, y2 = 0 },
            visible           = false,
            hovered           = false,
            mbtn_bound        = false,
            mouse_watched     = false,
            last_ass          = nil,
            last_chapters     = nil,
            injected_chapters = false,
            cur_seg           = nil,
            cur_cd            = nil,
            cur_paused        = false,
        }

        local function set_mbtn(enable)
            if enable and not ui.mbtn_bound then
                mp.add_forced_key_binding("MBTN_LEFT", "jumpskip_click", ui.on_click)
                ui.mbtn_bound = true
            elseif not enable and ui.mbtn_bound then
                mp.remove_key_binding("jumpskip_click")
                ui.mbtn_bound = false
            end
        end

        local function on_mouse_prop(_, mouse)
            if not mouse or not ui.visible then
                if ui.hovered then ui.hovered = false; set_mbtn(false) end
                return
            end
            local b = ui.box
            local inside = (mouse.x >= b.x1 and mouse.x <= b.x2 and mouse.y >= b.y1 and mouse.y <= b.y2)
            if inside ~= ui.hovered then
                ui.hovered = inside
                set_mbtn(inside)
                ui.render_button(ui.cur_seg, ui.cur_cd, ui.cur_paused)
            end
        end

        -- Observe mouse-pos only while the button is on screen to avoid per-move Lua callbacks during playback.
        local function set_mouse_watch(enable)
            if enable and not ui.mouse_watched then
                mp.observe_property("mouse-pos", "native", on_mouse_prop)
                ui.mouse_watched = true
            elseif not enable and ui.mouse_watched then
                mp.unobserve_property(on_mouse_prop)
                ui.mouse_watched = false
            end
        end

        local function update_box()
            local w, h = ui.display_w, ui.display_h
            local sc = h / 1080.0
            local bw, bh = opts.button_width * sc, opts.button_height * sc
            local mx, my = opts.button_margin_x * sc, opts.button_margin_y * sc
            local pos = opts.button_position
            local left = (pos == "bottom-left" or pos == "top-left")
            local top  = (pos == "top-left" or pos == "top-right")
            local x1 = left and mx or (w - mx - bw)
            local y1 = top and my or (h - my - bh)
            ui.box = { x1 = x1, y1 = y1, x2 = x1 + bw, y2 = y1 + bh }
        end

        function ui.set_dimensions(w, h)
            if w and h and w > 0 and h > 0 then
                ui.display_w, ui.display_h = w, h
                update_box()
            end
        end

        function ui.hide()
            ui.visible, ui.hovered, ui.cur_seg, ui.cur_cd = false, false, nil, nil
            set_mbtn(false)
            set_mouse_watch(false)
            if ui.overlay and ui.last_ass ~= "" then
                ui.overlay:remove()
                ui.last_ass = ""
            end
        end

        function ui.render_button(seg, countdown_left, paused)
            if not seg then ui.hide(); return end
            ui.cur_seg, ui.cur_cd, ui.cur_paused = seg, countdown_left, paused == true
            ui.visible = true
            set_mouse_watch(true)
            if not ui.overlay then ui.overlay = mp.create_osd_overlay("ass-events") end
            update_box()

            local sc = ui.display_h / 1080.0
            local b = ui.box
            local cx, cy = round((b.x1 + b.x2) / 2), round((b.y1 + b.y2) / 2)
            local rad = round(12 * sc)
            local accent = opts.button_color_by_segment and (SEGMENT_COLORS[seg.type] or opts.accent_color) or opts.accent_color

            local bg_op   = ui.hovered and 0.95 or 0.85
            local bord_a  = ui.hovered and "00" or "40"
            local bord_w  = ui.hovered and round(2.0 * sc) or round(1.2 * sc)
            local glow_op = ui.hovered and 0.35 or 0.15

            local ass = assdraw.ass_new()
            ass:new_event()
            ass:append(string.format("{\\pos(0,0)\\rDefault\\an7\\blur%d\\bord0\\1c&H%s&\\1a&H%02X&}",
                round(8 * sc), accent, opacity_to_alpha(glow_op)))
            ass:draw_start()
            ass:round_rect_cw(b.x1 - 3 * sc, b.y1 - 3 * sc, b.x2 + 3 * sc, b.y2 + 3 * sc, rad + 2 * sc)
            ass:draw_stop()

            ass:new_event()
            ass:append(string.format("{\\pos(0,0)\\rDefault\\an7\\blur0\\bord%d\\1c&H%s&\\1a&H%02X&\\3c&H%s&\\3a&H%s&}",
                bord_w, opts.bg_color, opacity_to_alpha(bg_op), accent, bord_a))
            ass:draw_start()
            ass:round_rect_cw(b.x1, b.y1, b.x2, b.y2, rad)
            ass:draw_stop()

            local label = sanitize_ass(seg.label or "Segment")
            local text
            if countdown_left then
                local secs = math.max(0, math.ceil(countdown_left))
                text = paused and string.format("Skip %s (%ds paused)", label, secs)
                    or string.format("Skip %s (%ds)", label, secs)
            else
                text = "Skip " .. label .. " \xe2\x96\xb6"
            end

            ass:new_event()
            ass:append(string.format("{\\pos(%d,%d)\\rDefault\\an5\\fn%s\\fs%d\\b1\\bord0\\shad1\\4c&H000000&\\1c&H%s&}",
                cx, cy, opts.button_font, round(opts.button_font_size * sc), opts.text_color))
            ass:append(text)

            if ass.text ~= ui.last_ass then
                ui.overlay.res_x, ui.overlay.res_y, ui.overlay.z = ui.display_w, ui.display_h, 2000
                ui.overlay.data = ass.text
                ui.overlay:update()
                ui.last_ass = ass.text
            end
        end

        function ui.is_our_chapters(ch_list)
            return ui.last_chapters ~= nil and same_chapters(ch_list, ui.last_chapters)
        end

        function ui.publish_markers(seg_list, orig_chapters, duration, force, restore_chapters)
            local out = {}
            if opts.show_colored_segments then
                for _, s in ipairs(seg_list or {}) do
                    out[#out + 1] = { start = s.start_sec, ["end"] = s.end_sec, kind = s.type }
                end
            end
            local cur = mp.get_property_native("user-data/jumpskip/segments")
            if force or not same_markers(cur, out) then
                pcall(mp.set_property_native, "user-data/jumpskip/segments", out)
            end

            if opts.show_colored_segments and #(seg_list or {}) > 0 then
                local merged = build_uosc_chapters(orig_chapters, seg_list, duration)
                if merged then
                    if force or not same_chapters(ui.last_chapters, merged) then
                        ui.last_chapters, ui.injected_chapters = merged, true
                        pcall(mp.set_property_native, "chapter-list", merged)
                    end
                    return
                end
            end
            if restore_chapters and ui.injected_chapters and orig_chapters then
                ui.last_chapters, ui.injected_chapters = orig_chapters, false
                pcall(mp.set_property_native, "chapter-list", orig_chapters)
            elseif not restore_chapters then
                ui.last_chapters, ui.injected_chapters = nil, false
            end
        end

        return ui
    end

    return M
end)()

-- ============================================================================
-- 7. Main Lifecycle, Pipeline, Countdown & Undo Skip
-- ============================================================================
do
    local opts = {
        enabled                        = true,
        disk_cache                     = true,
        cache_ttl_days                 = 7,
        auto_skip                      = false,
        auto_skip_countdown            = 0,
        autoskip_types                 = "",
        skip_button_timeout            = 5,
        undo_timeout                   = 30,   -- seconds Ctrl+z stays available after a skip (0 = forever)
        filter_directories             = "",

        skip_intro                     = true,
        skip_recap                     = true,
        skip_outro                     = true,
        skip_preview                   = true,
        skip_post_credits              = false,

        -- Provider priority lists (supported: theintrodb, introdb, skipdb, aniskip, sponsorblock)
        provider_priority_tvshow       = "theintrodb,introdb,skipdb",
        provider_priority_movie        = "theintrodb,introdb,skipdb",
        provider_priority_anime        = "",
        merge_providers                = true,
        request_timeout                = 15,

        -- SponsorBlock (YouTube fast-path skips Cinemeta/TV providers automatically)
        sponsorblock_enabled           = true,
        sponsorblock_server            = "https://sponsor.ajay.app/api/skipSegments",
        sponsorblock_categories        = "sponsor,intro,preview",
        sponsorblock_autoskip          = true,

        -- AniSkip tuning
        anime_episode_numbering        = "tvdb",
        aniskip_duration_tolerance     = 15,

        -- Optional API keys (passed via curl -K, never in process argv)
        theintrodb_api_key             = "",
        introdb_api_key                = "",
        skipdb_api_key                 = "",
        tmdb_api_key                   = "",

        -- Timing & chapters
        min_segment_duration           = 3.0,
        start_offset                   = 0.0,
        end_offset                     = 0.0,
        outro_end_gap                  = 5.0,
        chapter_skip_enabled           = true,
        chapter_skip_intro             = true,
        chapter_skip_outro             = true,
        chapter_skip_recap             = true,
        chapter_skip_preview           = true,
        chapter_skip_keywords_intro    = "intro,introduction,opening,op,theme,title sequence",
        chapter_skip_keywords_outro    = "ed,ending,outro,credits,end credits,closing",
        chapter_skip_keywords_recap    = "recap,previously",
        chapter_skip_keywords_preview  = "preview,next episode",
        chapter_skip_min_duration      = 10.0,
        chapter_skip_max_duration      = 600.0,
        chapter_skip_overlap_threshold = 0.5,

        -- UI & markers
        show_colored_segments          = true,
        button_position                = "bottom-right",
        button_margin_x                = 60,
        button_margin_y                = 100,
        button_width                   = 220,
        button_height                  = 56,
        button_font_size               = 24,
        button_font                    = "mpv-osd",
        button_color_by_segment        = true,
        accent_color                   = "5ba3f0",
        bg_color                       = "0A0A0A",
        text_color                     = "FFFFFF",
        show_osd_message               = true,
        osd_message_duration           = 2.5,
        debug_mode                     = false,
    }
    options.read_options(opts, "jumpskip")

    cache.enabled = opts.disk_cache
    cache.ttl_seconds = math.max(0, (tonumber(opts.cache_ttl_days) or 7) * 86400)

    local autoskip_set, autoskip_explicit = {}, false
    for t in tostring(opts.autoskip_types or ""):gmatch("[^,%s]+") do
        autoskip_set[t:lower()] = true
        autoskip_explicit = true
    end

    local state = {
        file_id         = 0,
        query_ctx       = nil,
        media_info      = nil,
        duration        = 0,
        orig_chapters   = {},
        raw_segments    = {},
        segments        = {},
        segments_loaded = false,
        active_seg      = nil,
        countdown_left  = nil,
        countdown_tick  = nil,
        countdown_timer = nil,
        hide_timer      = nil,
        paused          = false,
        last_time       = nil,
        last_skip       = nil,
        undo_guard      = nil,  -- { seg, at }: segment the user just un-skipped; never re-armed while inside it
        provider_idx    = {},
    }

    local ui

    -- ---------------------------------------------------------------- helpers
    local function parse_csv(str)
        local out = {}
        for item in tostring(str or ""):gmatch("[^,%s]+") do
            out[#out + 1] = item:lower()
        end
        return out
    end

    local function is_directory_allowed(path)
        if not opts.filter_directories or opts.filter_directories:match("^%s*$") then return true end
        if not path or path == "" or parser.is_url(path) then return true end
        local norm = path:gsub("\\", "/"):lower()
        local dir = norm:match("^(.*)/[^/]*$") or ""
        local parent = dir:match("([^/]+)$") or ""
        local wrapped = "/" .. dir:gsub("^/+", ""):gsub("/+$", "") .. "/"
        local inc, exc = {}, {}
        for entry in opts.filter_directories:gmatch("[^,]+") do
            local raw = entry:match("^%s*(.-)%s*$")
            if raw ~= "" then
                local is_exc = raw:find("%*") ~= nil
                local is_frag = raw:find("[\\/]") ~= nil
                local clean = raw:gsub("%*", ""):gsub("^[\\/]+", ""):gsub("\\", "/"):gsub("/+$", ""):lower()
                if clean ~= "" then
                    local rule = { frag = is_frag, pat = clean }
                    if is_exc then exc[#exc + 1] = rule else inc[#inc + 1] = rule end
                end
            end
        end
        local function hit(r)
            return r.frag and (wrapped:find("/" .. r.pat .. "/", 1, true) ~= nil) or (parent == r.pat)
        end
        for _, r in ipairs(exc) do if hit(r) then return false end end
        if #inc == 0 then return true end
        for _, r in ipairs(inc) do if hit(r) then return true end end
        return false
    end

    local function should_autoskip(seg)
        if seg.provider == "SponsorBlock" or seg.provider == "SponsorBlock (Chapter)" then
            return opts.sponsorblock_autoskip
        end
        -- auto_skip is the master switch; autoskip_types only narrows which types it applies to.
        if not opts.auto_skip then return false end
        if autoskip_explicit then return autoskip_set[seg.type] == true end
        return true
    end

    local function stop_timers()
        if state.countdown_timer then state.countdown_timer:kill(); state.countdown_timer = nil end
        if state.hide_timer then state.hide_timer:kill(); state.hide_timer = nil end
        state.countdown_left = nil
        state.countdown_tick = nil
    end

    local function clear_active()
        stop_timers()
        state.active_seg = nil
        ui.hide()
    end

    -- Providers apply skip_* filters, merge_providers, and offsets before caching, so the key tracks them.
    local function cache_config_tag()
        local t = {}
        for _, k in ipairs({ "intro", "recap", "outro", "preview", "post_credits" }) do
            t[#t + 1] = opts["skip_" .. k] and "1" or "0"
        end
        return string.format("%s:m%d:%.2f:%.2f:%.2f", table.concat(t),
            opts.merge_providers and 1 or 0, opts.start_offset, opts.end_offset, opts.min_segment_duration)
    end

    local function segment_cache_key(info, duration, provs)
        local ctag = cache_config_tag()
        if info.youtube_id and opts.sponsorblock_enabled then
            return string.format("yt:%s:%s:%.2f:%.2f:%.2f", info.youtube_id,
                tostring(opts.sponsorblock_categories or ""), opts.start_offset, opts.end_offset, opts.min_segment_duration)
        end
        local id = info.imdb_id or (info.tmdb_id and ("tmdb:" .. info.tmdb_id))
            or (info.tvdb_id and ("tvdb:" .. info.tvdb_id))
            or (info.mal_id and ("mal:" .. info.mal_id))
            or (info.title and parser.canonical_title(info.title))
        if not id then return nil end
        local bucket = math.floor((duration or 0) / 30)
        local ptag = table.concat(provs or {}, ",") .. ":" .. ctag
        if info.is_tv then
            return string.format("tv:%s:s%de%d:d%d:%s", tostring(id), info.season or 0, info.episode or 0, bucket, ptag)
        end
        return string.format("mv:%s:%s:d%d:%s", tostring(id), tostring(info.year or ""), bucket, ptag)
    end

    -- ---------------------------------------------------------------- skip & undo actions
    local function perform_skip(is_auto)
        if not opts.enabled or not state.active_seg then return end
        local seg = state.active_seg
        local cur_pos = mp.get_property_number("time-pos") or seg.start_sec
        if not segments.finite(seg.end_sec) or seg.end_sec <= 0 then return end

        state.last_skip = { from = cur_pos, seg = seg, at = mp.get_time() }
        seg.skipped = true
        clear_active()

        -- Add tiny epsilon so mpv lands cleanly past the segment boundary without re-triggering.
        mp.commandv("seek", seg.end_sec + 0.02, "absolute", "exact")
        local action = is_auto and "Auto-skipped" or "Skipped"
        msg.info(string.format("%s %s (%.2fs -> %.2fs) [%s]", action, seg.label, cur_pos, seg.end_sec, seg.provider))
        if opts.show_osd_message then
            mp.osd_message(action .. " " .. seg.label .. "  (undo available)", opts.osd_message_duration)
        end
    end

    local function undo_skip()
        local last = state.last_skip
        if last and opts.undo_timeout > 0 and (mp.get_time() - last.at) > opts.undo_timeout then
            state.last_skip, last = nil, nil
        end
        if not last then
            mp.osd_message("JumpSkip: nothing to undo", 1.5)
            return
        end
        -- Keep segment marked skipped and guard it, so the backward seek below cannot re-arm it.
        if last.seg then
            last.seg.skipped = true
            state.undo_guard = { seg = last.seg, at = mp.get_time(), entered = false }
        end
        state.last_skip = nil
        clear_active()
        mp.commandv("seek", math.max(0, last.from), "absolute", "exact")
        mp.osd_message("Undo skip -> " .. segments.format_hms(last.from), 2.0)
    end

    -- ---------------------------------------------------------------- playback monitor
    local function check_position(pos)
        if not opts.enabled or not pos or not state.segments_loaded then return end

        -- Wait until the undo seek actually lands inside the segment before arming guard release,
        -- so slow network seeks (>0.5s) cannot drop the guard early and trigger a re-skip loop.
        local guard = state.undo_guard
        if guard then
            local inside = (pos >= guard.seg.start_sec - 0.5 and pos < guard.seg.end_sec)
            if not guard.entered then
                if inside then
                    guard.entered = true
                elseif (mp.get_time() - guard.at) > 15 then
                    state.undo_guard, guard = nil, nil
                end
            elseif not inside then
                state.undo_guard, guard = nil, nil
            end
        end

        -- Seeking backward before a skipped segment re-arms manual/auto skipping for that segment.
        if state.last_time and pos < state.last_time - 1.5 then
            local protected = guard and guard.seg
            for _, seg in ipairs(state.segments) do
                if seg.skipped and seg ~= protected and pos < seg.end_sec then
                    seg.skipped = false
                end
            end
        end
        state.last_time = pos

        local matched = nil
        for _, seg in ipairs(state.segments) do
            if not seg.skipped and pos >= seg.start_sec and pos < (seg.end_sec - 0.2) then
                matched = seg
                break
            end
        end

        if matched then
            if state.active_seg ~= matched then
                stop_timers()
                state.active_seg = matched
                if should_autoskip(matched) then
                    if opts.auto_skip_countdown > 0 then
                        state.countdown_left = opts.auto_skip_countdown
                        state.countdown_tick = mp.get_time()
                        ui.render_button(matched, state.countdown_left, state.paused)
                        state.countdown_timer = mp.add_periodic_timer(0.25, function()
                            if not state.active_seg then stop_timers(); return end
                            local now = mp.get_time()
                            local dt = now - (state.countdown_tick or now)
                            state.countdown_tick = now
                            -- Freeze countdown while playback is paused.
                            if not state.paused then
                                state.countdown_left = state.countdown_left - dt
                            end
                            if state.countdown_left <= 0 then
                                perform_skip(true)
                            else
                                ui.render_button(state.active_seg, state.countdown_left, state.paused)
                            end
                        end)
                    else
                        perform_skip(true)
                    end
                else
                    ui.render_button(matched, nil, state.paused)
                    if opts.skip_button_timeout > 0 then
                        state.hide_timer = mp.add_timeout(opts.skip_button_timeout, function()
                            state.hide_timer = nil
                            ui.hide()
                        end)
                    end
                end
            end
        elseif state.active_seg then
            clear_active()
        end
    end

    -- ---------------------------------------------------------------- provider pipeline
    local function active_providers(info)
        if info.youtube_id and opts.sponsorblock_enabled then
            return "youtube", { "sponsorblock" }
        end
        local media_type = (opts.provider_priority_anime ~= "" and info.anime) and "anime"
            or (info.is_tv and "tvshow" or "movie")
        local list = parse_csv(opts["provider_priority_" .. media_type])
        if media_type == "tvshow" and opts.provider_priority_anime ~= "" and info.source_season_missing then
            list = parse_csv(opts.provider_priority_anime)
            media_type = "anime"
        end
        local override = state.provider_idx[media_type]
        if override and list[override] then return media_type, { list[override] } end
        return media_type, list
    end

    local function finalize_segments(raw_segs, info, duration, cache_key, save_cache)
        state.raw_segments = raw_segs or {}
        local final = {}
        for _, s in ipairs(state.raw_segments) do
            local copy = segments.copy(s)
            copy.skipped = false
            final[#final + 1] = copy
        end
        if opts.chapter_skip_enabled then
            for _, cs in ipairs(segments.detect_chapters(state.orig_chapters, duration, final, info, opts)) do
                final[#final + 1] = cs
            end
        end
        segments.fill_outro_gap(final, duration, opts.outro_end_gap)
        table.sort(final, function(a, b) return a.start_sec < b.start_sec end)
        state.segments = final
        state.segments_loaded = true
        if save_cache and cache_key then
            -- Cache empty results for only 6 hours so newly submitted timestamps are picked up quickly.
            local ttl = (#state.raw_segments > 0) and nil or (6 * 3600)
            cache.set("segments", cache_key, state.raw_segments, ttl)
        end
        ui.publish_markers(final, state.orig_chapters, duration, false, true)
        msg.info(string.format("JumpSkip ready: %d segment(s) loaded", #final))
        check_position(mp.get_property_number("time-pos"))
    end

    local function try_cache(key, info, dur)
        if not key then return false end
        local cached = cache.get("segments", key)
        if type(cached) ~= "table" then return false end
        msg.info("JumpSkip disk cache hit: " .. key)
        finalize_segments(cached, info, dur, key, false)
        return true
    end

    local function run_pipeline(bypass_cache)
        if not opts.enabled or not state.media_info then return end
        http.cancel(state.query_ctx)
        clear_active()
        local fid, info, dur = state.file_id, state.media_info, state.duration
        local ctx = { duration = dur, debug = opts.debug_mode, cancelled = false }
        state.query_ctx = ctx
        state.segments_loaded = false
        state.segments = {}

        local _, provs = active_providers(info)
        local ckey = segment_cache_key(info, dur, provs)
        if not bypass_cache and try_cache(ckey, info, dur) then return end
        if #provs == 0 then finalize_segments({}, info, dur, nil, false); return end

        local function query_all()
            if ctx.cancelled or state.file_id ~= fid then return end
            local results, pending, any_ok = {}, #provs, false

            -- Single completion path, so an unknown provider name can no longer discard other providers' results.
            local function finish_one()
                pending = pending - 1
                if pending > 0 then return end
                local merged = {}
                for i = 1, #provs do
                    local r = results[i]
                    if r and r.ok and #r.segs > 0 then
                        merged = segments.merge(merged, r.segs, opts.min_segment_duration)
                        if not opts.merge_providers then break end
                    end
                end
                finalize_segments(merged, info, dur, segment_cache_key(info, dur, provs), any_ok)
            end

            for idx, name in ipairs(provs) do
                local fn = providers.registry[name]
                if not fn then
                    msg.warn("JumpSkip: unknown provider '" .. name .. "' in provider_priority list (ignored)")
                    results[idx] = { ok = false, segs = {} }
                    finish_one()
                else
                    fn(info, opts, function(ok, segs, err)
                        if ctx.cancelled or state.file_id ~= fid then return end
                        results[idx] = { ok = ok, segs = ok and segs or {} }
                        if ok then any_ok = true
                        elseif opts.debug_mode then msg.info("Provider " .. name .. ": " .. tostring(err)) end
                        finish_one()
                    end, ctx)
                end
            end
        end

        -- YouTube videos skip Cinemeta/TMDb title lookup completely.
        if info.youtube_id and opts.sponsorblock_enabled then query_all(); return end

        local has_aniskip = false
        for _, name in ipairs(provs) do
            if name == "aniskip" then has_aniskip = true; break end
        end

        providers.resolve_title(info, opts, function(found)
            if ctx.cancelled or state.file_id ~= fid then return end
            if not found and not has_aniskip then finalize_segments({}, info, dur, nil, false); return end
            -- Re-check cache under the resolved-ID key for files without embedded IDs.
            local rkey = segment_cache_key(info, dur, provs)
            if not bypass_cache and rkey ~= ckey and try_cache(rkey, info, dur) then return end
            query_all()
        end, ctx)
    end

    -- ---------------------------------------------------------------- lifecycle & controls
    local function reset_state(force_markers)
        http.cancel(state.query_ctx)
        state.query_ctx = nil
        state.file_id = state.file_id + 1
        state.media_info = nil
        state.duration = 0
        state.orig_chapters = {}
        state.raw_segments = {}
        state.segments = {}
        state.segments_loaded = false
        state.last_time = nil
        state.last_skip = nil
        state.undo_guard = nil
        clear_active()
        ui.publish_markers({}, nil, 0, force_markers, false)
    end

    local function on_file_loaded()
        reset_state(false)
        local path = mp.get_property("path") or ""
        if not opts.enabled or not is_directory_allowed(path) then return end
        local filename = mp.get_property("filename") or ""
        local title = mp.get_property("media-title") or ""
        local metadata = mp.get_property_native("metadata") or {}
        local headers = mp.get_property("http-header-fields") or ""
        local referer = headers:match("[Rr]eferer:%s*([^,\r\n]+)") or ""

        state.duration = mp.get_property_number("duration") or 0
        state.orig_chapters = mp.get_property_native("chapter-list") or {}
        state.media_info = parser.extract(path, filename, title, metadata, referer)
        run_pipeline(false)
    end

    local function toggle_enabled()
        opts.enabled = not opts.enabled
        if not opts.enabled then
            -- Cancel in-flight lookups so a late reply can't publish markers while JumpSkip is OFF.
            http.cancel(state.query_ctx)
            state.query_ctx = nil
            state.segments = {}
            state.segments_loaded = false
            clear_active()
            ui.publish_markers({}, state.orig_chapters, 0, true, true)
            mp.osd_message("JumpSkip: OFF", 2.0)
        else
            mp.osd_message("JumpSkip: ON", 2.0)
            if state.media_info then run_pipeline(false) else on_file_loaded() end
        end
    end

    local function cycle_provider()
        if not state.media_info then return end
        local mtype = active_providers(state.media_info)
        if mtype == "youtube" then
            mp.osd_message("JumpSkip: YouTube uses SponsorBlock", 2.0)
            return
        end
        local list = parse_csv(opts["provider_priority_" .. mtype])
        if #list <= 1 then return end
        local cur = ((state.provider_idx[mtype] or 0) + 1) % (#list + 1)
        state.provider_idx[mtype] = cur > 0 and cur or nil
        local label = cur == 0 and ("Auto (" .. table.concat(list, " > ") .. ")") or list[cur]
        mp.osd_message("JumpSkip provider: " .. label, 2.5)
        run_pipeline(true)
    end

    ui = ui_mod.new(opts, function() perform_skip(false) end)

    mp.observe_property("time-pos", "number", function(_, pos) check_position(pos) end)
    mp.observe_property("pause", "bool", function(_, is_paused)
        state.paused = is_paused == true
        state.countdown_tick = mp.get_time()
        if state.active_seg and state.countdown_left then
            ui.render_button(state.active_seg, state.countdown_left, state.paused)
        end
    end)
    -- Streams can report duration only after file-loaded; chapters, outro gaps and AniSkip all need it.
    mp.observe_property("duration", "number", function(_, new_dur)
        if not opts.enabled or not state.media_info then return end
        if (state.duration or 0) <= 0 and new_dur and new_dur > 0 then
            state.duration = new_dur
            run_pipeline(false)
        end
    end)
    -- Streams (e.g. yt-dlp) may populate chapters after a fast cache hit; ignore our own uosc injections.
    mp.observe_property("chapter-list", "native", function(_, new_chapters)
        if not state.media_info or type(new_chapters) ~= "table" then return end
        if ui.is_our_chapters(new_chapters) then return end
        state.orig_chapters = new_chapters
        if opts.enabled and state.segments_loaded then
            finalize_segments(state.raw_segments, state.media_info, state.duration, nil, false)
        end
    end)
    mp.observe_property("osd-dimensions", "native", function(_, dim)
        if dim then
            ui.set_dimensions(dim.w, dim.h)
            if ui.visible and state.active_seg then
                ui.render_button(state.active_seg, state.countdown_left, state.paused)
            end
        end
    end)

    -- Register named bindings with nil default key so input.conf stays the single source of truth.
    mp.add_key_binding(nil, "jumpskip", function() perform_skip(false) end)
    mp.add_key_binding(nil, "jumpskip_toggle", toggle_enabled)
    mp.add_key_binding(nil, "jumpskip_cycle_provider", cycle_provider)
    mp.add_key_binding(nil, "jumpskip_undo", undo_skip)

    mp.register_event("file-loaded", on_file_loaded)
    mp.register_event("end-file", function() reset_state(false) end)
    mp.register_event("shutdown", function()
        reset_state(true)
        http.cleanup()
    end)
end
