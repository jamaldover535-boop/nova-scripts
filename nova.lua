--!nonstrict
-- NOVA
-- RightShift: menu    End: unload
-- In the menu: left-click a module = toggle, right-click = options, middle-click = bind a key. Drag panel headers to move them.
-- Game-specific remotes are NOT hardcoded. Open the Setup tab and use "Learn": press Learn, then do the
-- action once in-game, and the script records that exact remote call and replays it with the target swapped in.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local Lighting = game:GetService("Lighting")
local HttpService = game:GetService("HttpService")
local CoreGui
local okCG, svcCG = pcall(function() return game:GetService("CoreGui") end)
CoreGui = okCG and svcCG or nil
local LocalPlayer = Players.LocalPlayer

local env
local okEnv, g = pcall(function() return getgenv and getgenv() end)
if okEnv and type(g) == "table" then
    env = g
else
    local ok2, f = pcall(function() return getfenv and getfenv() end)
    env = (ok2 and type(f) == "table") and f or _G
end
if type(env.__nova_unload) == "function" then
    pcall(env.__nova_unload)
end

-- ============================================================
-- CONFIG
-- ============================================================
local MENU_KEY = Enum.KeyCode.RightShift
local PANIC_KEY = Enum.KeyCode.End
local CONFIG_PATH = "nova/config.json"
local LEARN_SECONDS = 10

local LIMITS = {
    SPEED_MAX = 22, REACH_MAX = 14, KILLAURA_RANGE = 14, HITBOX_SCALE = 1.8,
    FLY_HSPEED = 30, FLY_VSPEED = 18, VELOCITY_DAMP = 0.30, NOFALL_THRESH = -80, CPS_MAX = 10,
}
local SWORD_TIERS = { diamond = 5, emerald = 4, iron = 3, stone = 2, wood = 1 }

local Game = {
    attack = nil,
    placeBlock = nil,
    blockSize = nil,
    snap = nil,
    breakBlock = nil,
    isOwnBed = nil,
    isTeammate = nil,
}
Game.isBed = function(inst)
    local n = inst.Name:lower()
    return n:find("bed", 1, true) ~= nil and n:find("bedrock", 1, true) == nil
end
Game.isChest = function(inst)
    return inst.Name:lower():find("chest", 1, true) ~= nil
end

-- ============================================================
-- CORE STATE / HELPERS
-- ============================================================
local Connections = {}
local dragConns = {}
local unloaded = false
local menuOpen = false
local windowFocused = true
local lastMouseAt = 0
local Shared = { noDampUntil = 0 }

local notify = function(_) end
local refreshRoutes = function() end

local function bind(signal, fn)
    local c = signal:Connect(fn)
    table.insert(Connections, c)
    return c
end

local function new(class, props, parent)
    local o = Instance.new(class)
    for k, v in pairs(props or {}) do o[k] = v end
    if parent then o.Parent = parent end
    return o
end

local function rounded(o, r)
    return new("UICorner", { CornerRadius = UDim.new(0, r or 6) }, o)
end

local function finiteVec(v)
    return v.X == v.X and v.Y == v.Y and v.Z == v.Z and v.Magnitude < 1e6
end

local function localParts()
    local char = LocalPlayer.Character
    if not char then return nil end
    local hrp = char:FindFirstChild("HumanoidRootPart")
    local hum = char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or hum.Health <= 0 then return nil end
    return char, hrp, hum
end

bind(UserInputService.WindowFocused, function() windowFocused = true end)
bind(UserInputService.WindowFocusReleased, function() windowFocused = false end)

local function typing() return UserInputService:GetFocusedTextBox() ~= nil end
local function lmbDown() return UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1) end
local function mouseRecent()
    return lmbDown() or UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
        or os.clock() - lastMouseAt < 0.6
end

local function isTeammate(p)
    if Game.isTeammate then
        local ok, r = pcall(Game.isTeammate, p)
        if ok then return r == true end
    end
    return p.Team ~= nil and p.Team == LocalPlayer.Team
end

local function makeEntity(p)
    local c = p.Character
    local hrp = c and c:FindFirstChild("HumanoidRootPart")
    local hum = c and c:FindFirstChildOfClass("Humanoid")
    if hrp and hum and hum.Health > 0 and finiteVec(hrp.Position) then
        return { player = p, char = c, hrp = hrp, hum = hum, head = c:FindFirstChild("Head") }
    end
    return nil
end

local snapshot, snapshotAt = {}, -1
local function enemies()
    local now = os.clock()
    if now - snapshotAt < 0.005 then return snapshot end
    snapshotAt = now
    snapshot = {}
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= LocalPlayer and not isTeammate(p) then
            local e = makeEntity(p)
            if e then table.insert(snapshot, e) end
        end
    end
    return snapshot
end

local losParams = RaycastParams.new()
losParams.FilterType = Enum.RaycastFilterType.Exclude
losParams.RespectCanCollide = true
local function hasLineOfSight(myChar, origin, e)
    losParams.FilterDescendantsInstances = { myChar, e.char }
    return workspace:Raycast(origin, e.hrp.Position - origin, losParams) == nil
end

local function allTools(char)
    local list = {}
    for _, t in ipairs(char:GetChildren()) do
        if t:IsA("Tool") then table.insert(list, t) end
    end
    local bp = LocalPlayer:FindFirstChildOfClass("Backpack")
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") then table.insert(list, t) end
        end
    end
    return list
end

local function swordScore(tool)
    local n = tool.Name:lower()
    if not (n:find("sword", 1, true) or n:find("blade", 1, true) or n:find("katana", 1, true)) then return nil end
    local s = 0
    for key, v in pairs(SWORD_TIERS) do
        if n:find(key, 1, true) and v > s then s = v end
    end
    return s
end

local function bestSword(char)
    local best, bestScore = nil, -1
    for _, t in ipairs(allTools(char)) do
        local s = swordScore(t)
        if s and s > bestScore then best, bestScore = t, s end
    end
    return best
end

local function findToolByName(char, words)
    for _, t in ipairs(allTools(char)) do
        local n = t.Name:lower()
        for _, w in ipairs(words) do
            if n:find(w, 1, true) then return t end
        end
    end
    return nil
end

local lastEquip = 0
local function equip(hum, tool)
    if tool.Parent == hum.Parent then return end
    local now = os.clock()
    if now - lastEquip < 0.25 then return end
    lastEquip = now
    pcall(hum.EquipTool, hum, tool)
end

local function newTracker(pred)
    local tr = { items = {}, users = 0, conns = {} }
    local function consider(inst)
        local ok, hit = pcall(pred, inst)
        if ok and hit then tr.items[inst] = true end
    end
    function tr:acquire()
        self.users += 1
        if self.users == 1 then
            for _, d in ipairs(workspace:GetDescendants()) do consider(d) end
            table.insert(self.conns, workspace.DescendantAdded:Connect(consider))
            table.insert(self.conns, workspace.DescendantRemoving:Connect(function(i) self.items[i] = nil end))
        end
    end
    function tr:release()
        self.users = math.max(0, self.users - 1)
        if self.users == 0 then
            for _, c in ipairs(self.conns) do c:Disconnect() end
            table.clear(self.conns)
            table.clear(self.items)
        end
    end
    return tr
end
local BedTracker = newTracker(function(i) return i:IsA("BasePart") and Game.isBed(i) end)
local ChestTracker = newTracker(function(i) return i:IsA("BasePart") and Game.isChest(i) end)

-- ============================================================
-- ROUTE LEARNING
-- ============================================================
local Routes = {}
local Learn = nil
local hookAlive = true
local hookReady = false

local function tok(kind, extra)
    local t = extra or {}
    t.__gs = kind
    return t
end

local function playerFromInstance(inst)
    if inst:IsA("Player") then return inst ~= LocalPlayer and inst or nil end
    local a = inst
    while a and a ~= workspace and a ~= game do
        local p = Players:GetPlayerFromCharacter(a)
        if p then return p ~= LocalPlayer and p or nil end
        a = a.Parent
    end
    return nil
end

local function findTarget(v, depth)
    local t = typeof(v)
    if t == "Instance" then
        return playerFromInstance(v)
    elseif t == "table" and depth < 4 then
        for _, x in pairs(v) do
            local p = findTarget(x, depth + 1)
            if p then return p end
        end
    end
    return nil
end

local function isCharacterPart(inst)
    local a = inst
    while a and a ~= workspace and a ~= game do
        if Players:GetPlayerFromCharacter(a) then return true end
        a = a.Parent
    end
    return false
end

local function template(v, c, depth)
    local t = typeof(v)
    if t == "Instance" then
        if c.mode == "attack" and c.tchar then
            if v == c.tchar then return tok("char") end
            if v == c.tplayer then return tok("player") end
            if v:IsDescendantOf(c.tchar) then
                if v:IsA("Humanoid") then return tok("hum") end
                if v.Name == "HumanoidRootPart" then return tok("hrp") end
                return tok("part", { name = v.Name })
            end
        end
        if v:IsA("Tool") and (v.Parent == LocalPlayer.Character or v.Parent == LocalPlayer:FindFirstChildOfClass("Backpack")) then
            return tok("tool")
        end
        if c.mode == "break" and not c.partTok and v:IsA("BasePart") and not isCharacterPart(v)
            and c.myPos and (v.Position - c.myPos).Magnitude <= 60 then
            c.partTok = true
            return tok("blockpart")
        end
        return v
    elseif t == "Vector3" then
        if c.mode == "attack" then
            if c.tpos and (v - c.tpos).Magnitude <= 15 then return tok("tpos", { off = v - c.tpos }) end
            if v.Magnitude > 0.9 and v.Magnitude < 1.1 then return tok("dir") end
        elseif c.mode == "place" then
            if not c.posTok and c.myPos and (v - c.myPos).Magnitude <= 60 then
                c.posTok, c.posValue = true, v
                return tok("pos")
            end
        elseif c.mode == "break" then
            if not c.posTok and c.myPos and (v - c.myPos).Magnitude <= 60 then
                c.posTok = true
                return tok("blockpos")
            end
        end
        return v
    elseif t == "table" and depth < 5 then
        local out = {}
        for k, x in pairs(v) do out[k] = template(x, c, depth + 1) end
        return out
    end
    return v
end

local function resolve(v, c)
    if type(v) == "table" then
        local kind = rawget(v, "__gs")
        if kind then
            if kind == "char" then return c.e.char
            elseif kind == "player" then return c.e.player
            elseif kind == "hrp" then return c.e.hrp
            elseif kind == "hum" then return c.e.hum
            elseif kind == "part" then return c.e.char:FindFirstChild(v.name, true)
            elseif kind == "tool" then return c.tool
            elseif kind == "tpos" then return c.e.hrp.Position + v.off
            elseif kind == "dir" then
                local d = c.e.hrp.Position - c.myPos
                return d.Magnitude > 1e-3 and d.Unit or Vector3.zero
            elseif kind == "pos" then return c.pos
            elseif kind == "blockpart" then return c.part
            elseif kind == "blockpos" then return c.pos or (c.part and c.part.Position)
            end
            return nil
        end
        local out = {}
        for k, x in pairs(v) do out[k] = resolve(x, c) end
        return out
    end
    return v
