-- SeoulV4 core.lua
-- 로더가 제일 먼저 실행. _G.SeoulV4 노출.

local S = {}
_G.SeoulV4 = S
S.Version = "4.1.0"

local disableAllSilently, tryEnable, tryDisable  -- 전방 선언

-- ============================================================
-- Services
-- ============================================================
local services = {}
do
    for _, name in ipairs({
        "Players", "RunService", "UserInputService", "TweenService",
        "Workspace", "Lighting", "StarterGui", "HttpService",
        "ReplicatedStorage", "VirtualInputManager", "TextService",
        "GuiService", "SoundService",
    }) do
        local ok, svc = pcall(game.GetService, game, name)
        if ok then services[name] = svc end
    end
end
S.services = setmetatable(services, {
    __index = function(t, name)
        local ok, svc = pcall(game.GetService, game, name)
        if not ok then error("[SeoulV4] service 로드 실패: " .. tostring(name), 0) end
        rawset(t, name, svc)
        return svc
    end,
})

-- ============================================================
-- Env (executor 추상)
-- ============================================================
local env = {}
S.env = env

env.executor = "unknown"
if type(identifyexecutor) == "function" then
    local ok, name = pcall(identifyexecutor)
    if ok and name then env.executor = name end
end

env.hasFS = (type(writefile) == "function")
         and (type(readfile) == "function")
         and (type(isfile) == "function")

function env.guiParent()
    if type(gethui) == "function" then
        local ok, g = pcall(gethui)
        if ok and g then return g end
    end
    local ok, cg = pcall(function() return game:GetService("CoreGui") end)
    if ok and cg then return cg end
    local lp = S.services.Players.LocalPlayer
    if lp then
        local pg = lp:FindFirstChildOfClass("PlayerGui")
        if not pg then pg = lp:WaitForChild("PlayerGui", 5) end
        if pg then return pg end
    end
    return game:GetService("CoreGui")
end

function env.writeFile(path, content)
    if not env.hasFS then return false end
    return (pcall(writefile, path, content)) and true or false
end

function env.readFile(path)
    if not env.hasFS then return nil end
    local ok, content = pcall(readfile, path)
    return ok and content or nil
end

function env.isFile(path)
    if not env.hasFS then return false end
    local ok, res = pcall(isfile, path)
    return ok and res or false
end

function env.makeGui(name, protect)
    local g = Instance.new("ScreenGui")
    g.Name = name
    g.ResetOnSpawn = false
    g.IgnoreGuiInset = true
    g.DisplayOrder = 9999
    g.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    if protect and type(syn) == "table" and syn.protect_gui then
        pcall(syn.protect_gui, g)
    end
    g.Parent = env.guiParent()
    return g
end

-- ============================================================
-- Notify
-- ============================================================
local notify = { Log = {}, subscribers = {} }
S.Notify = notify

local function pushNotify(level, title, detail)
    local entry = {
        level = level,
        title = tostring(title or ""),
        detail = detail ~= nil and tostring(detail) or nil,
        time = os.clock(),
    }
    table.insert(notify.Log, entry)
    if #notify.Log > 500 then table.remove(notify.Log, 1) end
    for _, fn in ipairs(notify.subscribers) do pcall(fn, entry) end
    local msg = ("[SeoulV4/%s] %s%s"):format(
        level:upper(), entry.title,
        entry.detail and (" :: " .. entry.detail) or "")
    print(msg)
    return entry
end

function notify.Info(t, d)  return pushNotify("info",  t, d) end
function notify.Warn(t, d)  return pushNotify("warn",  t, d) end
function notify.Error(t, d) return pushNotify("error", t, d) end

function notify.Subscribe(fn)
    table.insert(notify.subscribers, fn)
    return function()
        for i = #notify.subscribers, 1, -1 do
            if notify.subscribers[i] == fn then table.remove(notify.subscribers, i) end
        end
    end
end

