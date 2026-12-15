
--// SeoulV4 Loader v4
--// Core-compatible / Cached / Parallel / Offline Fallback

--==================================================
-- Configuration
--==================================================

local REPO = "kEn840525/SeoulV4"
local BRANCH = "main"

local RAW_BASE = ("https://raw.githubusercontent.com/%s/%s/"):format(REPO, BRANCH)
local API_BASE = ("https://api.github.com/repos/%s"):format(REPO)

local HttpService = game:GetService("HttpService")

-- Core.lua uses _G.SeoulV4
local ENV = _G

local _spawn = (task and task.spawn) or spawn
local _wait = (task and task.wait) or wait

local function nowMs()
    return DateTime.now().UnixTimestampMillis
end

--==================================================
-- Cache Configuration
--==================================================

local CACHE_PREFIX = "seoulv4_"
local CACHE_INDEX = CACHE_PREFIX .. "index.json"

local function cachePath(sha)
    return CACHE_PREFIX .. sha .. ".lua"
end

local hasFS =
    type(writefile) == "function"
    and type(readfile) == "function"
    and type(isfile) == "function"

local cache = {
    treeSha = nil,
    files = {},
    mem = {}
}

--==================================================
-- Cache System
--==================================================

local function loadIndex()
    if not hasFS or not isfile(CACHE_INDEX) then
        return
    end

    local ok, content = pcall(readfile, CACHE_INDEX)

    if not ok or not content or content == "" then
        return
    end

    local ok2, decoded = pcall(function()
        return HttpService:JSONDecode(content)
    end)

    if ok2 and type(decoded) == "table" then
        cache.treeSha = decoded.treeSha

        if type(decoded.files) == "table" then
            cache.files = decoded.files
        end
    end
end

local function saveIndex()
    if not hasFS then
        return
    end

    local ok, encoded = pcall(function()
        return HttpService:JSONEncode({
            treeSha = cache.treeSha,
            files = cache.files
        })
    end)

    if ok then
        pcall(writefile, CACHE_INDEX, encoded)
    end
end

local function cacheRead(sha)
    if cache.mem[sha] then
        return cache.mem[sha]
    end

    if hasFS and isfile(cachePath(sha)) then
        local ok, content = pcall(readfile, cachePath(sha))

        if ok and content and content ~= "" then
            cache.mem[sha] = content
            return content
        end
    end

    return nil
end

local function cacheWrite(sha, content)
    cache.mem[sha] = content

    if hasFS then
        pcall(writefile, cachePath(sha), content)
    end
end

--==================================================
-- HTTP Utilities
--==================================================

local function nonce()
    local ok, guid = pcall(function()
        return HttpService:GenerateGUID(false)
    end)

    if ok and type(guid) == "string" then
        return guid
    end

    return tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
end

local function snip(s, n)
    s = tostring(s or "")
    n = n or 80

    if #s > n then
        return s:sub(1, n) .. "..."
    end

    return s
end

local function httpGet(url)
    local ok, body = pcall(game.HttpGet, game, url)

    if not ok then
        error(
            "[SeoulV4] HTTP failed: "
            .. snip(body)
            .. " :: "
            .. url,
            0
        )
    end

    return body
end

local function fetchRaw(path)
    return httpGet(
        RAW_BASE .. path .. "?v=" .. nonce()
    )
end

--==================================================
-- GitHub Tree
--==================================================

local function fetchTree()
    local body = httpGet(
        API_BASE
        .. "/git/trees/"
        .. BRANCH
        .. "?recursive=1&v="
        .. nonce()
    )

    local ok, decoded = pcall(function()
        return HttpService:JSONDecode(body)
    end)

    if ok and type(decoded) == "table" then
        if decoded.tree then
            return decoded.tree, decoded.sha
        end

        if decoded.message then
            error(
                "[SeoulV4] GitHub API: "
                .. tostring(decoded.message),
                0
            )
        end
    end

    error(
        "[SeoulV4] Tree parsing failed: "
        .. snip(body, 160),
        0
    )
end

--==================================================
-- Offline Cache Fallback
--==================================================

local function pseudoTreeFromCache()
    local pseudo = {}

    for path, sha in pairs(cache.files) do
        table.insert(pseudo, {
            path = path,
            sha = sha,
            type = "blob"
        })
    end

    return pseudo