end

local function fireRoute(route, ctx)
    local r = route.remote
    if not r or not r.Parent then return false end
    local args = {}
    for i = 1, route.n do args[i] = resolve(route.tpl[i], ctx) end
    if route.method == "FireServer" then
        return (pcall(r.FireServer, r, table.unpack(args, 1, route.n)))
    end
    task.spawn(pcall, r.InvokeServer, r, table.unpack(args, 1, route.n))
    return true
end

local function summarize(tpl, n)
    local parts = {}
    for i = 1, n do
        local v = tpl[i]
        local s
        if type(v) == "table" and rawget(v, "__gs") then s = v.__gs
        elseif type(v) == "table" then s = "table"
        else s = typeof(v) end
        parts[#parts + 1] = i .. ":" .. s
    end
    return table.concat(parts, " ")
end

local function buildTemplate(args, c)
    local tpl = {}
    for i = 1, args.n do tpl[i] = template(args[i], c, 0) end
    return tpl
end

local function scanFor(v, d, fn)
    local t = typeof(v)
    if t == "table" and d < 4 then
        for _, x in pairs(v) do scanFor(x, d + 1, fn) end
    else
        fn(v, t)
    end
end

local function finalizePlace(shot, bs, origin, delta, note)
    Routes.place = shot
    Routes.bs, Routes.origin, Routes.delta, Routes.placeNote = bs, origin, delta, note
    Learn = nil
    notify(string.format("place route learned (block size %.2f)", bs))
    refreshRoutes()
end

local function handleCapture(remote, method, args)
    local L = Learn
    if not L or L.pending or os.clock() > L.expires then return end
    local char, hrp = localParts()
    if not char then return end
    local c = { mode = L.mode, myPos = hrp.Position }

    if L.mode == "attack" then
        local target
        for i = 1, args.n do
            target = findTarget(args[i], 0)
            if target then break end
        end
        if not target then return end
        local tc = target.Character
        local thrp = tc and tc:FindFirstChild("HumanoidRootPart")
        if not thrp then return end
        c.tplayer, c.tchar, c.tpos = target, tc, thrp.Position
        local tpl = buildTemplate(args, c)
        Routes.attack = { remote = remote, method = method, tpl = tpl, n = args.n, summary = summarize(tpl, args.n) }
        Learn = nil
        notify("attack route learned: " .. remote.Name)
        refreshRoutes()
        return
    end

    if not mouseRecent() then return end
    local ok = false
    for i = 1, args.n do
        scanFor(args[i], 0, function(v, t)
            if t == "Vector3" and (v - hrp.Position).Magnitude <= 60 then
                ok = true
            elseif t == "Instance" and L.mode == "break" and v:IsA("BasePart") and not isCharacterPart(v)
                and (v.Position - hrp.Position).Magnitude <= 60 then
                ok = true
            end
        end)
        if findTarget(args[i], 0) then return end
    end
    if not ok then return end
    local tpl = buildTemplate(args, c)
    local shot = { remote = remote, method = method, tpl = tpl, n = args.n, summary = summarize(tpl, args.n), pos = c.posValue }

    if L.mode == "break" then
        Routes.breakb = shot
        Learn = nil
        notify("break route learned: " .. remote.Name)
        refreshRoutes()
        return
    end

    if not c.posTok then return end
    if L.shots and #L.shots > 0 then
        local first = L.shots[1]
        if first.remote ~= remote then
            L.shots = {}
            notify("different remote fired, restarting place capture")
            return
        end
        local d = shot.pos - first.pos
        local comps = { math.abs(d.X), math.abs(d.Y), math.abs(d.Z) }
        local nz, bs = 0, 0
        for _, x in ipairs(comps) do
            if x > 0.05 then
                nz += 1
                bs = x
            end
        end
        if nz ~= 1 or bs < 0.5 or bs > 30 then
            L.shots = {}
            L.expires = os.clock() + LEARN_SECONDS
            notify("place two blocks directly next to each other (one step apart), starting over")
            return
        end
        finalizePlace(shot, bs, first.pos, Vector3.zero, "assumes the sent position is the block center")
        return
    end

    L.pending = true
    local cands = {}
    local conn = workspace.DescendantAdded:Connect(function(i)
        if i:IsA("BasePart") then table.insert(cands, i) end
    end)
    task.delay(1.5, function()
        conn:Disconnect()
        if Learn ~= L then return end
        L.pending = false
        local best, bd
        for _, p in ipairs(cands) do
            if p.Parent and not isCharacterPart(p) then
                local d = (p.Position - shot.pos).Magnitude
                local cube = math.abs(p.Size.X - p.Size.Y) < 0.02 and math.abs(p.Size.Y - p.Size.Z) < 0.02
                if d <= 8 and cube and p.Size.X >= 0.5 and (not bd or d < bd) then best, bd = p, d end
            end
        end
        if best then
            finalizePlace(shot, best.Size.X, best.Position, best.Position - shot.pos,
                "calibrated from the placed part")
        else
            L.shots = { shot }
            L.expires = os.clock() + LEARN_SECONDS
            notify("place #1 captured; now place a block directly next to it")
        end
    end)
end

local function installHook()
    if type(env.hookmetamethod) ~= "function" or type(env.getnamecallmethod) ~= "function" then return false end
    local old
    local function handler(self, ...)
        local method
        local okm, m = pcall(env.getnamecallmethod)
        if okm and type(m) == "string" then method = m end
        if hookAlive and Learn and method and (method == "FireServer" or method == "InvokeServer")
            and not (env.checkcaller and env.checkcaller and env.checkcaller()) then
            local args = table.pack(...)
            pcall(function()
                if typeof(self) == "Instance" and (self:IsA("RemoteEvent") or self:IsA("RemoteFunction")
                    or self:IsA("UnreliableRemoteEvent")) then
                    task.defer(function() pcall(handleCapture, self, method, args) end)
                end
            end)
        end
        if method and env.setnamecallmethod then pcall(env.setnamecallmethod, method) end
        if type(old) == "function" then
            return old(self, ...)
        end
    end
    local wrapped = handler
    if type(env.newcclosure) == "function" then
        local okc, nc = pcall(env.newcclosure, handler)
        if okc and type(nc) == "function" then wrapped = nc end
    end
    local ok, prev = pcall(env.hookmetamethod, game, "__namecall", wrapped)
    if not ok then return false end
    old = type(prev) == "function" and prev or nil
    return true
end
hookReady = installHook()

local LEARN_HINTS = {
    attack = "swing at a player once",
    place = "place a block once",
    ["break"] = "break a block once",
}
local function startLearn(mode)
    if not hookReady then
        notify("capture hook unavailable here (needs hookmetamethod + getnamecallmethod)")
        return
    end
    local mine = { mode = mode, expires = os.clock() + LEARN_SECONDS }
    Learn = mine
    notify(string.format("learning %s: %s (%ds)", mode, LEARN_HINTS[mode], LEARN_SECONDS))
    refreshRoutes()
    task.spawn(function()
        while Learn == mine and not unloaded and os.clock() <= mine.expires do task.wait(0.25) end
        if Learn == mine and not unloaded then
            Learn = nil
            notify("learn " .. mode .. ": nothing matched in time")
            refreshRoutes()
        end
    end)
end

local function hasCap(name)
    if name == "attack" then return Game.attack ~= nil or Routes.attack ~= nil end
    if name == "place" then return (Game.placeBlock ~= nil and Game.blockSize ~= nil) or (Routes.place ~= nil and Routes.bs ~= nil) end
    if name == "break" then return Game.breakBlock ~= nil or Routes.breakb ~= nil end
    if name == "ownbed" then return Game.isOwnBed ~= nil or Routes.ownBedPos ~= nil end
    return false
end

local function doAttack(e, char)
    local tool = char:FindFirstChildOfClass("Tool")
    if Game.attack then return (pcall(Game.attack, e.char, e.player, tool)) end
    if Routes.attack then
        local _, hrp = localParts()
        return fireRoute(Routes.attack, {
            e = e, tool = tool or bestSword(char), myPos = hrp and hrp.Position or Vector3.zero,
        })
    end
    if tool then return (pcall(tool.Activate, tool)) end
    return false
end

local function blockSizeNow() return Game.blockSize or Routes.bs end

local function snapCenter(c)
    if Game.snap then return Game.snap(c) end
    local bs = blockSizeNow()
    if not bs or bs <= 0 then return c end
    local o = (not Game.blockSize and Routes.origin) or Vector3.zero
    return Vector3.new(
        o.X + math.floor((c.X - o.X) / bs + 0.5) * bs,
        o.Y + math.floor((c.Y - o.Y) / bs + 0.5) * bs,
        o.Z + math.floor((c.Z - o.Z) / bs + 0.5) * bs)
end

local function doPlace(center)
    if Game.placeBlock then return (pcall(Game.placeBlock, center)) end
    if Routes.place then
        return fireRoute(Routes.place, { pos = center - (Routes.delta or Vector3.zero) })
    end
    return false
end

local function doBreak(part)
    if Game.breakBlock then return (pcall(Game.breakBlock, part)) end
    if Routes.breakb then return fireRoute(Routes.breakb, { part = part, pos = part.Position }) end
    return false
end

local function isOwnBed(part)
    if Game.isOwnBed then
        local ok, r = pcall(Game.isOwnBed, part)
        return ok and r == true
    end
    return Routes.ownBedPos ~= nil and (part.Position - Routes.ownBedPos).Magnitude < 12
end

-- ============================================================
-- PERSISTENCE
-- ============================================================
local canFS = type(env.writefile) == "function" and type(env.readfile) == "function" and type(env.isfile) == "function"
local Saved = {}
if canFS then
    local exists = false
    pcall(function() exists = env.isfile(CONFIG_PATH) end)
    if exists then
        local ok, data = pcall(function() return HttpService:JSONDecode(env.readfile(CONFIG_PATH)) end)
        if ok and type(data) == "table" then Saved = data end
    end
end

local States, StateList = {}, {}
local HudOn = Saved._hud ~= false
local ThemeName = type(Saved._theme) == "string" and Saved._theme or "Nova"
local saveQueued = false
local function scheduleSave()
    if not canFS or saveQueued then return end
    saveQueued = true
    task.delay(1, function()
        saveQueued = false
        local out = { _theme = ThemeName, _hud = HudOn }
        for _, st in ipairs(StateList) do
            out[st.name] = { settings = st.s, key = st.key and st.key.Name or nil }
        end
        pcall(function()
            if type(env.isfolder) == "function" and type(env.makefolder) == "function" and not env.isfolder("nova") then
                env.makefolder("nova")
            end
            env.writefile(CONFIG_PATH, HttpService:JSONEncode(out))
        end)
    end)
end

-- ============================================================
-- THEME + GUI
-- ============================================================
local THEME = {
    bg = Color3.fromRGB(13, 13, 17), side = Color3.fromRGB(17, 17, 22), card = Color3.fromRGB(24, 24, 31),
    field = Color3.fromRGB(32, 32, 41), stroke = Color3.fromRGB(42, 42, 54), text = Color3.fromRGB(232, 232, 242),
    dim = Color3.fromRGB(138, 138, 156), off = Color3.fromRGB(52, 52, 66), warn = Color3.fromRGB(232, 160, 80),
    good = Color3.fromRGB(110, 210, 140),
    row = Color3.fromRGB(28, 28, 35), rowHover = Color3.fromRGB(40, 40, 52),
}
local ACCENTS = {
    Nova = Color3.fromRGB(110, 140, 255), Rose = Color3.fromRGB(240, 90, 125), Violet = Color3.fromRGB(145, 110, 255),
    Cyan = Color3.fromRGB(60, 200, 235), Lime = Color3.fromRGB(130, 220, 100),
}
local Accent = ACCENTS[ThemeName] or ACCENTS.Nova
local accentHooks = {}
local function onAccent(fn)
    table.insert(accentHooks, fn)
    pcall(fn, Accent)
end
local function setAccent(name)
    if not ACCENTS[name] then return end
    ThemeName, Accent = name, ACCENTS[name]
    for _, fn in ipairs(accentHooks) do pcall(fn, Accent) end
    scheduleSave()
end

local function guiParent()
    if type(env.gethui) == "function" then
        local ok, h = pcall(env.gethui)
        if ok and h then return h end
    end
    if CoreGui then
        local ok = pcall(function() return CoreGui.Name end)
        if ok then return CoreGui end
    end
    return LocalPlayer:WaitForChild("PlayerGui")
end

local ScreenGui = new("ScreenGui", { Name = "nova_ui", ResetOnSpawn = false, IgnoreGuiInset = true })
ScreenGui.Parent = guiParent()
local EspFolder = new("Folder", { Name = "esp" }, ScreenGui)

local function label(parent, props)
    props = props or {}
    if props.BackgroundTransparency == nil then props.BackgroundTransparency = 1 end
    props.Font = props.Font or Enum.Font.Gotham
    props.TextColor3 = props.TextColor3 or THEME.text
    props.TextSize = props.TextSize or 12
    props.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Left
    return new("TextLabel", props, parent)
end

local TextService = game:GetService("TextService")
local DESIGN_W, DESIGN_H = 1740, 720
local PANEL_W, PANEL_GAP = 208, 10
local CATEGORIES = { "Combat", "Movement", "Visuals", "World", "Inventory", "Misc" }

-- Loading Screen
local LoadingScreen = new("Frame", {
    Name = "LoadingScreen", Size = UDim2.new(1, 0, 1, 0), BackgroundColor3 = THEME.bg, BackgroundTransparency = 0,
    BorderSizePixel = 0, ZIndex = 1000, Visible = true,
}, ScreenGui)
local LoadTitle = label(LoadingScreen, {
    Size = UDim2.new(1, 0, 0, 40), Position = UDim2.new(0.5, 0, 0.45, 0), AnchorPoint = Vector2.new(0.5, 0.5),
    Text = "NOVA", Font = Enum.Font.GothamBlack, TextSize = 32, TextXAlignment = Enum.TextXAlignment.Center,
})
onAccent(function(c) LoadTitle.TextColor3 = c end)
local LoadBar = new("Frame", {
    Size = UDim2.new(0, 200, 0, 2), Position = UDim2.new(0.5, 0, 0.55, 0), AnchorPoint = Vector2.new(0.5, 0.5),
    BackgroundColor3 = THEME.off, BorderSizePixel = 0,
}, LoadingScreen)
local LoadFill = new("Frame", { Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = Accent, BorderSizePixel = 0 }, LoadBar)
onAccent(function(c) LoadFill.BackgroundColor3 = c end)
task.spawn(function()
    TweenService:Create(LoadFill, TweenInfo.new(1.5, Enum.EasingStyle.Quad), { Size = UDim2.new(1, 0, 1, 0) }):Play()
    task.wait(2)
    TweenService:Create(LoadingScreen, TweenInfo.new(0.5), { BackgroundTransparency = 1 }):Play()
    task.wait(0.5)
    LoadingScreen:Destroy()
end)

-- HUD: watermark + enabled-module list, always visible (list can be switched off in Setup)
local Hud = new("Frame", { Name = "Hud", Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1 }, ScreenGui)
local Watermark = label(Hud, {
    Size = UDim2.new(0, 140, 0, 28), Position = UDim2.new(0, 14, 0, 10), Text = "NOVA",
    Font = Enum.Font.GothamBlack, TextSize = 24,
})
onAccent(function(c) Watermark.TextColor3 = c end)
local ListHolder = new("Frame", {
    Name = "ModuleList", AnchorPoint = Vector2.new(1, 0), Position = UDim2.new(1, -12, 0, 12),
    Size = UDim2.new(0, 260, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
}, Hud)
new("UIListLayout", {
    SortOrder = Enum.SortOrder.LayoutOrder, HorizontalAlignment = Enum.HorizontalAlignment.Right,
}, ListHolder)
local hudRows = {}
onAccent(function(c) for _, r in pairs(hudRows) do r.bar.BackgroundColor3 = c end end)
local function refreshHud()
    ListHolder.Visible = HudOn
    for st, r in pairs(hudRows) do
        if not st.enabled or not HudOn then
            r.frame:Destroy()
            hudRows[st] = nil
        end
    end
    if not HudOn then return end
    for _, st in ipairs(StateList) do
        if st.enabled and not hudRows[st] then
            local w = TextService:GetTextSize(st.name, 13, Enum.Font.GothamMedium, Vector2.new(1000, 100)).X
            local row = new("Frame", {
                Size = UDim2.new(0, math.ceil(w) + 18, 0, 20), BackgroundColor3 = THEME.bg, BackgroundTransparency = 0.35,
                BorderSizePixel = 0, LayoutOrder = -math.floor(w),
            }, ListHolder)
            local bar = new("Frame", { Size = UDim2.new(0, 2, 1, 0), Position = UDim2.new(1, -2, 0, 0), BorderSizePixel = 0 }, row)
            bar.BackgroundColor3 = Accent
            label(row, {
                Size = UDim2.new(1, -10, 1, 0), Text = st.name, Font = Enum.Font.GothamMedium, TextSize = 13,
                TextXAlignment = Enum.TextXAlignment.Right,
            })
            hudRows[st] = { frame = row, bar = bar }
        end
    end
end

-- menu root: dim backdrop + a scaled stage that holds the draggable category panels
local Root = new("Frame", {
    Name = "Root", Size = UDim2.new(1, 0, 1, 0), BackgroundColor3 = Color3.new(0, 0, 0), BackgroundTransparency = 1,
    BorderSizePixel = 0, Visible = false,
}, ScreenGui)
local Stage = new("Frame", {
    Name = "Stage", AnchorPoint = Vector2.new(0.5, 0), Position = UDim2.new(0.5, 0, 0, 70),
    Size = UDim2.new(0, DESIGN_W, 0, DESIGN_H), BackgroundTransparency = 1,
}, Root)
local StageScale = new("UIScale", { Scale = 1 }, Stage)

-- top bar: brand, search, route chips, unload
local TopBar = new("Frame", {
    Name = "TopBar", AnchorPoint = Vector2.new(0.5, 0), Position = UDim2.new(0.5, 0, 0, 14),
    Size = UDim2.new(0, 620, 0, 38), BackgroundColor3 = THEME.side, BorderSizePixel = 0,
}, Root)
rounded(TopBar, 9)
new("UIStroke", { Color = THEME.stroke, Thickness = 1 }, TopBar)
local brand = label(TopBar, {
    Size = UDim2.new(0, 58, 1, 0), Position = UDim2.new(0, 14, 0, 0), Text = "NOVA", Font = Enum.Font.GothamBlack, TextSize = 15,
})
onAccent(function(c) brand.TextColor3 = c end)
local SearchWrap = new("Frame", {
    Size = UDim2.new(0, 210, 0, 26), Position = UDim2.new(0, 76, 0.5, -13), BackgroundColor3 = THEME.field, BorderSizePixel = 0,
}, TopBar)
rounded(SearchWrap, 7)
local SearchBox = new("TextBox", {
    Size = UDim2.new(1, -20, 1, 0), Position = UDim2.new(0, 10, 0, 0), BackgroundTransparency = 1,
    Text = "", PlaceholderText = "search modules", PlaceholderColor3 = THEME.dim, ClearTextOnFocus = false,
    Font = Enum.Font.Gotham, TextSize = 12, TextColor3 = THEME.text, TextXAlignment = Enum.TextXAlignment.Left,
}, SearchWrap)
local Chips = new("Frame", {
    Size = UDim2.new(0, 200, 0, 20), Position = UDim2.new(0, 298, 0.5, -10), BackgroundTransparency = 1,
}, TopBar)
new("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 4) }, Chips)
local chipLabels = {}
for _, name in ipairs({ "ATK", "PLACE", "BREAK" }) do
    local l = label(Chips, {
        Size = UDim2.new(0, 62, 1, 0), Text = name, Font = Enum.Font.GothamBold, TextSize = 10,
        TextXAlignment = Enum.TextXAlignment.Center, BackgroundTransparency = 0, BackgroundColor3 = THEME.field,
    })
    rounded(l, 5)
    chipLabels[name] = l
end
local UnloadBtn = new("TextButton", {
    Size = UDim2.new(0, 64, 0, 24), Position = UDim2.new(1, -76, 0.5, -12), BackgroundColor3 = THEME.field,
    BorderSizePixel = 0, Text = "UNLOAD", Font = Enum.Font.GothamBold, TextSize = 10, TextColor3 = THEME.warn,
    AutoButtonColor = true,
}, TopBar)
rounded(UnloadBtn, 6)
label(Root, {
    Size = UDim2.new(0, 700, 0, 18), Position = UDim2.new(0, 14, 1, -26), TextSize = 10, TextColor3 = THEME.dim,
    Text = MENU_KEY.Name .. " menu  |  " .. PANIC_KEY.Name .. " unload  |  L-click toggle  |  R-click options  |  M-click bind",
})

-- tooltip
local Tip = new("TextLabel", {
    Name = "tip", AutomaticSize = Enum.AutomaticSize.XY, Size = UDim2.new(0, 0, 0, 0), BackgroundColor3 = THEME.bg,
    BorderSizePixel = 0, TextColor3 = THEME.text, Font = Enum.Font.Gotham, TextSize = 11, Text = "",
    TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, Visible = false, ZIndex = 500,
}, ScreenGui)
rounded(Tip, 6)
new("UIStroke", { Color = THEME.stroke, Thickness = 1 }, Tip)
new("UIPadding", {
    PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8), PaddingTop = UDim.new(0, 5), PaddingBottom = UDim.new(0, 5),
}, Tip)
local function showTip(text, x, y)
    Tip.Text = text
    Tip.Position = UDim2.fromOffset(x + 14, y + 16)
    Tip.Visible = true
end
local function hideTip() Tip.Visible = false end

-- category panels (draggable)
local Panels, winDrag = {}, {}
local zCounter = 10
local function makePanel(name, x, w)
    local p = new("Frame", {
        Name = name, Position = UDim2.fromOffset(x, 0), Size = UDim2.new(0, w, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundColor3 = THEME.side, BorderSizePixel = 0, ClipsDescendants = true,
    }, Stage)
    rounded(p, 8)
    new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder }, p)
    local head = new("Frame", { Size = UDim2.new(1, 0, 0, 36), BackgroundColor3 = THEME.bg, BorderSizePixel = 0, LayoutOrder = 0 }, p)
    label(head, {
        Size = UDim2.new(1, -50, 1, -2), Position = UDim2.new(0, 12, 0, 0), Text = string.upper(name),
        Font = Enum.Font.GothamBold, TextSize = 12,
    })
    local count = label(head, {
        Size = UDim2.new(0, 22, 0, 16), Position = UDim2.new(1, -32, 0.5, -8), Text = "", Font = Enum.Font.GothamBold,
        TextSize = 10, TextXAlignment = Enum.TextXAlignment.Center, BackgroundTransparency = 0, Visible = false,
        TextColor3 = Color3.new(1, 1, 1),
    })
    rounded(count, 8)
    onAccent(function(c) count.BackgroundColor3 = c end)
    local line = new("Frame", { Size = UDim2.new(1, 0, 0, 2), Position = UDim2.new(0, 0, 1, -2), BorderSizePixel = 0 }, head)
    onAccent(function(c) line.BackgroundColor3 = c end)
    head.InputBegan:Connect(function(i)
        if i.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
        zCounter += 1
        p.ZIndex = zCounter
        local startMouse = Vector2.new(i.Position.X, i.Position.Y)
        local startPos = p.Position
        for _, c in ipairs(winDrag) do c:Disconnect() end
        table.clear(winDrag)
        table.insert(winDrag, UserInputService.InputChanged:Connect(function(m)
            if m.UserInputType == Enum.UserInputType.MouseMovement then
                local d = (Vector2.new(m.Position.X, m.Position.Y) - startMouse) / math.max(StageScale.Scale, 0.1)
                p.Position = UDim2.fromOffset(startPos.X.Offset + d.X, startPos.Y.Offset + d.Y)
            end
        end))
        table.insert(winDrag, UserInputService.InputEnded:Connect(function(e)
            if e.UserInputType == Enum.UserInputType.MouseButton1 then
                for _, c in ipairs(winDrag) do c:Disconnect() end
                table.clear(winDrag)
            end
        end))
    end)
    return { frame = p, count = count }
end
for i, name in ipairs(CATEGORIES) do
    Panels[name] = makePanel(name, (i - 1) * (PANEL_W + PANEL_GAP), PANEL_W)
end
Panels.Setup = makePanel("Setup", #CATEGORIES * (PANEL_W + PANEL_GAP), 400)

local function makePage(parent)
    local sf = new("ScrollingFrame", {
        Size = UDim2.new(1, 0, 0, 440), BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 3,
        ScrollBarImageColor3 = THEME.stroke, CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y, LayoutOrder = 1,
    }, parent)
    new("UIPadding", {
        PaddingTop = UDim.new(0, 12), PaddingBottom = UDim.new(0, 12), PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 14),
    }, sf)
    new("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, sf)
    return sf
end
local SetupPage = makePage(Panels.Setup.frame)

-- toasts
local ToastHolder = new("Frame", {
    Name = "Toasts", AnchorPoint = Vector2.new(1, 1), Position = UDim2.new(1, -14, 1, -14),
    Size = UDim2.new(0, 290, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
}, ScreenGui)
new("UIListLayout", {
    Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder,
    VerticalAlignment = Enum.VerticalAlignment.Bottom, HorizontalAlignment = Enum.HorizontalAlignment.Right,
}, ToastHolder)
notify = function(text)
    if unloaded then return end
    local t = new("Frame", {
        Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = THEME.card,
        BorderSizePixel = 0,
    }, ToastHolder)
    rounded(t, 7)
    new("UIStroke", { Color = THEME.stroke, Thickness = 1 }, t)
    local bar = new("Frame", { Size = UDim2.new(0, 3, 1, -10), Position = UDim2.new(0, 5, 0, 5), BorderSizePixel = 0 }, t)
    rounded(bar, 2)
    bar.BackgroundColor3 = Accent
    local l = label(t, {
        Size = UDim2.new(1, -24, 0, 0), Position = UDim2.new(0, 16, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
        Text = text, TextWrapped = true,
    })
    new("UIPadding", { PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8) }, l)
    task.delay(4, function() if t.Parent then t:Destroy() end end)
end

local function fitScale()
    local cam = workspace.CurrentCamera
    local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
    return math.clamp(math.min((vp.X - 24) / DESIGN_W, (vp.Y - 96) / DESIGN_H), 0.45, 1)
end

local function setMenu(open)
    menuOpen = open
    local ti = TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
    local base = fitScale()
    if open then
        StageScale.Scale = base * 0.96
        Root.Visible = true
        TweenService:Create(Root, ti, { BackgroundTransparency = 0.55 }):Play()
        TweenService:Create(StageScale, ti, { Scale = base }):Play()
    else
        hideTip()
        TweenService:Create(Root, ti, { BackgroundTransparency = 1 }):Play()
        task.delay(0.2, function()
            if not menuOpen and Root.Parent then Root.Visible = false end
        end)
    end
end

-- switch widget
local function makeSwitch(parent, pos, onToggle)
    local sw = new("TextButton", {
        Size = UDim2.new(0, 38, 0, 20), Position = pos, BackgroundColor3 = THEME.off, BorderSizePixel = 0,
        Text = "", AutoButtonColor = false,
    }, parent)
    rounded(sw, 10)
    local knob = new("Frame", {
        Size = UDim2.new(0, 14, 0, 14), Position = UDim2.new(0, 3, 0.5, -7), BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0,
    }, sw)
    rounded(knob, 7)
    local state = false
    local api = { button = sw }
    function api.set(on)
        state = on
        local ti = TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
        TweenService:Create(knob, ti, { Position = on and UDim2.new(1, -17, 0.5, -7) or UDim2.new(0, 3, 0.5, -7) }):Play()
        TweenService:Create(sw, ti, { BackgroundColor3 = on and Accent or THEME.off }):Play()
    end
    onAccent(function(c) if state then sw.BackgroundColor3 = c end end)
    sw.MouseButton1Click:Connect(onToggle)
    return api
end

-- ============================================================
-- MODULE SYSTEM
-- ============================================================
local bindingFor = nil

local CAP_NAMES = { place = "place route", ["break"] = "break route", ownbed = "own-bed mark", attack = "attack route" }
local function missingNeeds(def)
    local out = {}
    for _, need in ipairs(def.needs or {}) do
        local cap = need:match("^cap:(.+)$")
        local key = need:match("^env%.(.+)$")
        if cap then
            if not hasCap(cap) then table.insert(out, CAP_NAMES[cap] or cap) end
        elseif key then
            if env[key] == nil then table.insert(out, key) end
        end
    end
    return out
end

local function updateCounts()
    local counts = {}
    for _, st in ipairs(StateList) do
        if st.enabled then counts[st.def.cat] = (counts[st.def.cat] or 0) + 1 end
    end
    for _, cat in ipairs(CATEGORIES) do
        local p = Panels[cat]
        local n = counts[cat] or 0
        p.count.Text = n > 0 and tostring(n) or ""
        p.count.Visible = n > 0
    end
    refreshHud()
end

local function applyFilter()
    local q = SearchBox.Text:lower()
    local shown = {}
    for _, st in ipairs(StateList) do
        local vis = q == "" or st.name:lower():find(q, 1, true) ~= nil or (st.def.desc or ""):lower():find(q, 1, true) ~= nil
        st.card.Visible = vis
        if vis then shown[st.def.cat] = true end
    end
    for name, p in pairs(Panels) do
        if name == "Setup" then
            p.frame.Visible = q == ""
        else
            p.frame.Visible = q == "" or shown[name] == true
        end
    end
end
SearchBox:GetPropertyChangedSignal("Text"):Connect(applyFilter)

local function setEnabled(st, on)
    if st.enabled == on then return end
    if on then
        local miss = missingNeeds(st.def)
        if #miss > 0 then
            notify(st.name .. " needs: " .. table.concat(miss, ", ") .. " (see Setup)")
            return
        end
        st.enabled = true
        st.accum, st.errs = 0, 0
        if st.def.onEnable then
            local ok, err = pcall(st.def.onEnable, st)
            if not ok then
                st.enabled = false
                if st.def.onDisable then pcall(st.def.onDisable, st) end
                notify(st.name .. " failed to start: " .. tostring(err))
                st.refresh()
                return
            end
        end
    else
        st.enabled = false
        if st.def.onDisable then pcall(st.def.onDisable, st) end
    end
    st.refresh()
end

local function runLoop(kind, dt)
    for _, st in ipairs(StateList) do
        local def = st.def
        if st.enabled and def.step and (def.loop or "heartbeat") == kind then
            local stepDt, run = dt, true
            if def.interval then
                st.accum += dt
                if st.accum < def.interval then
                    run = false
                else
                    stepDt, st.accum = st.accum, 0
                end
            end
            if run then
                local ok, err = pcall(def.step, st, stepDt)
                if ok then
                    st.errs = 0
                else
                    st.errs += 1
                    if st.errs >= 3 then
                        setEnabled(st, false)
                        notify(st.name .. " disabled after repeated errors: " .. tostring(err))
                    end
                end
            end
        end
    end
end
bind(RunService.Heartbeat, function(dt) runLoop("heartbeat", dt) end)
bind(RunService.RenderStepped, function(dt) runLoop("render", dt) end)

local function slider(key, text, min, max, default, int)
    return { type = "slider", key = key, label = text, min = min, max = max, default = default, int = int or false }
end
local function check(key, text, default)
    return { type = "checkbox", key = key, label = text, default = default }
end

local function fmt(def, v)
    return def.int and tostring(v) or string.format("%.2f", v)
end

local function addSlider(body, st, def, order)
    local row = new("Frame", { Size = UDim2.new(1, 0, 0, 38), BackgroundTransparency = 1, LayoutOrder = order }, body)
    label(row, { Size = UDim2.new(1, -60, 0, 16), Text = def.label, TextColor3 = THEME.dim, TextSize = 11 })
    local value = st.s[def.key]
    local valueLabel = label(row, {
        Size = UDim2.new(0, 60, 0, 16), Position = UDim2.new(1, -60, 0, 0), Text = fmt(def, value),
        Font = Enum.Font.GothamBold, TextSize = 11, TextXAlignment = Enum.TextXAlignment.Right,
    })
    local track = new("Frame", {
        Size = UDim2.new(1, 0, 0, 5), Position = UDim2.new(0, 0, 0, 26), BackgroundColor3 = THEME.off, BorderSizePixel = 0,
    }, row)
    rounded(track, 3)
    local range = def.max - def.min
    local rel0 = range > 0 and (value - def.min) / range or 0
    local fill = new("Frame", { Size = UDim2.new(rel0, 0, 1, 0), BorderSizePixel = 0 }, track)
    rounded(fill, 3)
    onAccent(function(c) fill.BackgroundColor3 = c end)
    local thumb = new("Frame", {
        Size = UDim2.new(0, 11, 0, 11), Position = UDim2.new(rel0, -5, 0.5, -5), BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0,
    }, track)
    rounded(thumb, 6)

    local function setFromX(mx)
        local rel = math.clamp((mx - track.AbsolutePosition.X) / math.max(1, track.AbsoluteSize.X), 0, 1)
        local raw = def.min + range * rel
        local v = def.int and math.floor(raw + 0.5) or (math.floor(raw * 100 + 0.5) / 100)
        v = math.clamp(v, def.min, def.max)
        st.s[def.key] = v
        local r = range > 0 and (v - def.min) / range or 0
        fill.Size = UDim2.new(r, 0, 1, 0)
        thumb.Position = UDim2.new(r, -5, 0.5, -5)
        valueLabel.Text = fmt(def, v)
        scheduleSave()
    end
    local hit = new("TextButton", {
        Size = UDim2.new(1, 0, 0, 20), Position = UDim2.new(0, 0, 0, 18), BackgroundTransparency = 1, Text = "",
    }, row)
    hit.InputBegan:Connect(function(i)
        if i.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
        for _, c in ipairs(dragConns) do c:Disconnect() end
        table.clear(dragConns)
        setFromX(i.Position.X)
        table.insert(dragConns, UserInputService.InputChanged:Connect(function(m)
            if m.UserInputType == Enum.UserInputType.MouseMovement then setFromX(m.Position.X) end
        end))
        table.insert(dragConns, UserInputService.InputEnded:Connect(function(e)
            if e.UserInputType == Enum.UserInputType.MouseButton1 then
                for _, c in ipairs(dragConns) do c:Disconnect() end
                table.clear(dragConns)
            end
        end))
    end)
end

local function addCheckbox(body, st, def, order)
    local row = new("Frame", { Size = UDim2.new(1, 0, 0, 26), BackgroundTransparency = 1, LayoutOrder = order }, body)
    label(row, { Size = UDim2.new(1, -50, 1, 0), Text = def.label, TextColor3 = THEME.dim, TextSize = 11 })
    local sw
    sw = makeSwitch(row, UDim2.new(1, -38, 0.5, -10), function()
        st.s[def.key] = not st.s[def.key]
        sw.set(st.s[def.key])
        scheduleSave()
    end)
    sw.set(st.s[def.key])
end

local moduleCount = 0
local function register(def)
    local st = { name = def.name, def = def, enabled = false, s = {}, accum = 0, errs = 0 }
    for _, d in ipairs(def.settings or {}) do st.s[d.key] = d.default end
    local saved = Saved[def.name]
    if type(saved) == "table" then
        if type(saved.settings) == "table" then
            for _, d in ipairs(def.settings or {}) do
                local v = saved.settings[d.key]
                if d.type == "slider" and type(v) == "number" then
                    st.s[d.key] = math.clamp(v, d.min, d.max)
                elseif d.type == "checkbox" and type(v) == "boolean" then
                    st.s[d.key] = v
                end
            end
        end
        if type(saved.key) == "string" then
            local ok, kc = pcall(function() return Enum.KeyCode[saved.key] end)
            if ok and kc then st.key = kc end
        end
    end
    States[def.name] = st
    table.insert(StateList, st)
    moduleCount += 1
    st.order = moduleCount

    local panel = Panels[def.cat]
    assert(panel, "unknown category " .. tostring(def.cat))
    local card = new("Frame", {
        Name = def.name, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = THEME.row,
        BorderSizePixel = 0, LayoutOrder = moduleCount,
    }, panel.frame)
    new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder }, card)
    st.card = card

    local header = new("TextButton", {
        Size = UDim2.new(1, 0, 0, 32), BackgroundColor3 = THEME.row, BorderSizePixel = 0, Text = "",
        AutoButtonColor = false, LayoutOrder = 1,
    }, card)
    local nameLabel = label(header, {
        Size = UDim2.new(1, -90, 1, 0), Position = UDim2.new(0, 12, 0, 0), Text = def.name,
        Font = Enum.Font.GothamMedium, TextSize = 13,
    })
    st.keyTag = label(header, {
        Size = UDim2.new(0, 56, 1, 0), Position = UDim2.new(1, -78, 0, 0), Text = "", TextSize = 10,
        TextColor3 = THEME.dim, TextXAlignment = Enum.TextXAlignment.Right, TextTruncate = Enum.TextTruncate.AtEnd,
    })
    local chevron = label(header, {
        Size = UDim2.new(0, 18, 1, 0), Position = UDim2.new(1, -20, 0, 0), Text = ">", Font = Enum.Font.GothamBold,
        TextSize = 11, TextColor3 = THEME.dim, TextXAlignment = Enum.TextXAlignment.Center,
    })

    local body = new("Frame", {
        Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = THEME.bg,
        BorderSizePixel = 0, Visible = false, LayoutOrder = 2,
    }, card)
    new("UIPadding", {
        PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12), PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 10),
    }, body)
    new("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }, body)
    local order = 1
    for _, d in ipairs(def.settings or {}) do
        if d.type == "slider" then addSlider(body, st, d, order) else addCheckbox(body, st, d, order) end
        order += 1
    end
    local keyRow = new("Frame", { Size = UDim2.new(1, 0, 0, 26), BackgroundTransparency = 1, LayoutOrder = order }, body)
    label(keyRow, { Size = UDim2.new(1, -90, 1, 0), Text = "Keybind", TextColor3 = THEME.dim, TextSize = 11 })
    st.keyBtn = new("TextButton", {
        Size = UDim2.new(0, 84, 0, 22), Position = UDim2.new(1, -84, 0.5, -11), BackgroundColor3 = THEME.field,
        BorderSizePixel = 0, Text = "none", Font = Enum.Font.GothamMedium, TextSize = 11, TextColor3 = THEME.text,
    }, keyRow)
    rounded(st.keyBtn, 6)
    st.keyBtn.MouseButton1Click:Connect(function()
        bindingFor = st
        st.keyBtn.Text = "press key..."
    end)

    local hovering = false
    local function paint()
        header.BackgroundColor3 = st.enabled and Accent or (hovering and THEME.rowHover or THEME.row)
        nameLabel.TextColor3 = st.enabled and Color3.new(1, 1, 1) or (hovering and THEME.text or Color3.fromRGB(176, 176, 190))
    end
    local function tipText()
        local t = def.desc or ""
        local miss = missingNeeds(def)
        if #miss > 0 then t = t .. "\nneeds setup: " .. table.concat(miss, ", ") end
        return t .. "\nright-click: options | middle-click: bind key"
    end
    header.MouseEnter:Connect(function(x, y)
        hovering = true
        paint()
        showTip(tipText(), x, y)
    end)
    header.MouseMoved:Connect(function(x, y)
        if Tip.Visible then Tip.Position = UDim2.fromOffset(x + 14, y + 16) end
    end)
    header.MouseLeave:Connect(function()
        hovering = false
        paint()
        hideTip()
    end)
    header.MouseButton1Click:Connect(function() setEnabled(st, not st.enabled) end)
    local expanded = false
    header.MouseButton2Click:Connect(function()
        expanded = not expanded
        body.Visible = expanded
        chevron.Rotation = expanded and 90 or 0
    end)
    header.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton3 then
            bindingFor = st
            notify("press a key for " .. def.name .. " (Esc clears)")
        end
    end)

    function st.refresh()
        local miss = missingNeeds(def)
        if #miss > 0 then
            st.keyTag.Text = "setup"
            st.keyTag.TextColor3 = THEME.warn
        else
            st.keyTag.Text = st.key and ("[" .. st.key.Name .. "]") or ""
            st.keyTag.TextColor3 = st.enabled and Color3.new(1, 1, 1) or THEME.dim
        end
        st.keyBtn.Text = st.key and st.key.Name or "none"
        paint()
        updateCounts()
    end
    onAccent(function() st.refresh() end)
    return st