-- ============================================================
-- Serialize (Color3 / EnumItem / Vector3 / Vector2)
-- ============================================================
local function encodeValue(v)
    local t = type(v)
    if t == "number" or t == "string" or t == "boolean" then return v end
    if t ~= "table" then return nil end
    local tt = typeof(v)
    if tt == "Color3" then
        return { __t = "Color3", r = v.R, g = v.G, b = v.B }
    elseif tt == "EnumItem" then
        return { __t = "EnumItem", enum = tostring(v.EnumType), name = v.Name }
    elseif tt == "Vector3" then
        return { __t = "Vector3", x = v.X, y = v.Y, z = v.Z }
    elseif tt == "Vector2" then
        return { __t = "Vector2", x = v.X, y = v.Y }
    end
    local out = {}
    for k, vv in pairs(v) do out[k] = encodeValue(vv) end
    return out
end

local function decodeValue(v)
    if type(v) ~= "table" then return v end
    if v.__t then
        if v.__t == "Color3" then return Color3.new(v.r, v.g, v.b)
        elseif v.__t == "EnumItem" then
            local enumName = tostring(v.enum):match("^Enum%.(.+)$") or tostring(v.enum)
            local ok, e = pcall(function() return Enum[enumName] end)
            if ok and e then
                local ok2, item = pcall(function() return e[v.name] end)
                if ok2 then return item end
            end
            return nil
        elseif v.__t == "Vector3" then return Vector3.new(v.x, v.y, v.z)
        elseif v.__t == "Vector2" then return Vector2.new(v.x, v.y)
        end
    end
    local out = {}
    for k, vv in pairs(v) do out[k] = decodeValue(vv) end
    return out
end

-- ============================================================
-- Profiles (GlobalConfig)
-- ============================================================
local PROFILES_FILE = "seoulv4_profiles.json"

local profiles = { active = "Default", data = {}, dirty = false }
S.Profiles = profiles

local function markDirty() profiles.dirty = true end

local function ensureDefault()
    if not profiles.data["Default"] then
        profiles.data["Default"] = { modules = {} }
        markDirty()
    end
    if type(profiles.active) ~= "string" or not profiles.data[profiles.active] then
        profiles.active = "Default"
        markDirty()
    end
end

local function loadProfilesFromDisk()
    if not env.hasFS or not env.isFile(PROFILES_FILE) then return end
    local content = env.readFile(PROFILES_FILE)
    if not content or content == "" then return end
    local ok, decoded = pcall(function() return S.services.HttpService:JSONDecode(content) end)
    if not ok or type(decoded) ~= "table" then return end
    if type(decoded.active) == "string" then profiles.active = decoded.active end
    if type(decoded.profiles) == "table" then
        local newData = {}
        for name, prof in pairs(decoded.profiles) do
            if type(prof) == "table" then
                local clean = { modules = {} }
                if type(prof.modules) == "table" then
                    for modName, mdata in pairs(prof.modules) do
                        if type(mdata) == "table" then
                            local cleanM = { enabled = mdata.enabled == true, settings = {} }
                            if type(mdata.settings) == "table" then
                                for k, v in pairs(mdata.settings) do
                                    cleanM.settings[k] = decodeValue(v)
                                end
                            end
                            clean.modules[modName] = cleanM
                        end
                    end
                end
                newData[name] = clean
            end
        end
        profiles.data = newData
    end
end

local function saveProfilesToDisk()
    if not env.hasFS then return false end
    local encodedData = {}
    for name, prof in pairs(profiles.data) do
        local encProf = { modules = {} }
        for modName, mdata in pairs(prof.modules) do
            local encM = { enabled = mdata.enabled, settings = {} }
            for k, v in pairs(mdata.settings) do encM.settings[k] = encodeValue(v) end
            encProf.modules[modName] = encM
        end
        encodedData[name] = encProf
    end
    local out = { active = profiles.active, profiles = encodedData }
    local ok, content = pcall(function() return S.services.HttpService:JSONEncode(out) end)
    if not ok then return false end
    return env.writeFile(PROFILES_FILE, content)
