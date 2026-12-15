-- SeoulV4 loader v3 — cached, parallel, offline-fallback
-- FILL: 레포와 브랜치.
local REPO   = "YOUR_USER/SeoulV4"
local BRANCH = "main"

local RAW_BASE = ("https://raw.githubusercontent.com/%s/%s/"):format(REPO, BRANCH)
local API_BASE = ("https://api.github.com/repos/%s"):format(REPO)

local HttpService = game:GetService("HttpService")
local _spawn = (task and task.spawn) or spawn
local _wait  = (task and task.wait)  or wait

local function nowMs() return DateTime.now().UnixTimestampMillis end

local CACHE_PREFIX = "seoulv4_"
local CACHE_INDEX  = CACHE_PREFIX .. "index.json"
local function cachePath(sha) return CACHE_PREFIX .. sha .. ".lua" end

local hasFS = (type(writefile) == "function")
          and (type(readfile)  == "function")
          and (type(isfile)    == "function")

-- ===== Cache =====
local cache = { treeSha = nil, files = {}, mem = {} }

local function loadIndex()
    if not hasFS or not isfile(CACHE_INDEX) then return end
    local ok, content = pcall(readfile, CACHE_INDEX)
    if not ok or not content or content == "" then return end
    local ok2, decoded = pcall(function() return HttpService:JSONDecode(content) end)
    if ok2 and type(decoded) == "table" then
        cache.treeSha = decoded.treeSha
        cache.files   = decoded.files or {}
    end
end

local function saveIndex()
    if not hasFS then return end
    local ok, encoded = pcall(function()
        return HttpService:JSONEncode({
            treeSha = cache.treeSha,
            files   = cache.files,
        })
    end)
    if ok then pcall(writefile, CACHE_INDEX, encoded) end
end

local function cacheRead(sha)
    if cache.mem[sha] then return cache.mem[sha] end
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
    if hasFS then pcall(writefile, cachePath(sha), content) end
end

-- ===== HTTP =====
local function nonce()
    local ok, guid = pcall(function() return HttpService:GenerateGUID(false) end)
    if ok and type(guid) == "string" then return guid end
    return tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
end

local function snip(s, n)
    s = tostring(s or ""); n = n or 80
    if #s > n then return s:sub(1, n) .. "…" end
    return s
end

local function httpGet(url)
    local ok, body = pcall(game.HttpGet, game, url)
    if not ok then
        error("[SeoulV4] http 실패: " .. snip(body) .. " :: " .. url, 0)
    end
    return body
end

local function fetchRaw(path)
    return httpGet(RAW_BASE .. path .. "?v=" .. nonce())
end

local function fetchTree()
    local body = httpGet(API_BASE .. "/git/trees/" .. BRANCH .. "?recursive=1&v=" .. nonce())
    local ok, decoded = pcall(function() return HttpService:JSONDecode(body) end)
    if ok and type(decoded) == "table" then
        if decoded.tree then return decoded.tree, decoded.sha end
        if decoded.message then
            error("[SeoulV4] GitHub API: " .. tostring(decoded.message), 0)
        end
    end
    error("[SeoulV4] 트리 파싱 실패: " .. snip(body, 160), 0)
end

-- 오프라인 폴백: 캐시된 파일 매니페스트로 가짜 tree
local function pseudoTreeFromCache()
    local pseudo = {}
    for path, sha in pairs(cache.files) do
        table.insert(pseudo, { path = path, sha = sha, type = "blob" })
    end
    return pseudo
end

-- ===== Classify =====
local function classify(tree)
    local core, modules, shas = {}, {}, {}
    for _, e in ipairs(tree) do
        if e.type == "blob" and e.path then
            if e.path:match("^src/modules/.+%.lua$") then
                table.insert(modules, e.path)
            elseif e.path:match("^src/[^/]+%.lua$") then
                table.insert(core, e.path)
            end
            shas[e.path] = e.sha
        end
    end
    table.sort(core, function(a, b)
        if a == "src/core.lua" then return true end
        if b == "src/core.lua" then return false end
        return a < b
    end)
    table.sort(modules)
    return core, modules, shas
end

-- ===== Parallel fetch with cache =====
local function fetchAll(paths, shas)
    local results = {}
    local toFetch = {}

    for _, path in ipairs(paths) do
        local sha = shas[path]
        local cached = sha and cacheRead(sha)
        if cached then
            results[path] = { ok = true, src = cached, cached = true }
        else
            table.insert(toFetch, path)
        end
    end

    if #toFetch == 0 then return results end

    local pending = #toFetch
    for _, path in ipairs(toFetch) do
        _spawn(function()
            local ok, src = pcall(fetchRaw, path)
            results[path] = { ok = ok, src = src }
            if ok and shas[path] then cacheWrite(shas[path], src) end
            pending = pending - 1
        end)
    end

    local deadline = nowMs() + 60000
    while pending > 0 do
        if nowMs() > deadline then
            for _, path in ipairs(toFetch) do
                if not results[path] then
                    results[path] = { ok = false, src = "timeout" }
                end
            end
            break
        end
        _wait()
    end

    return results