end

-- ============================================================
-- SETUP PAGE
-- ============================================================
local function section(text, order)
    return label(SetupPage, {
        Size = UDim2.new(1, 0, 0, 22), Text = string.upper(text), Font = Enum.Font.GothamBold, TextSize = 10,
        TextColor3 = THEME.dim, LayoutOrder = order,
    })
end

local function setupRow(order, title)
    local row = new("Frame", { Size = UDim2.new(1, 0, 0, 58), BackgroundColor3 = THEME.card, BorderSizePixel = 0, LayoutOrder = order }, SetupPage)
    rounded(row, 9)
    new("UIStroke", { Color = THEME.stroke, Thickness = 1 }, row)
    label(row, { Size = UDim2.new(1, -170, 0, 18), Position = UDim2.new(0, 12, 0, 8), Text = title, Font = Enum.Font.GothamBold, TextSize = 12 })
    local status = label(row, {
        Size = UDim2.new(1, -24, 0, 18), Position = UDim2.new(0, 12, 0, 32), Text = "", TextSize = 10, TextColor3 = THEME.dim,
        TextTruncate = Enum.TextTruncate.AtEnd,
    })
    return row, status
end

local function smallButton(parent, text, pos, width, fn)
    local b = new("TextButton", {
        Size = UDim2.new(0, width, 0, 22), Position = pos, BackgroundColor3 = THEME.field, BorderSizePixel = 0,
        Text = text, Font = Enum.Font.GothamMedium, TextSize = 11, TextColor3 = THEME.text,
    }, parent)
    rounded(b, 6)
    b.MouseButton1Click:Connect(fn)
    return b