end

--==================================================
-- File Classification
--==================================================

local function classify(tree)
    local core = {}
    local modules = {}
    local shas = {}

    for _, entry in ipairs(tree) do
        if entry.type == "blob" and entry.path then

            if entry.path:match("^src/modules/.+%.lua$") then
                table.insert(modules, entry.path)

            elseif entry.path:match("^src/[^/]+%.lua$") then
                table.insert(core, entry.path)
            end

            shas[entry.path] = entry.sha
        end
    end

    -- Core must execute first.
    table.sort(core, function(a, b)
        local order = {
            ["src/core.lua"] = 1,
            ["src/draw.lua"] = 2,
            ["src/gui.lua"] = 3
        }

        local oa = order[a] or 100
        local ob = order[b] or 100

        if oa ~= ob then
            return oa < ob
        end

        return a < b
    end)

    table.sort(modules)

    return core, modules, shas
end

--==================================================
-- Parallel Fetch
--==================================================

local function fetchAll(paths, shas)
    local results = {}
    local toFetch = {}

    for _, path in ipairs(paths) do
        local sha = shas[path]
        local cached = sha and cacheRead(sha)

        if cached then
            results[path] = {
                ok = true,
                src = cached,
                cached = true
            }
        else
            table.insert(toFetch, path)
        end
    end

    if #toFetch == 0 then
        return results
    end

    local pending = #toFetch

    for _, path in ipairs(toFetch) do
        _spawn(function()
            local ok, src = pcall(fetchRaw, path)

            results[path] = {
                ok = ok,
                src = src
            }

            if ok and shas[path] then
                cacheWrite(shas[path], src)
            end

            pending = pending - 1
        end)
    end

    local deadline = nowMs() + 60000

    while pending > 0 do
        if nowMs() > deadline then
            for _, path in ipairs(toFetch) do
                if not results[path] then
                    results[path] = {
                        ok = false,
                        src = "timeout"
                    }
                end
            end

            break
        end

        _wait()
    end

    return results
end

--==================================================
-- Compiler
--==================================================

local function compile(src, name)
    local fn, err = loadstring(src, "=" .. name)

    if not fn then
        error(
            "[SeoulV4] Compile failed "
            .. name
            .. ": "
            .. tostring(err),
            0
        )
    end

    return fn
end

--==================================================
-- Boot Initialization
--==================================================

loadIndex()

-- Shutdown Previous Instance

if ENV.SeoulV4 and ENV.SeoulV4.Shutdown then
    pcall(ENV.SeoulV4.Shutdown)
end

ENV.SeoulV4 = nil

--==================================================
-- 1. Fetch Tree
--==================================================

local tree, treeSha

do
    local ok, t, s = pcall(fetchTree)

    if ok then
        tree = t
        treeSha = s

    elseif next(cache.files) then
        tree = pseudoTreeFromCache()
        treeSha = cache.treeSha

    else
        error(
            "[SeoulV4] Tree fetch failed, no cache: "
            .. snip(t, 200),
            0
        )
    end
end

--==================================================
-- 2. Classify Files
--==================================================

local coreFiles, moduleFiles, shas = classify(tree)

if #coreFiles == 0 then
    error(
        "[SeoulV4] No core files found.",
        0
    )
end

if not shas["src/core.lua"] then
    error(
        "[SeoulV4] src/core.lua missing.",
        0
    )
end

--==================================================
-- 3. Load Core Files
--==================================================

do
    local coreResults = fetchAll(coreFiles, shas)

    for _, path in ipairs(coreFiles) do
        local result = coreResults[path]

        if not result or not result.ok then
            error(
                ("[SeoulV4] Core load failed %s: %s"):format(
                    path,
                    snip(result and result.src, 160)
                ),
                0
            )
        end

        local fn = compile(result.src, path)

        local ok, err = pcall(fn)

        if not ok then
            error(
                ("[SeoulV4] Core execution failed %s: %s"):format(
                    path,
                    tostring(err)
                ),
                0
            )
        end

        -- Core must expose the shared instance.
        if path == "src/core.lua" then
            if type(ENV.SeoulV4) ~= "table" then
                error(
                    "[SeoulV4] core.lua did not expose _G.SeoulV4",
                    0
                )
            end
        end
    end