end

function profiles.Flush()
    if not profiles.dirty then return end
    if saveProfilesToDisk() then
        profiles.dirty = false
    end
end

function profiles.List()
    local names = {}
    for name in pairs(profiles.data) do table.insert(names, name) end
    table.sort(names, function(a, b)
        if a == "Default" then return true end
        if b == "Default" then return false end
        return a < b
    end)
    return names
end

function profiles.ActiveName() return profiles.active end

local function shallowCopy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

local function cloneProfile(prof)
    local copy = { modules = {} }
    for modName, mdata in pairs(prof.modules) do
        copy.modules[modName] = {
            enabled = mdata.enabled,
            settings = shallowCopy(mdata.settings),
        }
    end
    return copy
end

function profiles.Save(name)
    if type(name) ~= "string" then
        notify.Error("Profiles.Save", "이름이 문자열 아님")
        return false
    end
    name = name:match("^%s*(.-)%s*$")
    if not name or name == "" then
        notify.Error("Profiles.Save", "이름 비어있음")
        return false
    end
    local source = profiles.data[profiles.active]
    if not source then
        notify.Error("Profiles.Save", "활성 프로필 없음")
        return false
    end
    profiles.data[name] = cloneProfile(source)
    profiles.active = name
    markDirty()
    profiles.Flush()
    notify.Info("Profiles.Save", ("'%s' 저장 완료"):format(name))
    if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
    return true
end

function profiles.Load(name)
    if type(name) ~= "string" or not profiles.data[name] then
        notify.Error("Profiles.Load", ("'%s' 프로필 없음"):format(tostring(name)))
        return false
    end
    if disableAllSilently then disableAllSilently() end
    profiles.active = name
    markDirty()

    local target = profiles.data[name]
    for _, record in ipairs(S.ModuleList) do
        if record.Module then
            local mp = target.modules[record.Name]
            if mp and mp.enabled then
                tryEnable(record)
            end
        end
    end

    profiles.Flush()
    if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
    notify.Info("Profiles.Load", ("'%s' 불러오기 완료"):format(name))
    return true
end

function profiles.Delete(name)
    if name == "Default" then
        notify.Warn("Profiles.Delete", "Default는 삭제 불가")
        return false
    end
    if not profiles.data[name] then
        notify.Warn("Profiles.Delete", ("'%s' 프로필 없음"):format(name))
        return false
    end
    profiles.data[name] = nil
    markDirty()
    if profiles.active == name then
        profiles.active = "Default"
        ensureDefault()
        profiles.Load("Default")
    else
        profiles.Flush()
    end
    if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
    notify.Info("Profiles.Delete", ("'%s' 삭제"):format(name))
    return true
end

-- 프로필 초기화 — 모듈 로드보다 먼저 실행돼야 함
loadProfilesFromDisk()
ensureDefault()

-- ============================================================
-- Entity
-- ============================================================
local entity = {}
S.entity = entity

function entity.localPlayer() return S.services.Players.LocalPlayer end

function entity.character(p)
    p = p or entity.localPlayer()
    return p and p.Character or nil
end

function entity.humanoid(p)
    local c = entity.character(p); if not c then return nil end
    return c:FindFirstChildOfClass("Humanoid")
end

function entity.hrp(p)
    local c = entity.character(p); if not c then return nil end
    return c:FindFirstChild("HumanoidRootPart")
end

function entity.head(p)
    local c = entity.character(p); if not c then return nil end
    return c:FindFirstChild("Head")
end

function entity.alive(p)
    local h = entity.humanoid(p)
    return h ~= nil and h.Health > 0
end

function entity.position(p)
    local hrp = entity.hrp(p)
    return hrp and hrp.Position or nil
end

function entity.health(p)
    local h = entity.humanoid(p); return h and h.Health or nil
end

function entity.maxHealth(p)
    local h = entity.humanoid(p); return h and h.MaxHealth or nil