end

section("Game routes (learned from your own actions)", 1)
local routeStatus = {}
local function routeRow(order, title, mode, key, clearFn)
    local row, status = setupRow(order, title)
    smallButton(row, "Learn", UDim2.new(1, -140, 0, 8), 62, function() startLearn(mode) end)
    smallButton(row, "Clear", UDim2.new(1, -70, 0, 8), 58, function()
        clearFn()
        refreshRoutes()
    end)
    routeStatus[key] = status
end
routeRow(2, "Attack", "attack", "attack", function() Routes.attack = nil end)
routeRow(3, "Place block", "place", "place", function()
    Routes.place, Routes.bs, Routes.origin, Routes.delta, Routes.placeNote = nil, nil, nil, nil, nil
end)
routeRow(4, "Break block", "break", "break", function() Routes.breakb = nil end)

local bedRow, bedStatus = setupRow(5, "Own bed")
smallButton(bedRow, "Mark", UDim2.new(1, -140, 0, 8), 62, function()
    local char, hrp = localParts()
    if not char then notify("no living character") return end
    BedTracker:acquire()
    local best, bd
    for part in pairs(BedTracker.items) do
        local d = (part.Position - hrp.Position).Magnitude
        if d <= 40 and (not bd or d < bd) then best, bd = part, d end
    end
    BedTracker:release()
    if not best then notify("no bed within 40 studs; stand next to your bed (check Game.isBed names in Dex)") return end
    Routes.ownBedPos = best.Position
    notify("own bed marked")
    refreshRoutes()
end)
smallButton(bedRow, "Clear", UDim2.new(1, -70, 0, 8), 58, function()
    Routes.ownBedPos = nil
    refreshRoutes()
end)