end

-- ===== Compile =====
local function compile(src, name)
    local fn, err = loadstring(src, "=" .. name)
    if not fn then error("[SeoulV4] 컴파일 실패 " .. name .. ": " .. tostring(err), 0) end
    return fn
end

-- ===== Boot =====
loadIndex()

if _G.SeoulV4 and _G.SeoulV4.Shutdown then pcall(_G.SeoulV4.Shutdown) end
_G.SeoulV4 = {}

-- 1. Tree (실패 시 캐시 폴백)
local tree, treeSha
do
    local ok, t, s = pcall(fetchTree)
    if ok then
        tree, treeSha = t, s
    elseif next(cache.files) then
        tree = pseudoTreeFromCache()
        treeSha = cache.treeSha
    else
        error("[SeoulV4] 트리 조회 실패, 캐시 없음: " .. snip(t, 200), 0)
    end
end

local coreFiles, moduleFiles, shas = classify(tree)
if #coreFiles == 0 then
    error("[SeoulV4] 코어 파일 없음. 레포/브랜치 확인", 0)
end

-- 2. Core 로드
do
    local coreResults = fetchAll(coreFiles, shas)
    for _, path in ipairs(coreFiles) do
        local r = coreResults[path]
        if not r or not r.ok then
            error(("[SeoulV4] 코어 로드 실패 %s: %s"):format(path, snip(r and r.src, 160)), 0)
        end
        local fn = compile(r.src, path)
        local ok, err = pcall(fn)
        if not ok then
            error(("[SeoulV4] 코어 실행 실패 %s: %s"):format(path, tostring(err)), 0)
        end
    end
end

local S = _G.SeoulV4
if not S or not S.LoadModule then
    error("[SeoulV4] core.lua가 LoadModule 안 노출함", 0)
end

-- 3. Notify 헬퍼
local function notifyError(tag, msg)
    if S.Notify and S.Notify.Error then pcall(S.Notify.Error, tag, msg) end
    print(("[SeoulV4/%s] %s"):format(tag, tostring(msg)))
end
local function notifyInfo(tag, msg)
    if S.Notify and S.Notify.Info then pcall(S.Notify.Info, tag, msg) end
    print(("[SeoulV4/%s] %s"):format(tag, tostring(msg)))
end

-- 4. GUI 선 마운트
if S.Start then pcall(S.Start) end

-- 5. 모듈 등록
local function registerAll(files, fileShas)
    local results = fetchAll(files, fileShas)
    local okc, failc = 0, 0
    for _, path in ipairs(files) do
        local r = results[path]
        if r and r.ok then
            local lok, lerr = pcall(S.LoadModule, path, r.src)
            if lok then
                okc = okc + 1
            else
                failc = failc + 1
                notifyError("module-load", ("%s :: %s"):format(path, snip(lerr, 200)))
            end
        else
            failc = failc + 1
            notifyError("module-fetch", ("%s :: %s"):format(path, snip(r and r.src, 160)))
        end
    end
    return okc, failc
end

local okCount, failCount = registerAll(moduleFiles, shas)

-- 6. 캐시 저장 (실패 있으면 treeSha 저장 안 함 → 다음에 재시도)
if failCount == 0 then
    cache.treeSha = treeSha
end
cache.files = shas
saveIndex()

-- 7. GUI 새로고침 (모듈 리스트 반영)
if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end

notifyInfo("load", ("%d core, %d modules ok, %d fail"):format(#coreFiles, okCount, failCount))

-- ===== Reload =====
local refetching = false
function S.Refetch()
    if refetching then return end
    refetching = true

    local t0 = nowMs()
    local ok, err = xpcall(function()
        local newTree, newSha = fetchTree()
        local _, newMods, newShas = classify(newTree)

        if S.ResetModules then S.ResetModules() end
        local okc, failc = registerAll(newMods, newShas)

        if failc == 0 then cache.treeSha = newSha end
        cache.files = newShas
        saveIndex()

        if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
        notifyInfo("reload", ("%d ok, %d fail, %dms"):format(okc, failc, nowMs() - t0))
    end, debug.traceback)

    refetching = false
    if not ok then notifyError("reload-failed", snip(err, 300)) end
end
