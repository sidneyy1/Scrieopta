--[[
	Snipe For Animals - auto snipe / auto catch + supports (v2, Rayfield UI)
	PlaceId 134649509355224 | UniverseId 10776692342 | Marde Studios

	v2 fixes from the v1 no-fire report:
	  1. Distance sort was inverted (Farthest picked Nearest). Fixed with an
	     explicit comparator instead of a score.
	  2. Line Lock is ON by default. HerdRefused has a "Line" reason, so the
	     server checks where you stand; v1 left you at spawn. Line Lock puts
	     you on the exact pad the game uses for scope entry:
	     ScopeReach.lineOf(ScopeZone pad) -> top-centre + facing.
	  3. Zoom handshake. ScopeUse:FireServer(fraction 0..1) is the only zoom
	     signal the server gets (Client_ScopePower). v1 never sent it, so the
	     server still believed zoom 0 = shortest reach. Now sent at 1.0
	     (max) before the shot, throttled.
	  4. On-screen log. Every attempt reports target / distance / Z / edge /
	     canShoot, and every HerdRefused or CatchAnnounce is printed. No more
	     silent failure.
	  5. Empty-herd banner. HerdView only exists near the hunting line, so a
	     zero count means you are at the pen, not that the script is dead.

	Verified shot path (Client_Hunt fire(), lines 621-686):
	  canShoot(localPlayer, hitPosition.Z)
	  -> ShotFx:FireServer(hitPosition)
	  -> ShotTarget:FireServer(targetModel, hitPosition)
	  -> HerdShoot:FireServer(herdId, luckySnipeOn)
	Animal = Model under workspace.HerdView with attribute "HerdId".
	Reach: ScopeReach.edge(zoom) = lineZ + 100 + (zoom-1)*20, clamped to rangeEnd.

	Load:
	  loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Snipe%20For%20Animals/snipe_auto.lua"))()
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer

local Remotes = ReplicatedStorage:WaitForChild("Remotes", 30)
if not Remotes then
	warn("[Snipe] ReplicatedStorage.Remotes never appeared - not Snipe For Animals?")
	return
end

-- name, required
local REMOTE_NAMES = {
	{ "ShotFx", true },
	{ "ShotTarget", true },
	{ "HerdShoot", true },
	{ "HerdRefused", true },
	{ "CatchAnnounce", true },
	{ "ScopeUse", true },
	{ "FreeChestClaim", false },
	{ "FarmUpgrade", false },
	{ "AfkBoost", false },
	{ "GunShopBuy", false },
	{ "GunShopEquip", false },
	{ "LuckySnipeSwitch", false },
}

local R = {}
local missingRequired = {}
for _, entry in ipairs(REMOTE_NAMES) do
	local name, required = entry[1], entry[2]
	local inst = Remotes:FindFirstChild(name)
	R[name] = inst
	if required and not inst then
		table.insert(missingRequired, name)
	end
end

local ShotFx = R.ShotFx
local ShotTarget = R.ShotTarget
local HerdShoot = R.HerdShoot
local HerdRefused = R.HerdRefused
local CatchAnnounce = R.CatchAnnounce
local ScopeUse = R.ScopeUse
local FreeChestClaim = R.FreeChestClaim
local FarmUpgrade = R.FarmUpgrade
local AfkBoost = R.AfkBoost
local GunShopBuy = R.GunShopBuy
local GunShopEquip = R.GunShopEquip
local LuckySnipeSwitch = R.LuckySnipeSwitch

local Shared = ReplicatedStorage:WaitForChild("Shared", 30)
local ScopeReach, GunShop, Herd, GunVisuals, Eggs, Creatures

local function tryRequire(parent, child)
	if not parent then
		return nil
	end
	local inst = parent:FindFirstChild(child)
	if not inst then
		return nil
	end
	local ok, mod = pcall(require, inst)
	if ok then
		return mod
	end
	warn("[Snipe] require failed: " .. child .. " -> " .. tostring(mod))
	return nil
end

ScopeReach = tryRequire(Shared, "ScopeReach")
GunShop = tryRequire(Shared, "GunShop")
Herd = tryRequire(Shared, "Herd")
GunVisuals = tryRequire(Shared, "GunVisuals")
Eggs = tryRequire(Shared, "Eggs")
Creatures = tryRequire(Shared, "Creatures")

local baseDelay = (Herd and Herd.ShotCooldown or 0.3) + 0.05

local cfg = {
	autoSnipe = false,
	delay = baseDelay,
	mode = "Rarest",
	onlyInReach = true,
	lineLock = true,
	zoomHandshake = true,
	aimCamera = false,
	lucky = false,
	autoBuyGun = false,
	autoEquip = false,
	freeChest = false,
	farmUpgrade = false,
	afkBoost = false,
}

local stats = {
	shots = 0,
	caught = 0,
	refused = 0,
	lastReason = "-",
	lastTarget = "-",
}

---------------------------------------------------------------------------
-- teardown plumbing
---------------------------------------------------------------------------

local dead = false
local unloaded = false
local conns = {}
local logGui, fallbackGui, RayfieldRef, WindowRef

local function track(connection)
	if connection then
		conns[#conns + 1] = connection
	end
	return connection
end

---------------------------------------------------------------------------
-- on-screen log (always on, small, bottom-left)
---------------------------------------------------------------------------

local logLines = {}
local LOG_MAX = 7
local logLabel

local function renderLog()
	if not logLabel then
		return
	end
	local out = {}
	for i = #logLines, 1, -1 do
		table.insert(out, logLines[i])
	end
	logLabel.Text = table.concat(out, "\n")
end

local function log(fmt, ...)
	local line
	if select("#", ...) > 0 then
		local ok, formatted = pcall(string.format, fmt, ...)
		line = ok and formatted or tostring(fmt)
	else
		line = tostring(fmt)
	end
	table.insert(logLines, line)
	while #logLines > LOG_MAX do
		table.remove(logLines, 1)
	end
	print("[Snipe] " .. line)
	renderLog()
end

local okGui = pcall(function()
	local gui = Instance.new("ScreenGui")
	gui.Name = "SnipeLog"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 900
	gui.Parent = LocalPlayer:WaitForChild("PlayerGui")
	logGui = gui

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(360, 118)
	frame.Position = UDim2.new(0, 12, 1, -130)
	frame.BackgroundColor3 = Color3.fromRGB(12, 12, 14)
	frame.BackgroundTransparency = 0.25
	frame.BorderSizePixel = 0
	frame.Parent = gui

	logLabel = Instance.new("TextLabel")
	logLabel.Size = UDim2.new(1, -12, 1, -8)
	logLabel.Position = UDim2.fromOffset(6, 4)
	logLabel.BackgroundTransparency = 1
	logLabel.Font = Enum.Font.Code
	logLabel.TextSize = 11
	logLabel.TextColor3 = Color3.fromRGB(190, 210, 190)
	logLabel.TextXAlignment = Enum.TextXAlignment.Left
	logLabel.TextYAlignment = Enum.TextYAlignment.Top
	logLabel.TextWrapped = true
	logLabel.Text = ""
	logLabel.Parent = frame
end)

if not okGui then
	logLabel = nil
end

---------------------------------------------------------------------------
-- reach
---------------------------------------------------------------------------

local function inReach(pos)
	if not cfg.onlyInReach then
		return true
	end
	if not ScopeReach or not pos then
		return true
	end
	local ok, can = pcall(ScopeReach.canShoot, LocalPlayer, pos.Z)
	if ok then
		return can == true
	end
	return true
end

local function reachEdgeZ()
	if not ScopeReach then
		return nil
	end
	local ok, z = pcall(function()
		return ScopeReach.edge(ScopeReach.zoomOf(LocalPlayer))
	end)
	if ok and type(z) == "number" then
		return z
	end
	return nil
end

---------------------------------------------------------------------------
-- shooting line
---------------------------------------------------------------------------

local function firstLine()
	if not ScopeReach then
		return nil, nil
	end
	local ok, pos, facing = pcall(function()
		local lines = ScopeReach.lines()
		local pad = lines and lines[1]
		if not pad then
			return nil, nil
		end
		return ScopeReach.lineOf(pad)
	end)
	if ok and typeof(pos) == "Vector3" then
		if typeof(facing) ~= "Vector3" then
			facing = Vector3.new(0, 0, 1)
		end
		return pos, facing
	end
	return nil, nil
end

-- Puts the character exactly where the game's own pad handler puts it
-- (ScopeZone -> ScopeReach.lineOf -> Travel.stand).
local function lineLock()
	local pos, facing = firstLine()
	if not pos then
		return false, "no ScopeZone pad tagged"
	end
	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return false, "no character"
	end
	local flatFacing = Vector3.new(facing.X, 0, facing.Z)
	if flatFacing.Magnitude < 0.001 then
		flatFacing = Vector3.new(0, 0, 1)
	end
	local target = CFrame.lookAt(pos, pos + flatFacing.Unit)
	hrp.CFrame = target
	return true, nil
end

local function onLine()
	local pos = firstLine()
	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not pos or not hrp then
		return false
	end
	return (hrp.Position - pos).Magnitude <= 8
end

---------------------------------------------------------------------------
-- targets
---------------------------------------------------------------------------

local partCache = setmetatable({}, { __mode = "k" })

local function bodyParts(model)
	local parts = partCache[model]
	if parts then
		return parts
	end
	parts = {}
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("BasePart") and d.Name ~= "Hitbox" and d.Transparency < 1 then
			parts[#parts + 1] = d
		end
	end
	partCache[model] = parts
	return parts
end

local function aimPoint(model)
	local cam = Workspace.CurrentCamera
	local origin
	if cam then
		origin = cam.CFrame.Position
	elseif LocalPlayer.Character then
		origin = LocalPlayer.Character:GetPivot().Position
	end

	local best, bestDist
	for _, part in ipairs(bodyParts(model)) do
		local d = origin and (part.Position - origin).Magnitude or 0
		if not bestDist or d < bestDist then
			best, bestDist = part, d
		end
	end
	if best then
		return best.Position
	end
	local ok, pivot = pcall(function()
		return model:GetPivot().Position
	end)
	if ok then
		return pivot
	end
	return nil
end

local function herdModels()
	local out = {}
	local view = Workspace:FindFirstChild("HerdView")
	if not view then
		return out
	end
	for _, m in ipairs(view:GetChildren()) do
		if m:IsA("Model") and m:GetAttribute("HerdId") ~= nil then
			out[#out + 1] = m
		end
	end
	return out
end

-- Rarity comes straight from the game's own tables:
--   Eggs.tierOf(name) -> tier string      (Shared.Eggs, line 301)
--   Eggs.TierRank[tier] -> 1..17          (Shared.Eggs, line 38)
-- Creatures.index() is the fallback map name -> { tier, stage }.
local creatureTier
local function creatureTierMap()
	if creatureTier then
		return creatureTier
	end
	local map = {}
	if Creatures and Creatures.index then
		local ok, list = pcall(Creatures.index)
		if ok and type(list) == "table" then
			for _, entry in ipairs(list) do
				if type(entry) == "table" and entry.name then
					map[entry.name] = entry.tier
				end
			end
		end
	end
	creatureTier = map
	return map
end

local tierCache = {}

local function rarityOf(model)
	local name = model.Name
	local cached = tierCache[name]
	if cached then
		return cached.rank, cached.tier
	end

	local tier
	if Eggs and Eggs.tierOf then
		local ok, t = pcall(Eggs.tierOf, name)
		if ok and type(t) == "string" then
			tier = t
		end
	end
	if not tier then
		tier = creatureTierMap()[name]
	end
	if not tier then
		tier = "Common"
	end

	local rank = 0
	if Eggs and Eggs.TierRank then
		rank = Eggs.TierRank[tier] or 0
	end
	tierCache[name] = { rank = rank, tier = tier }
	return rank, tier
end

-- Returns target, reason. Reason is set when nothing was picked, so the
-- caller can print something useful instead of failing silently.
local function pickTarget()
	local view = Workspace:FindFirstChild("HerdView")
	if not view then
		return nil, "no HerdView (not at the hunting ground)"
	end
	local models = herdModels()
	if #models == 0 then
		return nil, "HerdView empty (0 animals visible)"
	end

	local cam = Workspace.CurrentCamera
	local origin = cam and cam.CFrame.Position or Vector3.zero

	local chosen, chosenDist, chosenRank
	local blockedByReach = 0
	for _, m in ipairs(models) do
		local pos = aimPoint(m)
		if pos then
			if not inReach(pos) then
				blockedByReach = blockedByReach + 1
			else
				local dist = (pos - origin).Magnitude
				local better
				if cfg.mode == "Rarest" then
					local rank = rarityOf(m)
					better = not chosen
						or rank > chosenRank
						-- same tier: farther one pays more
						or (rank == chosenRank and dist > (chosenDist or 0))
					if better then
						chosenRank = rank
					end
				elseif cfg.mode == "Nearest" then
					better = not chosenDist or dist < chosenDist
				elseif cfg.mode == "Random" then
					better = math.random() < 0.5
				else
					better = not chosenDist or dist > chosenDist
				end
				if better then
					chosen = { model = m, pos = pos, dist = dist }
					if cfg.mode ~= "Rarest" then
						chosenRank = rarityOf(m)
					end
					chosenDist = dist
					chosen.tier = select(2, rarityOf(m))
				end
			end
		end
	end

	if chosen then
		return chosen, nil
	end
	return nil, ("all %d animals out of reach (edge %s)"):format(blockedByReach, tostring(reachEdgeZ()))
end

local function aimCamera(pos)
	local cam = Workspace.CurrentCamera
	if not cam or not pos then
		return
	end
	pcall(function()
		cam.CFrame = CFrame.lookAt(cam.CFrame.Position, pos)
	end)
end

local pending = nil

local function shoot(t)
	if not (HerdShoot and ShotTarget and ShotFx) then
		return false, "shot remotes missing: " .. table.concat(missingRequired, ",")
	end
	local herdId = t.model:GetAttribute("HerdId")
	if herdId == nil then
		return false, "model lost its HerdId"
	end

	-- The server only learns the zoom from ScopeUse (Client_ScopePower).
	-- Max zoom = max reach, so report 1.0 before the shot.
	if cfg.zoomHandshake and ScopeUse then
		pcall(function()
			ScopeUse:FireServer(1)
		end)
	end

	ShotFx:FireServer(t.pos)
	ShotTarget:FireServer(t.model, t.pos)
	HerdShoot:FireServer(herdId, cfg.lucky)

	stats.shots = stats.shots + 1
	stats.lastTarget = ("%s [%s]"):format(t.model.Name, tostring(t.tier or "?"))
	pending = { herdId = herdId, at = os.clock() }
	return true
end

---------------------------------------------------------------------------
-- supports
---------------------------------------------------------------------------

local function gunList()
	if not GunShop or not GunShop.ById then
		return {}
	end
	local list = {}
	for _, gun in pairs(GunShop.ById) do
		if type(gun) == "table" and gun.Id then
			list[#list + 1] = gun
		end
	end
	table.sort(list, function(a, b)
		return (a.Order or 0) < (b.Order or 0)
	end)
	return list
end

local function ownedMap()
	if not GunShop or not GunShop.owned then
		return nil
	end
	local ok, owned = pcall(GunShop.owned, LocalPlayer)
	if ok and type(owned) == "table" then
		return owned
	end
	return nil
end

local function priceOf(gun)
	if GunShop and GunShop.price then
		local ok, p = pcall(GunShop.price, LocalPlayer, gun)
		if ok and type(p) == "number" then
			return p
		end
	end
	return gun.Price
end

local function money()
	return tonumber(LocalPlayer:GetAttribute("Money")) or 0
end

local function tryBuyGun()
	if not GunShopBuy then
		return nil
	end
	local owned = ownedMap()
	if not owned then
		return nil
	end
	local cash = money()
	for _, gun in ipairs(gunList()) do
		if not owned[gun.Id] then
			local price = priceOf(gun)
			if type(price) == "number" and cash >= price then
				GunShopBuy:FireServer(gun.Id)
				return gun.Name
			end
			break
		end
	end
	return nil
end

local function tryEquipBest()
	if not GunShopEquip then
		return nil
	end
	local owned = ownedMap()
	if not owned then
		return nil
	end
	if GunShop.best then
		local ok, gun = pcall(GunShop.best, LocalPlayer)
		if ok and type(gun) == "table" and gun.Id then
			if LocalPlayer:GetAttribute("GunId") ~= gun.Id then
				GunShopEquip:FireServer(gun.Id)
			end
			return gun.Name
		end
	end
	local best
	for _, gun in ipairs(gunList()) do
		if owned[gun.Id] and (not best or (gun.Order or 0) > (best.Order or 0)) then
			best = gun
		end
	end
	if not best or LocalPlayer:GetAttribute("GunId") == best.Id then
		return nil
	end
	GunShopEquip:FireServer(best.Id)
	return best.Name
end

---------------------------------------------------------------------------
-- events
---------------------------------------------------------------------------

if HerdRefused then
	track(HerdRefused.OnClientEvent:Connect(function(herdId, reason)
		stats.refused = stats.refused + 1
		stats.lastReason = tostring(reason)
		local mine = pending and pending.herdId == herdId
		if mine then
			pending = nil
		end
		log("REFUSED %s%s", tostring(reason), mine and " (this shot)" or "")
	end))
end

if CatchAnnounce then
	track(CatchAnnounce.OnClientEvent:Connect(function(...)
		stats.caught = stats.caught + 1
		pending = nil
		log("CAUGHT (%d total)", stats.caught)
	end))
end

---------------------------------------------------------------------------
-- unload
---------------------------------------------------------------------------

local function unload()
	if unloaded then
		return
	end
	unloaded = true
	dead = true

	cfg.autoSnipe = false
	cfg.freeChest = false
	cfg.farmUpgrade = false
	cfg.afkBoost = false
	cfg.autoBuyGun = false
	cfg.autoEquip = false

	for _, connection in ipairs(conns) do
		pcall(function()
			connection:Disconnect()
		end)
	end
	table.clear(conns)

	pcall(function()
		if RayfieldRef then
			RayfieldRef:Destroy()
		end
	end)
	pcall(function()
		if WindowRef then
			WindowRef:Destroy()
		end
	end)
	pcall(function()
		if logGui then
			logGui:Destroy()
		end
	end)
	pcall(function()
		if fallbackGui then
			fallbackGui:Destroy()
		end
	end)

	logLabel = nil
	pending = nil
	logLines = {}

	print("[Snipe] unloaded")
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local uiStatus
local function statusLine()
	local edge = reachEdgeZ()
	local herd = #herdModels()
	local edgeText = edge and ("reachZ " .. tostring(math.floor(edge))) or "reachZ ?"
	return ("%s | herd %d | shots %d | caught %d | refused %d (%s) | last %s")
		:format(edgeText, herd, stats.shots, stats.caught, stats.refused, stats.lastReason, stats.lastTarget)
end

local okUi, Rayfield = pcall(function()
	return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if okUi and Rayfield then
	RayfieldRef = Rayfield
	local Window = Rayfield:CreateWindow({
		Name = "Snipe For Animals",
		LoadingTitle = "Snipe For Animals",
		LoadingSubtitle = "auto snipe v2",
		ConfigurationSaving = {
			Enabled = true,
			FolderName = "SnipeForAnimals",
			FileName = "config",
		},
		KeySystem = false,
	})
	WindowRef = Window

	local main = Window:CreateTab("Main", 4483362458)
	local extras = Window:CreateTab("Extras", 4483362458)
	local guns = Window:CreateTab("Guns", 4483362458)

	main:CreateToggle({
		Name = "Auto Snipe",
		CurrentValue = cfg.autoSnipe,
		Flag = "AutoSnipe",
		Callback = function(v)
			cfg.autoSnipe = v
			if v then
				log("auto snipe ON (%s, %.2fs)", cfg.mode, cfg.delay)
			end
		end,
	})

	main:CreateSlider({
		Name = "Fire Delay",
		Range = { 0.35, 3 },
		Increment = 0.05,
		Suffix = "s",
		CurrentValue = cfg.delay,
		Flag = "Delay",
		Callback = function(v)
			cfg.delay = math.max(baseDelay, v)
		end,
	})

	main:CreateDropdown({
		Name = "Target Mode",
		Options = { "Rarest", "Farthest", "Nearest", "Random" },
		CurrentOption = { cfg.mode },
		Flag = "Mode",
		Callback = function(option)
			local value = type(option) == "table" and option[1] or option
			if type(value) == "string" then
				cfg.mode = value
			end
		end,
	})

	main:CreateToggle({
		Name = "Only In Reach",
		CurrentValue = cfg.onlyInReach,
		Flag = "OnlyInReach",
		Callback = function(v)
			cfg.onlyInReach = v
		end,
	})

	main:CreateToggle({
		Name = "Line Lock (stand on pad)",
		CurrentValue = cfg.lineLock,
		Flag = "LineLock",
		Callback = function(v)
			cfg.lineLock = v
		end,
	})

	main:CreateToggle({
		Name = "Zoom Handshake (ScopeUse 1.0)",
		CurrentValue = cfg.zoomHandshake,
		Flag = "ZoomHandshake",
		Callback = function(v)
			cfg.zoomHandshake = v
		end,
	})

	main:CreateToggle({
		Name = "Aim Camera At Target",
		CurrentValue = cfg.aimCamera,
		Flag = "AimCamera",
		Callback = function(v)
			cfg.aimCamera = v
		end,
	})

	main:CreateButton({
		Name = "Test Shot (reads refusal)",
		Callback = function()
			local t, why = pickTarget()
			if not t then
				log("test: %s", tostring(why))
				return
			end
			if cfg.aimCamera then
				aimCamera(t.pos)
			end
			local ok, err = shoot(t)
			if ok then
				log("test: fired %s [%s], %.0f studs, z %.1f", t.model.Name, tostring(t.tier), t.dist, t.pos.Z)
			else
				log("test: %s", tostring(err))
			end
		end,
	})

	main:CreateButton({
		Name = "Snap To Line",
		Callback = function()
			local ok, err = lineLock()
			log(ok and "line lock: moved to pad" or ("line lock: " .. tostring(err)))
		end,
	})

	main:CreateButton({
		Name = "Report",
		Callback = function()
			log(
				"%s | onLine %s | pending %s",
				statusLine(),
				tostring(onLine()),
				tostring(pending ~= nil)
			)
		end,
	})

	main:CreateButton({
		Name = "Unload Script",
		Callback = function()
			unload()
		end,
	})

	local status = main:CreateParagraph({ Title = "Status", Content = statusLine() })
	uiStatus = function()
		pcall(function()
			status:Set({ Title = "Status", Content = statusLine() })
		end)
	end

	extras:CreateToggle({
		Name = "Lucky Snipe",
		CurrentValue = cfg.lucky,
		Flag = "Lucky",
		Callback = function(v)
			cfg.lucky = v
			if LuckySnipeSwitch then
				LuckySnipeSwitch:FireServer(v)
			end
		end,
	})

	extras:CreateToggle({
		Name = "Auto Free Chest",
		CurrentValue = cfg.freeChest,
		Flag = "FreeChest",
		Callback = function(v)
			cfg.freeChest = v
		end,
	})

	extras:CreateToggle({
		Name = "Auto Farm Upgrade",
		CurrentValue = cfg.farmUpgrade,
		Flag = "FarmUpgrade",
		Callback = function(v)
			cfg.farmUpgrade = v
		end,
	})

	extras:CreateToggle({
		Name = "Auto AFK Boost",
		CurrentValue = cfg.afkBoost,
		Flag = "AfkBoost",
		Callback = function(v)
			cfg.afkBoost = v
		end,
	})

	guns:CreateToggle({
		Name = "Auto Buy Next Gun",
		CurrentValue = cfg.autoBuyGun,
		Flag = "AutoBuyGun",
		Callback = function(v)
			cfg.autoBuyGun = v
		end,
	})

	guns:CreateToggle({
		Name = "Auto Equip Best Gun",
		CurrentValue = cfg.autoEquip,
		Flag = "AutoEquip",
		Callback = function(v)
			cfg.autoEquip = v
		end,
	})

	guns:CreateButton({
		Name = "Buy Next Gun Now",
		Callback = function()
			local name = tryBuyGun()
			log(name and ("buy: requested " .. name) or "buy: nothing affordable")
		end,
	})
else
	warn("[Snipe] Rayfield failed to load - fallback panel")

	local gui = Instance.new("ScreenGui")
	gui.Name = "SnipeFallback"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 950
	gui.Parent = LocalPlayer:WaitForChild("PlayerGui")
	fallbackGui = gui

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(260, 290)
	frame.Position = UDim2.fromOffset(24, 180)
	frame.BackgroundColor3 = Color3.fromRGB(22, 22, 26)
	frame.BorderSizePixel = 0
	frame.Active = true
	frame.Draggable = true
	frame.Parent = gui

	local title = Instance.new("TextLabel")
	title.Size = UDim2.new(1, -16, 0, 24)
	title.Position = UDim2.fromOffset(8, 6)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.Code
	title.TextSize = 13
	title.TextColor3 = Color3.fromRGB(235, 235, 240)
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Text = "Snipe For Animals v2"
	title.Parent = frame

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Size = UDim2.new(1, -16, 0, 44)
	statusLabel.Position = UDim2.fromOffset(8, 34)
	statusLabel.BackgroundTransparency = 1
	statusLabel.Font = Enum.Font.Code
	statusLabel.TextSize = 11
	statusLabel.TextColor3 = Color3.fromRGB(140, 200, 140)
	statusLabel.TextWrapped = true
	statusLabel.TextXAlignment = Enum.TextXAlignment.Left
	statusLabel.TextYAlignment = Enum.TextYAlignment.Top
	statusLabel.Text = statusLine()
	statusLabel.Parent = frame

	local function button(text, x, y, onClick)
		local b = Instance.new("TextButton")
		b.Size = UDim2.fromOffset(118, 34)
		b.Position = UDim2.fromOffset(x, y)
		b.BackgroundColor3 = Color3.fromRGB(45, 45, 52)
		b.BorderSizePixel = 0
		b.Font = Enum.Font.Code
		b.TextSize = 12
		b.TextColor3 = Color3.fromRGB(235, 235, 240)
		b.Text = text
		b.Parent = frame
		b.Activated:Connect(onClick)
		return b
	end

	local snipe = button("Snipe: OFF", 8, 84, function()
		cfg.autoSnipe = not cfg.autoSnipe
		snipe.Text = cfg.autoSnipe and "Snipe: ON" or "Snipe: OFF"
		log("auto snipe %s", cfg.autoSnipe and "ON" or "OFF")
	end)
	local lineBtn = button("Line: ON", 132, 84, function()
		cfg.lineLock = not cfg.lineLock
		lineBtn.Text = cfg.lineLock and "Line: ON" or "Line: OFF"
	end)
	local reachBtn = button("Reach: ON", 8, 122, function()
		cfg.onlyInReach = not cfg.onlyInReach
		reachBtn.Text = cfg.onlyInReach and "Reach: ON" or "Reach: OFF"
	end)
	local luckyBtn = button("Lucky: OFF", 132, 122, function()
		cfg.lucky = not cfg.lucky
		luckyBtn.Text = cfg.lucky and "Lucky: ON" or "Lucky: OFF"
		if LuckySnipeSwitch then
			LuckySnipeSwitch:FireServer(cfg.lucky)
		end
	end)
	button("Test Shot", 8, 160, function()
		local t, why = pickTarget()
		if not t then
			log("test: %s", tostring(why))
			return
		end
		local ok, err = shoot(t)
		log(ok and ("test: fired %s"):format(t.model.Name) or ("test: " .. tostring(err)))
	end)
	button("Snap Line", 132, 160, function()
		local ok, err = lineLock()
		log(ok and "line lock: moved" or ("line lock: " .. tostring(err)))
	end)
	button("Buy Gun", 8, 198, function()
		local name = tryBuyGun()
		log(name and ("buy: " .. name) or "buy: nothing affordable")
	end)
	button("Free Chest", 132, 198, function()
		if FreeChestClaim then
			FreeChestClaim:FireServer()
		end
	end)
	button("Unload", 8, 236, function()
		unload()
	end)

	uiStatus = function()
		statusLabel.Text = statusLine()
	end
end

---------------------------------------------------------------------------
-- loops
---------------------------------------------------------------------------

local lastShot = 0
local lastLine = 0
local lastChest = 0
local lastFarm = 0
local lastAfk = 0
local lastBuy = 0
local lastEquip = 0
local lastStatus = 0
local lastEmptyLog = 0
local lastOffLine = 0

track(RunService.Heartbeat:Connect(function()
	if dead then
		return
	end
	local now = os.clock()

	if cfg.lineLock and now - lastLine >= 3 then
		lastLine = now
		if not onLine() then
			local ok = lineLock()
			if ok and now - lastOffLine >= 12 then
				lastOffLine = now
				log("line lock: moved to the shooting pad")
			end
		end
	end

	if cfg.autoSnipe and now - lastShot >= cfg.delay then
		local t, why = pickTarget()
		if t then
			lastShot = now
			if cfg.aimCamera then
				aimCamera(t.pos)
			end
			shoot(t)
		elseif now - lastEmptyLog >= 8 then
			lastEmptyLog = now
			log("no shot: %s", tostring(why))
		end
	end

	if cfg.freeChest and FreeChestClaim and now - lastChest >= 2 then
		lastChest = now
		if LocalPlayer:GetAttribute("FreeChestClaimed") ~= true then
			pcall(function()
				FreeChestClaim:FireServer()
			end)
		end
	end

	if cfg.farmUpgrade and FarmUpgrade and now - lastFarm >= 1.5 then
		lastFarm = now
		pcall(function()
			FarmUpgrade:FireServer()
		end)
	end

	if cfg.afkBoost and AfkBoost and now - lastAfk >= 4 then
		lastAfk = now
		pcall(function()
			AfkBoost:FireServer()
		end)
	end

	if cfg.autoBuyGun and now - lastBuy >= 1.5 then
		lastBuy = now
		pcall(tryBuyGun)
	end

	if cfg.autoEquip and now - lastEquip >= 3 then
		lastEquip = now
		pcall(tryEquipBest)
	end

	if uiStatus and now - lastStatus >= 1 then
		lastStatus = now
		uiStatus()
	end
end))

---------------------------------------------------------------------------
-- boot report
---------------------------------------------------------------------------

local gunId = LocalPlayer:GetAttribute("GunId")
local linePos = firstLine()
log("loaded: gun %s, delay %.2fs", tostring(gunId), cfg.delay)
log("reachZ %s | line %s | herd %d | onLine %s", tostring(reachEdgeZ()),
	linePos and "yes" or "NO", #herdModels(), tostring(onLine()))

if #missingRequired > 0 then
	log("MISSING REMOTES: %s", table.concat(missingRequired, ", "))
end
if not ScopeReach then
	log("ScopeReach module missing - reach lock is a no-op")
end
if not GunVisuals then
	log("GunVisuals module missing - zoom handshake still sent")
end