section("Theme", 6)
local themeRow = new("Frame", { Size = UDim2.new(1, 0, 0, 40), BackgroundColor3 = THEME.card, BorderSizePixel = 0, LayoutOrder = 7 }, SetupPage)
rounded(themeRow, 9)
new("UIStroke", { Color = THEME.stroke, Thickness = 1 }, themeRow)
new("UIListLayout", {
    FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 8), VerticalAlignment = Enum.VerticalAlignment.Center,
}, themeRow)
new("UIPadding", { PaddingLeft = UDim.new(0, 12) }, themeRow)
for _, name in ipairs({ "Nova", "Rose", "Violet", "Cyan", "Lime" }) do
    local b = new("TextButton", {
        Size = UDim2.new(0, 62, 0, 24), BackgroundColor3 = ACCENTS[name], BorderSizePixel = 0, Text = name,
        Font = Enum.Font.GothamBold, TextSize = 11, TextColor3 = Color3.new(1, 1, 1),
    }, themeRow)
    rounded(b, 6)
    b.MouseButton1Click:Connect(function() setAccent(name) end)
end

section("Status", 8)
local infoRow, infoStatus = setupRow(9, "Environment")
infoStatus.Text = string.format("capture hook: %s | config saving: %s | mouse move: %s | drawing: %s",
    hookReady and "ready" or "unavailable", canFS and "on" or "off",
    env.mousemoverel and "yes" or "no", env.Drawing and "yes" or "no")