end

function entity.distance(a, b)
    local pa = typeof(a) == "Vector3" and a or entity.position(a)
    local pb = typeof(b) == "Vector3" and b or entity.position(b)
    if not pa or not pb then return math.huge end
    return (pa - pb).Magnitude
end

function entity.enemies()
    local lp = entity.localPlayer()
    if not lp then return {} end
    local out = {}
    for _, p in ipairs(S.services.Players:GetPlayers()) do
        if p ~= lp and entity.alive(p) then
            local sameTeam = p.Team and lp.Team and p.Team == lp.Team
            if not sameTeam then table.insert(out, p) end
        end
    end
    return out
end

function entity.closest(maxDistance)
    local origin = entity.position(entity.localPlayer())
    if not origin then return nil end
    local best, bestDist = nil, maxDistance or math.huge
    for _, p in ipairs(entity.enemies()) do
        local pos = entity.position(p)
        if pos then
            local d = (pos - origin).Magnitude
            if d < bestDist then best, bestDist = p, d end
        end
    end
    return best, bestDist
end

-- ============================================================
-- Wallcheck
-- ============================================================
local wallcheck = {}
S.wallcheck = wallcheck

local function rayParams(ignore)
    local p = RaycastParams.new()
    p.FilterType = Enum.RaycastFilterType.Exclude
    p.FilterDescendantsInstances = ignore or {}
    p.IgnoreWater = true
    return p
end

function wallcheck.visible(fromPos, toPos, ignore)
    local dir = toPos - fromPos
    return S.services.Workspace:Raycast(fromPos, dir, rayParams(ignore)) == nil
end

function wallcheck.canSeePlayer(player)
    local lp = entity.localPlayer()
    local myChar = entity.character(lp)
    local tChar = entity.character(player)
    if not myChar or not tChar then return false end
    local myHead = entity.head(lp) or entity.hrp(lp)
    local tHead = entity.head(player) or entity.hrp(player)
    if not myHead or not tHead then return false end
    return wallcheck.visible(myHead.Position, tHead.Position, { myChar, tChar })
end

-- ============================================================
-- Prediction
-- ============================================================
local prediction = {}
S.prediction = prediction

function prediction.linear(origin, target, targetVel, speed)
    local dir = target - origin
    local t = dir.Magnitude / math.max(speed, 1)
    return target + (targetVel or Vector3.zero) * t
end

function prediction.ballistic(origin, targetPos, targetVel, speed)
    local v = targetVel or Vector3.zero
    local g = S.services.Workspace.Gravity
    local delta = targetPos - origin
    local dist = Vector3.new(delta.X, 0, delta.Z).Magnitude
    local t = dist / math.max(speed, 1)
    for _ = 1, 3 do
        local predicted = targetPos + v * t
        local d2 = predicted - origin
        t = Vector3.new(d2.X, 0, d2.Z).Magnitude / math.max(speed, 1)
    end
    local predicted = targetPos + v * t
    return predicted + Vector3.new(0, 0.5 * g * t * t, 0)
end

-- ============================================================
-- Draw
-- ============================================================
local draw = {}
S.draw = draw

local DrawingLib = (type(Drawing) == "table" and Drawing.new) and Drawing or nil

function draw.available() return DrawingLib ~= nil end

function draw.new(kind, props)
    if not DrawingLib then return nil end
    local ok, obj = pcall(DrawingLib.new, kind)
    if not ok then return nil end
    if props then for k, v in pairs(props) do obj[k] = v end end
    obj.Visible = true
    return obj
end

function draw.destroy(obj)
    if type(obj) ~= "table" then return end
    if obj.Remove then pcall(obj.Remove, obj) end
end

function draw.worldToScreen(worldPos)
    local cam = S.services.Workspace.CurrentCamera
    if not cam then return nil end
    local sp, onScreen = cam:WorldToViewportPoint(worldPos)
    if not onScreen then return nil end
    return Vector2.new(sp.X, sp.Y), sp.Z
