-- async.lua - single-job non-blocking coroutine runner for mpv subprocesses and timers.

local mp, msg = require "mp", require "mp.msg"
local unpack = unpack or table.unpack

local M = {}
local job, current_cmd, current_timer, on_finish, cancelled = nil, nil, nil, nil, false

local function resume(my_job, ...)
    -- Ignore late callbacks from an already finished or aborted job.
    if my_job ~= job then return end
    local ok, err = coroutine.resume(my_job.co, ...)
    if coroutine.status(my_job.co) == "dead" then
        job, current_cmd, current_timer = nil, nil, nil
        local e = (not ok) and tostring(err) or nil
        if e and e ~= "cancelled" then msg.error(e) end
        if on_finish then on_finish(my_job.name, e, my_job.silent) end
    end
end

local function check_cancel()
    if cancelled then error("cancelled", 0) end
end

function M.set_finish_handler(fn) on_finish = fn end
function M.busy() return job ~= nil end
function M.name() return job and job.name or nil end

function M.start(name, fn)
    if job then return false end
    cancelled = false
    local my_job = { co = coroutine.create(fn), name = name }
    job = my_job
    resume(my_job)
    return true
end

-- Abort running subprocess or wake a sleeping timer immediately so cancel never hangs "Busy".
function M.cancel(silent)
    if not job then return false end
    cancelled, job.silent = true, silent
    if current_cmd then
        pcall(mp.abort_async_command, current_cmd)
    elseif current_timer then
        current_timer:kill()
        current_timer = nil
        resume(job)
    end
    return true
end

function M.run(args)
    check_cancel()
    local my_job = job
    current_cmd = mp.command_native_async({
        name = "subprocess", args = args, capture_stdout = true, capture_stderr = true, playback_only = false,
    }, function(success, res, err)
        if my_job == job then current_cmd = nil end
        resume(my_job, success, res, err)
    end)
    local success, res = coroutine.yield()
    check_cancel()
    res = res or {}
    res.stdout, res.stderr = res.stdout or "", res.stderr or ""
    return (success and res.status == 0), res
end

function M.sleep(seconds)
    check_cancel()
    local my_job = job
    current_timer = mp.add_timeout(seconds, function()
        if my_job == job then current_timer = nil end
        resume(my_job)
    end)
    coroutine.yield()
    check_cancel()
end

local function pack(...) return { n = select("#", ...), ... } end

-- Guarantee cleanup runs even when cancelled (error("cancelled")) or an error is thrown.
-- Preserve nil holes (e.g. return nil, err, reason) via select("#") since #t stops at nil in LuaJIT.
function M.with_cleanup(cleanup, body)
    local results = pack(pcall(body))
    pcall(cleanup)
    if not results[1] then error(results[2], 0) end
    return unpack(results, 2, results.n)
end

function M.is_offline(status) return status == 6 or status == 7 or status == 28 end

function M.curl_err(res)
    local e = ((res.stderr or ""):gsub("^%s+", ""):gsub("%s+$", "")):gsub("^curl: %(%d+%) ", "")
    return e ~= "" and e or ("curl failed (" .. tostring(res.status) .. ")")
end

return M