section("HUD", 10)
local hudRow = new("Frame", { Size = UDim2.new(1, 0, 0, 40), BackgroundColor3 = THEME.card, BorderSizePixel = 0, LayoutOrder = 11 }, SetupPage)
rounded(hudRow, 9)
new("UIStroke", { Color = THEME.stroke, Thickness = 1 }, hudRow)
label(hudRow, { Size = UDim2.new(1, -70, 1, 0), Position = UDim2.new(0, 12, 0, 0), Text = "Show enabled-module list", TextSize = 12 })
local hudSwitch
hudSwitch = makeSwitch(hudRow, UDim2.new(1, -50, 0.5, -10), function()
    HudOn = not HudOn
    hudSwitch.set(HudOn)
    refreshHud()
    scheduleSave()
end)
hudSwitch.set(HudOn)

local function routeText(r, extra)
    local path = r.remote and r.remote.Parent and r.remote:GetFullName() or "?"
    return path .. " | " .. (extra and (extra .. " | ") or "") .. (r.summary or "")
end

refreshRoutes = function()
    local listening = Learn and Learn.mode or nil
    local function set(key, text)
        local s = routeStatus[key]
        if not s then return end
        if listening == key then
            s.Text = "listening: " .. (LEARN_HINTS[key] or "")
            s.TextColor3 = Accent
        else
            s.Text = text
            s.TextColor3 = THEME.dim
        end
    end
    set("attack", Game.attack and "manual override (Game.attack)"
        or (Routes.attack and routeText(Routes.attack) or "not learned; KillAura/Reach fall back to Tool:Activate"))
    set("place", (Game.placeBlock and "manual override (Game.placeBlock)")
        or (Routes.place and routeText(Routes.place, string.format("bs %.2f, %s", Routes.bs or 0, Routes.placeNote or ""))
        or "not learned; Scaffold is gated"))
    set("break", Game.breakBlock and "manual override (Game.breakBlock)"
        or (Routes.breakb and routeText(Routes.breakb) or "not learned; BedNuker is gated"))
    bedStatus.Text = Game.isOwnBed and "manual override (Game.isOwnBed)"
        or (Routes.ownBedPos and string.format("marked near %d, %d, %d", Routes.ownBedPos.X, Routes.ownBedPos.Y, Routes.ownBedPos.Z)
        or "not marked; BedNuker is gated")
    chipLabels.ATK.TextColor3 = hasCap("attack") and THEME.good or THEME.dim
    chipLabels.PLACE.TextColor3 = hasCap("place") and THEME.good or THEME.dim
    chipLabels.BREAK.TextColor3 = hasCap("break") and THEME.good or THEME.dim
    for _, st in ipairs(StateList) do
        if st.refresh then st.refresh() end
    end
end

-- ============================================================
-- COMBAT
-- ============================================================
register({
    name = "KillAura", cat = "Combat", loop = "heartbeat", desc = "Attacks the best target in range",
    settings = {
        slider("range", "Range (studs)", 5, LIMITS.KILLAURA_RANGE, 9, true),
        slider("cps", "Attacks per second", 1, LIMITS.CPS_MAX, 7, true),
        check("autoequip", "Auto equip best sword", true),
        check("clickonly", "Only while holding LMB", false),
        check("wallcheck", "Wall check", true),
        check("lowhp", "Prefer low HP", false),
    },
    step = function(st)
        local char, hrp, hum = localParts()
        if not char then return end
        if st.s.clickonly and (menuOpen or not lmbDown()) then return end
        local now = os.clock()
        if now < (st.nextAt or 0) then return end
        local origin = hrp.Position
        local best, bestKey
        for _, e in ipairs(enemies()) do
            local d = (e.hrp.Position - origin).Magnitude
            if d <= st.s.range then
                local key = st.s.lowhp and e.hum.Health or d
                if (not bestKey or key < bestKey) and (not st.s.wallcheck or hasLineOfSight(char, origin, e)) then
                    best, bestKey = e, key
                end
            end
        end
        if not best then return end
        if st.s.autoequip then
            local sw = bestSword(char)
            if sw then equip(hum, sw) end
        end
        if doAttack(best, char) then st.nextAt = now + 1 / st.s.cps end
    end,
})

register({
    name = "AimAssist", cat = "Combat", loop = "render", desc = "Pulls the crosshair toward the nearest target",
    needs = { "env.mousemoverel" },
    settings = {
        slider("fov", "FOV (pixels from center)", 50, 600, 200, true),
        slider("smoothness", "Smoothing (1 = off)", 0.1, 1, 0.45, false),
        check("holdlmb", "Only while holding LMB", true),
        check("head", "Aim at head", false),
    },
    onDisable = function(st) st.rx, st.ry = 0, 0 end,
    step = function(st, dt)
        if menuOpen or not windowFocused or typing() then return end
        if st.s.holdlmb and not lmbDown() then st.rx, st.ry = 0, 0 return end
        local cam = workspace.CurrentCamera
        if not cam then return end
        local center = cam.ViewportSize / 2
        local bestPos, bestDist = nil, st.s.fov
        for _, e in ipairs(enemies()) do
            local part = (st.s.head and e.head) or e.hrp
            local sp, on = cam:WorldToViewportPoint(part.Position)
            if on then
                local pos = Vector2.new(sp.X, sp.Y)
                local d = (pos - center).Magnitude
                if d < bestDist then bestDist, bestPos = d, pos end
            end
        end
        if not bestPos then st.rx, st.ry = 0, 0 return end
        local locked = UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter
        local ref = locked and center or UserInputService:GetMouseLocation()
        local alpha = 1 - st.s.smoothness ^ (math.min(dt, 0.1) * 60)
        local dx = (bestPos.X - ref.X) * alpha + (st.rx or 0)
        local dy = (bestPos.Y - ref.Y) * alpha + (st.ry or 0)
        local ix = dx >= 0 and math.floor(dx) or math.ceil(dx)
        local iy = dy >= 0 and math.floor(dy) or math.ceil(dy)
        st.rx, st.ry = dx - ix, dy - iy
        if ix ~= 0 or iy ~= 0 then env.mousemoverel(ix, iy) end
    end,
})

register({
    name = "AutoClicker", cat = "Combat", loop = "heartbeat", desc = "Repeats your held tool's click",
    settings = {
        slider("cps", "Clicks per second", 1, LIMITS.CPS_MAX, 8, true),
        check("holdlmb", "Only while holding LMB", true),
    },
    step = function(st)
        if menuOpen or not windowFocused or typing() then return end
        if st.s.holdlmb and not lmbDown() then return end
        local char = localParts()
        if not char then return end
        local tool = char:FindFirstChildOfClass("Tool")
        if not tool then return end
        local now = os.clock()
        if now < (st.nextAt or 0) then return end
        pcall(tool.Activate, tool)
        st.nextAt = now + 1 / st.s.cps
    end,
})

register({
    name = "Reach", cat = "Combat", loop = "heartbeat", desc = "Attacks past normal range while you click",
    settings = {
        slider("range", "Max range (studs)", 8, LIMITS.REACH_MAX, 12, true),
        slider("natural", "Normal range (studs)", 4, LIMITS.REACH_MAX, 8, true),
        slider("cps", "Attacks per second", 1, LIMITS.CPS_MAX, 7, true),
        check("wallcheck", "Wall check", true),
    },
    step = function(st)
        if menuOpen or not lmbDown() then return end
        local char, hrp = localParts()
        if not char then return end
        local now = os.clock()
        if now < (st.nextAt or 0) then return end
        local origin = hrp.Position
        local best, bestD
        for _, e in ipairs(enemies()) do
            local d = (e.hrp.Position - origin).Magnitude
            if d > st.s.natural and d <= st.s.range and (not bestD or d < bestD) then
                if not st.s.wallcheck or hasLineOfSight(char, origin, e) then best, bestD = e, d end
            end
        end
        if best and doAttack(best, char) then st.nextAt = now + 1 / st.s.cps end
    end,
})

register({
    name = "Velocity", cat = "Combat", loop = "heartbeat", desc = "Cuts knockback speed (Vape V4 Style)",
    settings = {
        slider("horizontal", "Horizontal reduction (%)", 0, 100, 30, true),
        slider("vertical", "Vertical reduction (%)", 0, 100, 30, true),
        slider("trigger", "Trigger speed", 20, 80, 45, true),
    },
    step = function(st)
        if os.clock() < Shared.noDampUntil then return end
        if States.Fly and States.Fly.enabled then return end
        local char, hrp = localParts()
        if not char then return end
        local v = hrp.AssemblyLinearVelocity
        if Vector3.new(v.X, 0, v.Z).Magnitude > st.s.trigger then
            local hKeep = 1 - (st.s.horizontal / 100)
            local vKeep = 1 - (st.s.vertical / 100)
            hrp.AssemblyLinearVelocity = Vector3.new(v.X * hKeep, v.Y * vKeep, v.Z * hKeep)
        end
    end,
})