end

-- ============================================================
-- Module registry
-- ============================================================
S.Modules = {}
S.ModuleList = {}
S.Categories = {}
S.CategoryOrder = { "Combat", "Beds", "Blatant", "Render", "Utility", "Performance", "Misc" }
S.Errors = {}

local function deriveName(path, provided)
    if type(provided) == "string" and provided ~= "" then return provided end
    local file = path:match("([^/]+)%.lua$") or path
    return file:sub(1, 1):upper() .. file:sub(2)
end

local function deriveCategory(path)
    return path:match("modules/([^/]+)/[^/]+%.lua$") or "Misc"
end

local function addError(record, phase, message)
    local entry = {
        name = record and record.Name or "?",
        path = record and record.Path or "?",
        phase = phase,
        message = tostring(message),
        time = os.clock(),
    }
    table.insert(S.Errors, entry)
    if #S.Errors > 300 then table.remove(S.Errors, 1) end
    if record then record.LastError = entry end
    notify.Error(("%s [%s]"):format(entry.name, phase), entry.message)
    return entry
end

local function getModuleProfile(record)
    if not profiles.data[profiles.active] then ensureDefault() end
    local active = profiles.data[profiles.active]
    local mp = active.modules[record.Name]
    if not mp then
        mp = { enabled = false, settings = {} }
        active.modules[record.Name] = mp
        markDirty()
    end
    return mp
end

function S.IsModuleOn(name)
    local record = S.Modules[name]
    if not record then return false end
    return getModuleProfile(record).enabled == true
end

local function makeSettingsProxy(record)
    return setmetatable({}, {
        __index = function(_, key)
            local mp = getModuleProfile(record)
            local v = mp.settings[key]
            if v ~= nil then return v end
            local schema = record.Module and record.Module.Settings
            if schema then
                for _, sch in ipairs(schema) do
                    if sch.key == key then return sch.default end
                end
            end
            return nil
        end,
        __newindex = function(_, key, value)
            local mp = getModuleProfile(record)
            mp.settings[key] = value
            markDirty()
        end,
    })
end

local function injectHelpers(record)
    local m = record.Module
    m.svc = S.services
    m.entity = entity
    m.draw = draw
    m.prediction = prediction
    m.visible = wallcheck.visible
    m.state = m.state or {}
    m.settings = makeSettingsProxy(record)
    m.log = function(fmt, ...)
        local msg = tostring(fmt)
        if select("#", ...) > 0 then
            local ok, formatted = pcall(string.format, fmt, ...)
            if ok then msg = formatted end
        end
        print(("[SeoulV4/%s]"):format(record.Name), msg)
    end
end

-- lifecycle 구현
disableAllSilently = function()
    for _, record in ipairs(S.ModuleList) do
        if record.Enabled and record.Module then
            if record.Module.Disable then
                local ok, err = xpcall(record.Module.Disable, debug.traceback, record.Module)
                if not ok then addError(record, "disable", err) end
            end
            record.Enabled = false
            record.Module.state = {}
        end
    end
end

tryEnable = function(record)
    if record.Enabled then return true end
    if not record.Module then return false end
    record.Module.state = {}
    record.ErrorCount = 0
    record.LastError = nil
    if record.Module.Enable then
        local ok, err = xpcall(record.Module.Enable, debug.traceback, record.Module)
        if not ok then
            addError(record, "enable", err)
            return false
        end
    end
    record.Enabled = true
    return true
end

tryDisable = function(record)
    if record.Enabled and record.Module and record.Module.Disable then
        local ok, err = xpcall(record.Module.Disable, debug.traceback, record.Module)
        if not ok then addError(record, "disable", err) end
    end
    record.Enabled = false
    if record.Module then record.Module.state = {} end
end