end

--==================================================
-- 4. Get Core Instance
--==================================================

local S = ENV.SeoulV4

if type(S) ~= "table" or type(S.LoadModule) ~= "function" then
    error(
        "[SeoulV4] Core LoadModule unavailable.",
        0
    )
end

--==================================================
-- 5. Notification Helpers
--==================================================

local function notifyError(tag, msg)
    if S.Notify and S.Notify.Error then
        pcall(S.Notify.Error, tag, msg)
    end

    print(
        ("[SeoulV4/%s] %s"):format(
            tag,
            tostring(msg)
        )
    )
end

local function notifyInfo(tag, msg)
    if S.Notify and S.Notify.Info then
        pcall(S.Notify.Info, tag, msg)
    end

    print(
        ("[SeoulV4/%s] %s"):format(
            tag,
            tostring(msg)
        )
    )
end

--==================================================
-- 6. Start Core / GUI
--==================================================

if type(S.Start) == "function" then
    local ok, err = pcall(S.Start)

    if not ok then
        notifyError("start", err)
    end
end

--==================================================
-- 7. Register Modules
--==================================================

local function registerAll(files, fileShas)
    local results = fetchAll(files, fileShas)

    local okCount = 0
    local failCount = 0

    for _, path in ipairs(files) do
        local result = results[path]

        if not result or not result.ok then
            failCount = failCount + 1

            notifyError(
                "module-fetch",
                ("%s :: %s"):format(
                    path,
                    snip(result and result.src, 160)
                )
            )

        else
            local callOk, record = pcall(
                S.LoadModule,
                path,
                result.src
            )

            -- Core.LoadModule returns a record even on
            -- compile/load/contract failure.
            if callOk
                and type(record) == "table"
                and type(record.Module) == "table"
            then
                okCount = okCount + 1
            else
                failCount = failCount + 1

                local reason = callOk
                    and (
                        type(record) == "table"
                        and record.LastError
                        and record.LastError.message
                        or "Module registration failed"
                    )
                    or tostring(record)

                notifyError(
                    "module-load",
                    ("%s :: %s"):format(
                        path,
                        snip(reason, 200)
                    )
                )
            end
        end
    end

    return okCount, failCount
end

local okCount, failCount = registerAll(
    moduleFiles,
    shas
)

--==================================================
-- 8. Save Cache Index
--==================================================

if failCount == 0 then
    cache.treeSha = treeSha
end

cache.files = shas

saveIndex()

--==================================================
-- 9. Refresh GUI
--==================================================

if S.Gui and type(S.Gui.Refresh) == "function" then
    pcall(S.Gui.Refresh)
end

notifyInfo(
    "load",
    ("%d core, %d modules ok, %d fail"):format(
        #coreFiles,
        okCount,
        failCount
    )
)

--==================================================
-- 10. Reload System
--==================================================

local refetching = false

function S.Refetch()
    if refetching then
        return
    end

    refetching = true

    local t0 = nowMs()

    local ok, err = xpcall(function()

        -- Fetch Updated Tree

        local newTree, newSha = fetchTree()

        local _, newModules, newShas = classify(newTree)

        -- Reset Existing Modules

        if type(S.ResetModules) == "function" then
            S.ResetModules()
        end

        -- Register Updated Modules

        local okc, failc = registerAll(
            newModules,
            newShas
        )

        -- Update Cache

        if failc == 0 then
            cache.treeSha = newSha
        end

        cache.files = newShas

        saveIndex()

        -- Refresh GUI

        if S.Gui and type(S.Gui.Refresh) == "function" then
            pcall(S.Gui.Refresh)
        end

        notifyInfo(
            "reload",
            ("%d ok, %d fail, %dms"):format(
                okc,
                failc,
                nowMs() - t0
            )
        )

    end, function(e)
        if debug and debug.traceback then
            return debug.traceback(tostring(e))
        end

        return tostring(e)
    end)

    refetching = false

    if not ok then
        notifyError(
            "reload-failed",
            snip(err, 300)
        )
    end
end

--==================================================
-- End
--==================================================