local Orig = setmetatable({}, { __mode = "k" })
local function remember(part, kind)
    local o = Orig[part]
    if not o then
        o = { size = part.Size, trans = part.Transparency, collide = part.CanCollide, kind = kind }
        Orig[part] = o
    end
    return o
end
local function restoreKind(kind)
    local toRemove = {}
    for part, o in pairs(Orig) do
        if kind == nil or o.kind == kind then
            pcall(function()
                part.Size, part.Transparency, part.CanCollide = o.size, o.trans, o.collide
            end)
            table.insert(toRemove, part)
        end
    end
    for _, part in ipairs(toRemove) do Orig[part] = nil end
end

register({
    name = "HitBoxes", cat = "Combat", loop = "heartbeat", desc = "Enlarges enemy root parts (Safer for Bedwars)",
    settings = {
        slider("scale", "Scale", 1.2, LIMITS.HITBOX_SCALE, 1.4, false),
        check("player", "Expand player hitbox", true),
        check("head", "Also expand head", false),
        check("show", "Show box", false),
        check("sword", "Expand sword hitbox", false),
    },
    onDisable = function() restoreKind(nil) end,
    step = function(st)
        local s = st.s.scale
        if st.lastPlayer and not st.s.player then restoreKind("player") end
        if st.lastSword and not st.s.sword then restoreKind("tool") end
        st.lastPlayer, st.lastSword = st.s.player, st.s.sword
        if st.s.player then
            for _, e in ipairs(enemies()) do
                local o = remember(e.hrp, "player")
                local want = o.size * s
                if e.hrp.Size ~= want then e.hrp.Size = want end
                e.hrp.CanCollide = false
                e.hrp.Transparency = st.s.show and 0.75 or o.trans
                if st.s.head and e.head then
                    local ho = remember(e.head, "player")
                    local hw = ho.size * s
                    if e.head.Size ~= hw then e.head.Size = hw end
                    e.head.CanCollide = false
                end
            end
        end
        if st.s.sword then
            local char = LocalPlayer.Character
            if char then
                for _, tool in ipairs(char:GetChildren()) do
                    if tool:IsA("Tool") then
                        for _, part in ipairs(tool:GetDescendants()) do
                            if part:IsA("BasePart") then
                                local o = remember(part, "tool")
                                local want = o.size * s
                                if part.Size ~= want then part.Size = want end
                            end
                        end
                    end
                end
            end
        end
    end,
})

-- ============================================================
-- MOVEMENT
-- ============================================================
register({
    name = "Fly", cat = "Movement", loop = "render", desc = "Hover and fly with WASD, Space and Ctrl",
    settings = {
        slider("hspeed", "Horizontal speed", 20, LIMITS.FLY_HSPEED, 25, true),
        slider("vspeed", "Vertical speed", 5, LIMITS.FLY_VSPEED, 12, true),
    },
    onDisable = function()
        local _, hrp = localParts()
        if hrp then hrp.AssemblyLinearVelocity = Vector3.zero end
    end,
    step = function(st)
        local char, hrp = localParts()
        if not char then return end
        local cam = workspace.CurrentCamera
        local move, vert = Vector3.zero, 0
        if not typing() then
            local look, right = cam.CFrame.LookVector, cam.CFrame.RightVector
            local fwd = Vector3.new(look.X, 0, look.Z)
            local side = Vector3.new(right.X, 0, right.Z)
            fwd = fwd.Magnitude > 1e-3 and fwd.Unit or Vector3.zero
            side = side.Magnitude > 1e-3 and side.Unit or Vector3.zero
            if UserInputService:IsKeyDown(Enum.KeyCode.W) then move += fwd end
            if UserInputService:IsKeyDown(Enum.KeyCode.S) then move -= fwd end
            if UserInputService:IsKeyDown(Enum.KeyCode.A) then move -= side end
            if UserInputService:IsKeyDown(Enum.KeyCode.D) then move += side end
            if UserInputService:IsKeyDown(Enum.KeyCode.Space) then vert += st.s.vspeed end
            if UserInputService:IsKeyDown(Enum.KeyCode.LeftControl) then vert -= st.s.vspeed end
        end
        if move.Magnitude > 0 then move = move.Unit * st.s.hspeed end
        hrp.AssemblyLinearVelocity = Vector3.new(move.X, vert, move.Z)
    end,
})

local SpeedOrig = setmetatable({}, { __mode = "k" })
register({
    name = "Speed", cat = "Movement", loop = "heartbeat", desc = "Raises WalkSpeed",
    settings = { slider("value", "WalkSpeed", 16, LIMITS.SPEED_MAX, 20, true) },
    onDisable = function()
        local _, _, hum = localParts()
        if hum and SpeedOrig[hum] then
            hum.WalkSpeed = SpeedOrig[hum]
            SpeedOrig[hum] = nil
        end
    end,
    step = function(st)
        local char, _, hum = localParts()
        if not char then return end
        if not SpeedOrig[hum] then SpeedOrig[hum] = hum.WalkSpeed end
        hum.WalkSpeed = st.s.value
    end,
})

local scaffoldParams = RaycastParams.new()
scaffoldParams.FilterType = Enum.RaycastFilterType.Exclude
scaffoldParams.RespectCanCollide = true
register({
    name = "Scaffold", cat = "Movement", loop = "heartbeat", interval = 0.08, desc = "Places a block under your feet",
    needs = { "cap:place" },
    settings = { slider("gap", "Gap before placing (studs)", 1, 6, 2, true) },
    step = function(st)
        local char, hrp, hum = localParts()
        if not char then return end
        local bs = blockSizeNow()
        if not bs then return end
        local footY = hrp.Position.Y - (hum.HipHeight + hrp.Size.Y / 2)
        scaffoldParams.FilterDescendantsInstances = { char }
        local probe = Vector3.new(hrp.Position.X, footY + 0.2, hrp.Position.Z)
        if workspace:Raycast(probe, Vector3.new(0, -st.s.gap, 0), scaffoldParams) then return end
        local target = snapCenter(Vector3.new(hrp.Position.X, footY - bs / 2, hrp.Position.Z))
        if not finiteVec(target) then return end
        local now = os.clock()
        if st.lastTarget and (st.lastTarget - target).Magnitude < 0.01 and now - (st.lastAt or 0) < 0.35 then return end
        st.lastTarget, st.lastAt = target, now
        doPlace(target)
    end,
})

register({
    name = "NoFall", cat = "Movement", loop = "heartbeat", desc = "Clamps extreme downward velocity",
    step = function()
        local char, hrp = localParts()
        if not char then return end
        local v = hrp.AssemblyLinearVelocity
        if v.Y < LIMITS.NOFALL_THRESH then
            hrp.AssemblyLinearVelocity = Vector3.new(v.X, -20, v.Z)
        end
    end,
})

register({
    name = "LongJump", cat = "Movement", desc = "One forward launch each time you switch it on",
    settings = {
        slider("power", "Power", 30, 120, 70, true),
        slider("lift", "Lift", 10, 60, 35, true),
    },
    onEnable = function(st)
        local char, hrp = localParts()
        if not char then error("no living character") end
        local look = hrp.CFrame.LookVector
        local flat = Vector3.new(look.X, 0, look.Z)
        flat = flat.Magnitude > 1e-3 and flat.Unit or Vector3.zero
        hrp.AssemblyLinearVelocity = flat * st.s.power + Vector3.new(0, st.s.lift, 0)
        Shared.noDampUntil = os.clock() + 0.8
        task.delay(0.3, function()
            if st.enabled then setEnabled(st, false) end
        end)
    end,
})

register({
    name = "AntiVoid", cat = "Movement", loop = "heartbeat", desc = "Returns you to your last safe spot",
    settings = { slider("voidY", "Void Y", -300, 50, -50, true) },
    onEnable = function(st) st.safe, st.warned = nil, false end,
    step = function(st)
        local char, hrp, hum = localParts()
        if not char then return end
        local y = hrp.Position.Y
        if hum.FloorMaterial ~= Enum.Material.Air and y > st.s.voidY + 5 then
            st.safe = hrp.CFrame
        elseif y < st.s.voidY then
            if st.safe then
                hrp.AssemblyLinearVelocity = Vector3.zero
                hrp.CFrame = st.safe + Vector3.new(0, 4, 0)
            elseif not st.warned then
                st.warned = true
                notify("AntiVoid: no safe position recorded yet")
            end
        end
    end,
})

-- ============================================================
-- VISUALS
-- ============================================================
local function destroyAll(map)
    for k, o in pairs(map) do
        pcall(function() o:Destroy() end)
        map[k] = nil
    end
end

register({
    name = "PlayerESP", cat = "Visuals", loop = "heartbeat", interval = 0.1, desc = "Highlights players through walls",
    settings = {
        slider("range", "Range (studs)", 50, 1000, 500, true),
        check("showteam", "Show teammates", false),
    },
    onEnable = function(st) st.hl = {} end,
    onDisable = function(st) if st.hl then destroyAll(st.hl) end end,
    step = function(st)
        local _, hrp = localParts()
        local seen = {}
        for _, p in ipairs(Players:GetPlayers()) do
            if p ~= LocalPlayer then
                local mate = isTeammate(p)
                local c = p.Character
                local r = c and c:FindFirstChild("HumanoidRootPart")
                if r and (st.s.showteam or not mate)
                    and (not hrp or (hrp.Position - r.Position).Magnitude <= st.s.range) then
                    local hl = st.hl[p]
                    if hl and not hl.Parent then
                        hl = nil
                        st.hl[p] = nil
                    end
                    if not hl or hl.Adornee ~= c then
                        if hl then hl:Destroy() end
                        hl = new("Highlight", {
                            Adornee = c, FillTransparency = 0.7, OutlineTransparency = 0.1,
                            OutlineColor = Color3.fromRGB(255, 255, 255),
                            DepthMode = Enum.HighlightDepthMode.AlwaysOnTop,
                        }, EspFolder)
                        st.hl[p] = hl
                    end
                    hl.FillColor = mate and THEME.good or Accent
                    seen[p] = true
                end
            end
        end
        for p, hl in pairs(st.hl) do
            if not seen[p] then hl:Destroy() st.hl[p] = nil end
        end
    end,
})