function S.LoadModule(path, source)
    local record = {
        Name = deriveName(path, nil),
        Path = path,
        Category = deriveCategory(path),
        Description = "",
        Module = nil,
        Enabled = false,
        ErrorCount = 0,
        LastError = nil,
    }

    local fn, err = loadstring(source, "=" .. path)
    if not fn then
        addError(record, "compile", err)
        table.insert(S.ModuleList, record)
        return record
    end

    local ok, result = pcall(fn)
    if not ok then
        addError(record, "load", result)
        table.insert(S.ModuleList, record)
        return record
    end

    if type(result) ~= "table" then
        addError(record, "contract", "모듈이 테이블 반환 안 함")
        table.insert(S.ModuleList, record)
        return record
    end

    record.Name = deriveName(path, result.Name)
    record.Category = result.Category or deriveCategory(path)
    record.Description = result.Description or ""
    record.Module = result

    if S.Modules[record.Name] then
        notify.Error(("Duplicate [%s]"):format(record.Name), "이미 등록된 모듈")
        return nil
    end

    injectHelpers(record)
    S.Modules[record.Name] = record
    table.insert(S.ModuleList, record)
    S.Categories[record.Category] = S.Categories[record.Category] or {}
    table.insert(S.Categories[record.Category], record)

    if getModuleProfile(record).enabled then
        tryEnable(record)
    end
    return record
end

function S.EnableModule(name)
    local record = S.Modules[name]
    if not record then return false end
    local mp = getModuleProfile(record)
    mp.enabled = true
    markDirty()
    local ok = tryEnable(record)
    if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
    return ok
end

function S.DisableModule(name)
    local record = S.Modules[name]
    if not record then return false end
    local mp = getModuleProfile(record)
    mp.enabled = false
    markDirty()
    tryDisable(record)
    if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
    return true
end

function S.ToggleModule(name)
    local record = S.Modules[name]
    if not record then return end
    if getModuleProfile(record).enabled then
        S.DisableModule(name)
    else
        S.EnableModule(name)
    end
end

function S.ResetModules()
    disableAllSilently()
    S.Modules = {}
    S.ModuleList = {}
    S.Categories = {}
end

-- ============================================================
-- Dispatcher
-- ============================================================
local renderConn = nil
local saveAccum = 0

local function dispatch(dt)
    saveAccum = saveAccum + dt
    if saveAccum >= 0.5 then
        saveAccum = 0
        if profiles.dirty then profiles.Flush() end
    end

    for _, record in ipairs(S.ModuleList) do
        if record.Enabled and record.Module then
            local Update = record.Module.Update
            if Update then
                local ok, err = xpcall(Update, debug.traceback, record.Module, dt)
                if not ok then
                    record.ErrorCount = record.ErrorCount + 1
                    addError(record, "update", err)
                    if record.ErrorCount >= 3 then
                        record.Enabled = false
                        local mp = getModuleProfile(record)
                        mp.enabled = false
                        markDirty()
                        notify.Warn(record.Name, "3회 오류로 자동 비활성")
                        if S.Gui and S.Gui.Refresh then pcall(S.Gui.Refresh) end
                    end
                end
            end
        end
    end
end

-- ============================================================
-- Start / Shutdown
-- ============================================================
function S.Start()
    if renderConn then return end
    if S.Gui and S.Gui.Mount then
        local ok, err = xpcall(S.Gui.Mount, debug.traceback)
        if not ok then notify.Error("gui.Mount", tostring(err)) end
    else
        notify.Warn("Start", "GUI 미등록 — gui.lua 로드 안 됨")
    end
    renderConn = S.services.RunService.RenderStepped:Connect(dispatch)
end

function S.Shutdown()
    disableAllSilently()
    if profiles.dirty then profiles.Flush() end
    if renderConn then
        renderConn:Disconnect()
        renderConn = nil
    end
    if S.Gui and S.Gui.Unmount then pcall(S.Gui.Unmount) end
    _G.SeoulV4 = nil
end

function S.Refetch()
    notify.Warn("Reload", "로더가 아직 Reload 핸들러 등록 안 함")
end
