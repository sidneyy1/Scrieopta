--[[
	Snipe For Animals - auto snipe / auto catch + supports (Rayfield UI)
	PlaceId 134649509355224 | UniverseId 10776692342 | Marde Studios

	Built from the ReplicatedStorage + StarterPlayerScripts export.
	What the export proved (this is the whole shot path, nothing invented):

	  ReplicatedStorage.Remotes.ShotFx        :FireServer(hitPosition)
	  ReplicatedStorage.Remotes.ShotTarget    :FireServer(targetModel, hitPosition)
	  ReplicatedStorage.Remotes.HerdShoot     :FireServer(herdId, luckySnipeOn)
	  ReplicatedStorage.Remotes.HerdRefused   :OnClientEvent(herdId, reason)
	  ReplicatedStorage.Remotes.CatchAnnounce :OnClientEvent(...)

	  Client_Hunt_LocalScript fire(), lines 621-686:
	    canShoot(localPlayer, hitPosition.Z) gate -> ShotFx(pos)
	    -> ShotTarget(model, pos) -> HerdShoot(model:GetAttribute("HerdId"), lucky)

	  The animal is a Model under workspace.HerdView with attribute "HerdId"
	  set by Client_CaveWalkers. Distance is measured on world Z against
	  ScopeReach.edge(zoom) = lineZ + 100 + (zoom-1)*20, clamped to rangeEnd.
	  Server re-checks and refuses with reason "Far" - that one is not fakeable
	  client-side, so this script respects the gate by default.

	  Refusal reasons (Client_Hunt v_u_222): Wait Gone Yours Event Line
	  Tutorial Loading | Far (silent).

	Supports (all call sites verified in the export):
	  FreeChestClaim:FireServer()                 Client_FreeChest line ~186
	  FarmUpgrade:FireServer()                    Client_FarmBoard line 25
	  AfkBoost:FireServer()                       Client_AfkStation line 499
	  GunShopBuy:FireServer(gunId)                Client_GunShopHud line 282
	  GunShopEquip:FireServer(gunId)              Client_GunShopHud line 275
	  LuckySnipeSwitch:FireServer(bool)           Client_LuckySnipeSwitch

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

local function remote(name)
	local r = Remotes:FindFirstChild(name)
	if not r then
		warn("[Snipe] remote missing: " .. name)
	end
	return r
end

local HerdShoot = remote("HerdShoot")
local ShotTarget = remote("ShotTarget")
local ShotFx = remote("ShotFx")
local HerdRefused = remote("HerdRefused")
local CatchAnnounce = remote("CatchAnnounce")
local FreeChestClaim = remote("FreeChestClaim")
local FarmUpgrade = remote("FarmUpgrade")
local AfkBoost = remote("AfkBoost")
local GunShopBuy = remote("GunShopBuy")
local GunShopEquip = remote("GunShopEquip")
local LuckySnipeSwitch = remote("LuckySnipeSwitch")

-- Shared modules the game itself requires. All optional: a missing module
-- degrades one feature, it never kills the script.
local Shared = ReplicatedStorage:WaitForChild("Shared", 30)
local ScopeReach, GunShop, Herd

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

-- Server shot cooldown is Herd.ShotCooldown (0.3s); the real client waits
-- cooldown + 0.05 so its own shots are never swallowed.
local baseDelay = (Herd and Herd.ShotCooldown or 0.3) + 0.05

local cfg = {
	autoSnipe = false,
	delay = baseDelay,
	mode = "Farthest",
	onlyInReach = true,
	aimCamera = false,
	standOnLine = false,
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
-- reach
---------------------------------------------------------------------------

-- canShoot(player, worldZ): nil edge means unreachable data, treat as pass.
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
-- targets
---------------------------------------------------------------------------

-- Part list per model is cached weakly; animals respawn, so the cache dies
-- with the model instead of growing forever.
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

-- workspace.HerdView is created by Client_CaveWalkers; every animal model in
-- it carries the HerdId attribute the server keys on.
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

local function pickTarget()
	local models = herdModels()
	if #models == 0 then
		return nil
	end
	local cam = Workspace.CurrentCamera
	local origin = cam and cam.CFrame.Position or Vector3.zero

	local chosen, chosenScore
	for _, m in ipairs(models) do
		local pos = aimPoint(m)
		if pos and inReach(pos) then
			local dist = (pos - origin).Magnitude
			local score
			if cfg.mode == "Random" then
				score = math.random()
			elseif cfg.mode == "Farthest" then
				score = -dist
			else
				score = dist
			end
			if not chosenScore or score > chosenScore then
				chosen = { model = m, pos = pos, dist = dist }
				chosenScore = score
			end
		end
	end
	return chosen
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

local function shoot(t)
	if not (HerdShoot and ShotTarget and ShotFx) then
		return false
	end
	local herdId = t.model:GetAttribute("HerdId")
	if herdId == nil then
		return false
	end
	-- Same order the real client fires: fx, then target, then the herd claim.
	ShotFx:FireServer(t.pos)
	ShotTarget:FireServer(t.model, t.pos)
	HerdShoot:FireServer(herdId, cfg.lucky)
	stats.shots = stats.shots + 1
	stats.lastTarget = ("%s @ %d studs"):format(tostring(t.model.Name), math.floor(t.dist + 0.5))
	return true
end

---------------------------------------------------------------------------
-- supports
---------------------------------------------------------------------------

local function standOnLine()
	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return
	end
	local ok, zones = pcall(function()
		return CollectionService:GetTagged("ScopeZone")
	end)
	if not ok or type(zones) ~= "table" then
		return
	end
	local zone = zones[1]
	if not zone or not zone:IsA("BasePart") then
		return
	end
	local target = zone.Position + Vector3.new(0, 3, 0)
	if (hrp.Position - target).Magnitude < 6 then
		return
	end
	hrp.CFrame = CFrame.new(target)
end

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

-- Buys the cheapest gun that is not owned yet and is already affordable.
-- The server owns the money check; this only decides what to ask for.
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
	local best
	for _, gun in ipairs(gunList()) do
		if owned[gun.Id] and (not best or (gun.Order or 0) > (best.Order or 0)) then
			best = gun
		end
	end
	if not best then
		return nil
	end
	if LocalPlayer:GetAttribute("GunId") == best.Id then
		return nil
	end
	GunShopEquip:FireServer(best.Id)
	return best.Name
end

---------------------------------------------------------------------------
-- live state
---------------------------------------------------------------------------

-- HerdRefused(herdId, reason): "Far" is swallowed by the real client too.
if HerdRefused then
	HerdRefused.OnClientEvent:Connect(function(_, reason)
		stats.refused = stats.refused + 1
		stats.lastReason = tostring(reason)
	end)
end

if CatchAnnounce then
	CatchAnnounce.OnClientEvent:Connect(function()
		stats.caught = stats.caught + 1
	end)
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local uiStatus -- set by whichever UI loaded
local function statusLine()
	local edge = reachEdgeZ()
	local herd = #herdModels()
	local edgeText = edge and ("reach Z < " .. tostring(math.floor(edge))) or "reach: ?"
	return ("%s | herd %d | shots %d | caught %d | refused %d (%s)")
		:format(edgeText, herd, stats.shots, stats.caught, stats.refused, stats.lastReason)
end

local okUi, Rayfield = pcall(function()
	return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if okUi and Rayfield then
	local Window = Rayfield:CreateWindow({
		Name = "Snipe For Animals",
		LoadingTitle = "Snipe For Animals",
		LoadingSubtitle = "auto snipe",
		ConfigurationSaving = {
			Enabled = true,
			FolderName = "SnipeForAnimals",
			FileName = "config",
		},
		KeySystem = false,
	})

	local main = Window:CreateTab("Main", 4483362458)
	local extras = Window:CreateTab("Extras", 4483362458)
	local guns = Window:CreateTab("Guns", 4483362458)

	main:CreateToggle({
		Name = "Auto Snipe",
		CurrentValue = cfg.autoSnipe,
		Flag = "AutoSnipe",
		Callback = function(v)
			cfg.autoSnipe = v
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
		Options = { "Farthest", "Nearest", "Random" },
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
		Name = "Only In Reach (server-safe)",
		CurrentValue = cfg.onlyInReach,
		Flag = "OnlyInReach",
		Callback = function(v)
			cfg.onlyInReach = v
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

	main:CreateToggle({
		Name = "Stand On Shooting Line",
		CurrentValue = cfg.standOnLine,
		Flag = "StandOnLine",
		Callback = function(v)
			cfg.standOnLine = v
		end,
	})

	main:CreateButton({
		Name = "Shoot Once",
		Callback = function()
			local t = pickTarget()
			if not t then
				Rayfield:Notify({ Title = "Snipe", Content = "No animal in HerdView", Duration = 3 })
				return
			end
			if cfg.aimCamera then
				aimCamera(t.pos)
			end
			shoot(t)
		end,
	})

	local status = main:CreateParagraph({ Title = "Status", Content = statusLine() })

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
			Rayfield:Notify({
				Title = "Gun Shop",
				Content = name and ("Requested: " .. name) or "Nothing affordable / nothing left",
				Duration = 3,
			})
		end,
	})

	uiStatus = function()
		pcall(function()
			status:Set({ Title = "Status", Content = statusLine() })
		end)
	end
else
	-- Rayfield failed to load (no HttpGet, blocked menu host). Minimal panel
	-- so the script still works on a bare executor.
	warn("[Snipe] Rayfield failed to load - using the fallback panel")

	local gui = Instance.new("ScreenGui")
	gui.Name = "SnipeFallback"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 999
	gui.Parent = LocalPlayer:WaitForChild("PlayerGui")

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(260, 250)
	frame.Position = UDim2.fromOffset(24, 120)
	frame.BackgroundColor3 = Color3.fromRGB(22, 22, 26)
	frame.BorderSizePixel = 0
	frame.Active = true
	frame.Draggable = true
	frame.Parent = gui

	local label = Instance.new("TextLabel")
	label.Size = UDim2.new(1, -16, 0, 52)
	label.Position = UDim2.fromOffset(8, 8)
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.Code
	label.TextSize = 12
	label.TextColor3 = Color3.fromRGB(200, 200, 210)
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.TextYAlignment = Enum.TextYAlignment.Top
	label.Text = "Snipe For Animals"
	label.Parent = frame

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Size = UDim2.new(1, -16, 0, 44)
	statusLabel.Position = UDim2.fromOffset(8, 62)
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
		b.TextSize = 13
		b.TextColor3 = Color3.fromRGB(235, 235, 240)
		b.Text = text
		b.Parent = frame
		b.Activated:Connect(onClick)
		return b
	end

	local snipe = button("Snipe: OFF", 8, 112, function()
		cfg.autoSnipe = not cfg.autoSnipe
		snipe.Text = cfg.autoSnipe and "Snipe: ON" or "Snipe: OFF"
	end)
	local reachBtn = button("Reach Lock: ON", 132, 112, function()
		cfg.onlyInReach = not cfg.onlyInReach
		reachBtn.Text = cfg.onlyInReach and "Reach Lock: ON" or "Reach Lock: OFF"
	end)
	local luckyBtn = button("Lucky: OFF", 8, 152, function()
		cfg.lucky = not cfg.lucky
		luckyBtn.Text = cfg.lucky and "Lucky: ON" or "Lucky: OFF"
		if LuckySnipeSwitch then
			LuckySnipeSwitch:FireServer(cfg.lucky)
		end
	end)
	local buyBtn = button("Auto Buy: OFF", 132, 152, function()
		cfg.autoBuyGun = not cfg.autoBuyGun
		buyBtn.Text = cfg.autoBuyGun and "Auto Buy: ON" or "Auto Buy: OFF"
	end)
	button("Shoot Once", 8, 192, function()
		local t = pickTarget()
		if t then
			shoot(t)
		end
	end)
	button("Free Chest", 132, 192, function()
		if FreeChestClaim then
			FreeChestClaim:FireServer()
		end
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

RunService.Heartbeat:Connect(function()
	local now = os.clock()

	if cfg.autoSnipe and now - lastShot >= cfg.delay then
		local t = pickTarget()
		if t then
			lastShot = now
			if cfg.aimCamera then
				aimCamera(t.pos)
			end
			shoot(t)
		end
	end

	if cfg.standOnLine and now - lastLine >= 2 then
		lastLine = now
		pcall(standOnLine)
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
end)

print(("[Snipe] loaded - delay %.2fs, %d animals in HerdView, reach %s")
	:format(cfg.delay, #herdModels(), tostring(reachEdgeZ())))