register({
    name = "Nametags", cat = "Visuals", loop = "heartbeat", interval = 0.1, desc = "Name, health and distance above players",
    settings = {
        slider("range", "Range (studs)", 50, 1000, 400, true),
        check("showteam", "Show teammates", false),
    },
    onEnable = function(st) st.tags = {} end,
    onDisable = function(st) if st.tags then destroyAll(st.tags) end end,
    step = function(st)
        local _, hrp = localParts()
        local seen = {}
        for _, p in ipairs(Players:GetPlayers()) do
            if p ~= LocalPlayer and (st.s.showteam or not isTeammate(p)) then
                local e = makeEntity(p)
                if e then
                    local dist = hrp and (hrp.Position - e.hrp.Position).Magnitude or 0
                    if dist <= st.s.range then
                        local adornee = e.head or e.hrp
                        local bb = st.tags[p]
                        if bb and not bb.Parent then
                            bb = nil
                            st.tags[p] = nil
                        end
                        if not bb or bb.Adornee ~= adornee then
                            if bb then bb:Destroy() end
                            bb = new("BillboardGui", {
                                Size = UDim2.new(0, 150, 0, 34), StudsOffset = Vector3.new(0, 2.6, 0), AlwaysOnTop = true,
                                Adornee = adornee,
                            }, EspFolder)
                            label(bb, {
                                Name = "t", Size = UDim2.new(1, 0, 1, 0), Font = Enum.Font.GothamBold, TextSize = 12,
                                TextXAlignment = Enum.TextXAlignment.Center, TextStrokeTransparency = 0.4,
                            })
                            st.tags[p] = bb
                        end
                        local t = bb:FindFirstChild("t")
                        if t then
                            t.Text = string.format("%s\n%d hp | %d studs", p.DisplayName, math.floor(e.hum.Health), math.floor(dist))
                            t.TextColor3 = isTeammate(p) and THEME.good or Accent
                        end
                        seen[p] = true
                    end
                end
            end
        end
        for p, bb in pairs(st.tags) do
            if not seen[p] then bb:Destroy() st.tags[p] = nil end
        end
    end,
})

register({
    name = "BedESP", cat = "Visuals", loop = "heartbeat", interval = 0.25, desc = "Highlights beds through walls",
    onEnable = function(st) st.hl = {} BedTracker:acquire() end,
    onDisable = function(st)
        if st.hl then destroyAll(st.hl) end
        BedTracker:release()
    end,
    step = function(st)
        for part in pairs(BedTracker.items) do
            if not st.hl[part] and part:IsDescendantOf(workspace) then
                st.hl[part] = new("Highlight", {
                    Adornee = part, FillColor = Color3.fromRGB(240, 200, 80), FillTransparency = 0.6,
                    OutlineColor = Color3.fromRGB(255, 255, 255), OutlineTransparency = 0.1,
                    DepthMode = Enum.HighlightDepthMode.AlwaysOnTop,
                }, EspFolder)
            end
        end
        for part, hl in pairs(st.hl) do
            if not BedTracker.items[part] or not part:IsDescendantOf(workspace) then
                hl:Destroy()
                st.hl[part] = nil
            end
        end
    end,
})

register({
    name = "Fullbright", cat = "Visuals", loop = "heartbeat", desc = "Brightens the whole map",
    settings = { slider("brightness", "Brightness", 1, 10, 4, true) },
    onEnable = function(st)
        st.orig = { Lighting.Brightness, Lighting.Ambient, Lighting.OutdoorAmbient }
    end,
    onDisable = function(st)
        if st.orig then
            Lighting.Brightness, Lighting.Ambient, Lighting.OutdoorAmbient = st.orig[1], st.orig[2], st.orig[3]
        end
    end,
    step = function(st)
        Lighting.Brightness = st.s.brightness
        Lighting.Ambient = Color3.fromRGB(200, 200, 200)
        Lighting.OutdoorAmbient = Color3.fromRGB(200, 200, 200)
    end,
})

register({
    name = "Tracers", cat = "Visuals", loop = "render", desc = "Lines from the screen bottom to enemies",
    needs = { "env.Drawing" },
    settings = { slider("range", "Range (studs)", 50, 1000, 500, true) },
    onEnable = function(st) st.lines = {} end,
    onDisable = function(st)
        for p, line in pairs(st.lines or {}) do
            pcall(function() line:Remove() end)
            st.lines[p] = nil
        end
    end,
    step = function(st)
        local cam = workspace.CurrentCamera
        local _, hrp = localParts()
        local vp = cam.ViewportSize
        local origin = Vector2.new(vp.X / 2, vp.Y)
        local seen = {}
        for _, e in ipairs(enemies()) do
            if not hrp or (e.hrp.Position - hrp.Position).Magnitude <= st.s.range then
                local sp, on = cam:WorldToViewportPoint(e.hrp.Position)
                local line = st.lines[e.player]
                if not line then
                    line = env.Drawing.new("Line")
                    line.Thickness, line.Color, line.Transparency = 1, Accent, 0
                    st.lines[e.player] = line
                end
                line.Color = Accent
                seen[e.player] = true
                if on then
                    line.From, line.To, line.Visible = origin, Vector2.new(sp.X, sp.Y), true
                else
                    line.Visible = false
                end
            end
        end
        for p, line in pairs(st.lines) do
            if not seen[p] then
                pcall(function() line:Remove() end)
                st.lines[p] = nil
            end
        end
    end,
})

-- ============================================================
-- WORLD
-- ============================================================
register({
    name = "BedNuker", cat = "World", loop = "heartbeat", interval = 0.15, desc = "Breaks enemy beds in range",
    needs = { "cap:break", "cap:ownbed" },
    settings = { slider("range", "Range (studs)", 5, 25, 15, true) },
    onEnable = function() BedTracker:acquire() end,
    onDisable = function() BedTracker:release() end,
    step = function(st)
        local char, hrp = localParts()
        if not char then return end
        local best, bestD
        for part in pairs(BedTracker.items) do
            if part:IsDescendantOf(workspace) then
                local d = (hrp.Position - part.Position).Magnitude
                if d <= st.s.range and (not bestD or d < bestD) and not isOwnBed(part) then
                    best, bestD = part, d
                end
            end
        end
        if best then doBreak(best) end
    end,
})

register({
    name = "AutoTool", cat = "World", loop = "heartbeat", interval = 0.05, desc = "Equips a pickaxe or axe while mining",
    onDisable = function(st) st.prev, st.swapped = nil, false end,
    step = function(st)
        local char, _, hum = localParts()
        if not char then return end
        local held = lmbDown() and not menuOpen
        if not held then
            if st.swapped and st.prev and st.prev.Parent then equip(hum, st.prev) end
            st.swapped = false
            return
        end
        local target = LocalPlayer:GetMouse().Target
        if not target then return end
        local model = target:FindFirstAncestorOfClass("Model")
        if model and model:FindFirstChildOfClass("Humanoid") then return end
        local pick = findToolByName(char, { "pick", "axe" })
        if pick and pick.Parent ~= char then
            if not st.swapped then st.prev = char:FindFirstChildOfClass("Tool") end
            st.swapped = true
            equip(hum, pick)
        end
    end,
})

-- ============================================================
-- INVENTORY
-- ============================================================
register({
    name = "AutoConsume", cat = "Inventory", loop = "heartbeat", interval = 0.3, desc = "Eats or drinks when health is low",
    settings = { slider("threshold", "HP threshold %", 10, 90, 50, true) },
    onDisable = function(st) st.prev = nil end,
    step = function(st)
        local char, _, hum = localParts()
        if not char or hum.MaxHealth <= 0 then return end
        local low = hum.Health / hum.MaxHealth < st.s.threshold / 100
        if low then
            local food = findToolByName(char, { "apple", "food", "potion" })
            if not food then return end
            if food.Parent ~= char then
                st.prev = st.prev or char:FindFirstChildOfClass("Tool")
                equip(hum, food)
            else
                pcall(food.Activate, food)
            end
        elseif st.prev then
            if st.prev.Parent then equip(hum, st.prev) end
            st.prev = nil
        end
    end,
})

register({
    name = "ChestSteal", cat = "Inventory", loop = "heartbeat", interval = 0.25, desc = "Triggers nearby chest prompts",
    settings = { slider("range", "Range (studs)", 5, 20, 10, true) },
    onEnable = function(st) st.last = setmetatable({}, { __mode = "k" }) ChestTracker:acquire() end,
    onDisable = function(st) st.last = nil ChestTracker:release() end,
    step = function(st)
        local char, hrp = localParts()
        if not char then return end
        local now = os.clock()
        for part in pairs(ChestTracker.items) do
            if part:IsDescendantOf(workspace) and (hrp.Position - part.Position).Magnitude <= st.s.range then
                local prompt = part:FindFirstChildOfClass("ProximityPrompt")
                if prompt and prompt.Enabled and now - (st.last[prompt] or 0) > 1 then
                    st.last[prompt] = now
                    if type(env.fireproximityprompt) == "function" then
                        pcall(env.fireproximityprompt, prompt)
                    else
                        pcall(prompt.InputHoldBegin, prompt)
                        task.delay(prompt.HoldDuration + 0.05, function()
                            if prompt.Parent then pcall(prompt.InputHoldEnd, prompt) end
                        end)
                    end
                end
            end
        end
    end,
})

-- ============================================================
-- MISC
-- ============================================================
register({
    name = "AntiAFK", cat = "Misc", desc = "Stops the idle kick",
    onEnable = function(st)
        st.conn = LocalPlayer.Idled:Connect(function()
            local vu = game:GetService("VirtualUser")
            vu:CaptureController()
            vu:ClickButton2(Vector2.new())
        end)
    end,
    onDisable = function(st)
        if st.conn then st.conn:Disconnect() st.conn = nil end
    end,
})

-- ============================================================
-- INIT / INPUT / UNLOAD
-- ============================================================
local function Unload()
    if unloaded then return end
    unloaded = true
    hookAlive = false
    Learn = nil
    for _, st in ipairs(StateList) do
        if st.enabled then pcall(setEnabled, st, false) end
    end
    restoreKind(nil)
    for _, c in ipairs(dragConns) do pcall(c.Disconnect, c) end
    for _, c in ipairs(winDrag) do pcall(c.Disconnect, c) end
    for _, c in ipairs(Connections) do pcall(c.Disconnect, c) end
    table.clear(dragConns)
    table.clear(winDrag)
    table.clear(Connections)
    pcall(function() ScreenGui:Destroy() end)
    if env.__nova_unload == Unload then env.__nova_unload = nil end
end
env.__nova_unload = Unload
UnloadBtn.MouseButton1Click:Connect(Unload)

bind(UserInputService.InputBegan, function(input, gpe)
    local ut = input.UserInputType
    if ut == Enum.UserInputType.MouseButton1 or ut == Enum.UserInputType.MouseButton2 then
        lastMouseAt = os.clock()
    end
    if ut ~= Enum.UserInputType.Keyboard then return end
    if bindingFor then
        local st = bindingFor
        bindingFor = nil
        if input.KeyCode == Enum.KeyCode.Escape then
            st.key = nil
        elseif input.KeyCode == MENU_KEY or input.KeyCode == PANIC_KEY then
            notify("that key is reserved for the menu / unload")
        else
            st.key = input.KeyCode
        end
        st.refresh()
        scheduleSave()
        return
    end
    if gpe then return end
    if input.KeyCode == PANIC_KEY then
        Unload()
    elseif input.KeyCode == MENU_KEY then
        setMenu(not menuOpen)
    else
        for _, st in ipairs(StateList) do
            if st.key and st.key == input.KeyCode then setEnabled(st, not st.enabled) end
        end
    end
end)

bind(Players.PlayerRemoving, function() snapshotAt = -1 end)

applyFilter()
refreshHud()
refreshRoutes()
