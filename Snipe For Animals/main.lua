--[[
	Snipe For Animals - auto shoot + rare spawn watch (Rayfield)

	Shoot path is the one the game's own client uses (Client_Hunt fire()):
		ShotFx:FireServer(hitPosition)
		ShotTarget:FireServer(targetModel, hitPosition)
		HerdShoot:FireServer(herdId, luckySnipeOn)

	Targets: models under workspace.HerdView with an attribute "HerdId".
	Rarity:  Shared.Eggs.tierOf(name) + Shared.Eggs.TierRank (17 tiers).
	Biome:   Shared.Eggs.stageOf(name) -> "Farm", "Forest", "Ocean", ...
	"Rarest" = the top tier that actually exists in that animal's own biome.
	"Commons" = the bottom tier of that same biome.

	Unload button removes the UI and stops every loop.

	Inventory tab: Auto Equip Best (GunShopEquip + GunShop.best) and Auto Sell
	(finds the sell remote by name and prints which one it uses).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer

---------------------------------------------------------------------------
-- build tag and recent changes
-- The loading screen shows these, so a re-run proves the new file loaded.
---------------------------------------------------------------------------

local BUILD = "2026-12-14"
local CHANGES = "Unload at top of Session - Inventory tab: Auto Equip Best + Auto Sell - auto shoot logs each shot"

-- Re-execution guard: one window per session.
local shared = getgenv and getgenv() or _G
if shared.SnipeForAnimalsMain then
	pcall(shared.SnipeForAnimalsMain.destroy)
	shared.SnipeForAnimalsMain = nil
end

---------------------------------------------------------------------------
-- game modules and remotes
---------------------------------------------------------------------------

local Shared = ReplicatedStorage:WaitForChild("Shared", 30)
local Remotes = ReplicatedStorage:WaitForChild("Remotes", 30)

if not Shared or not Remotes then
	warn("[Snipe] Shared/Remotes not found - is this Snipe For Animals?")
	return
end

local function tryRequire(parent, name)
	local inst = parent and parent:FindFirstChild(name)
	if not inst then
		return nil
	end
	local ok, mod = pcall(require, inst)
	if ok then
		return mod
	end
	warn("[Snipe] require failed: " .. name .. " -> " .. tostring(mod))
	return nil
end

local Eggs = tryRequire(Shared, "Eggs")
local Creatures = tryRequire(Shared, "Creatures")
local Herd = tryRequire(Shared, "Herd")
local ScopeReach = tryRequire(Shared, "ScopeReach")
local AnimalIndex = tryRequire(Shared, "AnimalIndex")
local GunShop = tryRequire(Shared, "GunShop")

local ShotFx = Remotes:FindFirstChild("ShotFx")
local ShotTarget = Remotes:FindFirstChild("ShotTarget")
local HerdShoot = Remotes:FindFirstChild("HerdShoot")
local ScopeUse = Remotes:FindFirstChild("ScopeUse")
local GunShopEquip = Remotes:FindFirstChild("GunShopEquip")
local HerdRefused = Remotes:FindFirstChild("HerdRefused")
local CatchAnnounce = Remotes:FindFirstChild("CatchAnnounce")

local canFire = ShotFx ~= nil and ShotTarget ~= nil and HerdShoot ~= nil
if not canFire then
	warn("[Snipe] shot remotes missing (ShotFx / ShotTarget / HerdShoot)")
end

local baseDelay = (Herd and Herd.ShotCooldown or 0.3) + 0.05

---------------------------------------------------------------------------
-- tier and biome tables
---------------------------------------------------------------------------

local TierRank = (Eggs and Eggs.TierRank) or {}
local tierCache = {}

local function tierOf(name)
	if tierCache[name] then
		return tierCache[name]
	end
	local tier
	if Eggs and Eggs.tierOf then
		local ok, t = pcall(Eggs.tierOf, name)
		if ok and type(t) == "string" then
			tier = t
		end
	end
	tier = tier or "Common"
	tierCache[name] = tier
	return tier
end

local stageCache = {}

local function stageOf(name)
	if stageCache[name] then
		return stageCache[name]
	end
	local stage
	if Eggs and Eggs.stageOf then
		local ok, s = pcall(Eggs.stageOf, name)
		if ok and type(s) == "string" then
			stage = s
		end
	end
	stage = stage or "Unknown"
	stageCache[name] = stage
	return stage
end

-- Per-biome top and bottom tier, built from the game's own creature index.
-- AnimalIndex.stages() drops hidden/dev stages; the raw index keeps them, so
-- a fallback walk over Creatures.index() covers anything missing.
local biomeTop = {}
local biomeLow = {}

local function noteBiome(stage, tier)
	local rank = TierRank[tier]
	if not rank or not stage then
		return
	end
	local top = biomeTop[stage]
	if not top or rank > top.rank then
		biomeTop[stage] = { rank = rank, tier = tier }
	end
	local low = biomeLow[stage]
	if not low or rank < low.rank then
		biomeLow[stage] = { rank = rank, tier = tier }
	end
end

do
	local entries = {}
	if AnimalIndex and AnimalIndex.stages then
		local ok, stages = pcall(AnimalIndex.stages)
		if ok and type(stages) == "table" then
			for _, entry in ipairs(stages) do
				for _, animal in ipairs(entry.Animals or {}) do
					entries[#entries + 1] = animal
				end
			end
		end
	end
	if #entries == 0 and Creatures and Creatures.index then
		local ok, list = pcall(Creatures.index)
		if ok and type(list) == "table" then
			entries = list
		end
	end
	for _, animal in ipairs(entries) do
		if type(animal) == "table" and animal.name then
			noteBiome(animal.stage, animal.tier)
			stageCache[animal.name] = animal.stage or stageCache[animal.name]
			tierCache[animal.name] = animal.tier or tierCache[animal.name]
		end
	end
end

-- True when this animal is the last tier of its own biome.
local function isBiomeRarest(name)
	local stage = stageOf(name)
	local top = biomeTop[stage]
	if not top then
		return false
	end
	return TierRank[tierOf(name)] == top.rank
end

-- True when this animal is the first tier of its own biome.
local function isBiomeCommon(name)
	local stage = stageOf(name)
	local low = biomeLow[stage]
	if not low then
		return false
	end
	return TierRank[tierOf(name)] == low.rank
end

local function rankOf(name)
	return TierRank[tierOf(name)] or 0
end

---------------------------------------------------------------------------
-- state
---------------------------------------------------------------------------

local cfg = {
	autoShoot = false,
	mode = "Rarest",
	notifyRare = true,
	onlyInReach = true,
	lineLock = true,
	zoomHandshake = true,
	lucky = false,
	delay = baseDelay,
	autoEquip = false,
	autoSell = false,
	sellDelay = 30,
}

local stats = {
	shots = 0,
	caught = 0,
	refused = 0,
	rareSeen = 0,
	sells = 0,
	lastTarget = "-",
	lastReason = "-",
	lastEquip = "-",
}

local dead = false
local unloaded = false
local conns = {}

local function track(connection)
	if connection then
		conns[#conns + 1] = connection
	end
	return connection
end

local notify = function() end
local refreshStatus = function() end

-- Loop timers. They are declared before the UI, so a toggle callback can
-- reset one and the running loop sees the new value.
local lastShot = 0
local lastWatch = 0
local lastStatus = 0
local lastLine = 0
local lastEquip = 0
local lastSell = 0
local lastSay = 0

---------------------------------------------------------------------------
-- herd access
---------------------------------------------------------------------------

local function herdModels()
	local out = {}
	local view = Workspace:FindFirstChild("HerdView")
	if not view then
		return out
	end
	for _, model in ipairs(view:GetChildren()) do
		if model:IsA("Model") and model:GetAttribute("HerdId") ~= nil then
			out[#out + 1] = model
		end
	end
	return out
end

local partCache = setmetatable({}, { __mode = "k" })

local function bodyParts(model)
	local parts = partCache[model]
	if parts then
		return parts
	end
	parts = {}
	for _, descendant in ipairs(model:GetDescendants()) do
		if descendant:IsA("BasePart")
			and descendant.Name ~= "Hitbox"
			and descendant.Transparency < 1
		then
			parts[#parts + 1] = descendant
		end
	end
	partCache[model] = parts
	return parts
end

local function aimPoint(model)
	local camera = Workspace.CurrentCamera
	local origin = camera and camera.CFrame.Position
		or (LocalPlayer.Character and LocalPlayer.Character:GetPivot().Position)

	local best, bestDistance = nil, nil
	for _, part in ipairs(bodyParts(model)) do
		if origin then
			local distance = (part.Position - origin).Magnitude
			if not bestDistance or distance < bestDistance then
				best, bestDistance = part, distance
			end
		else
			best = part
			break
		end
	end
	if best then
		return best.Position
	end
	local ok, pivot = pcall(function()
		return model:GetPivot().Position
	end)
	return ok and pivot or nil
end

---------------------------------------------------------------------------
-- reach and line
---------------------------------------------------------------------------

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

local function inReach(position)
	if not cfg.onlyInReach or not position then
		return true
	end
	if not ScopeReach then
		return true
	end
	local ok, can = pcall(ScopeReach.canShoot, LocalPlayer, position.Z)
	return (not ok) or can == true
end

local function firstLine()
	if not ScopeReach or not ScopeReach.lines then
		return nil, nil
	end
	local ok, position, facing = pcall(function()
		local pads = ScopeReach.lines()
		local pad = pads and pads[1]
		if not pad then
			return nil, nil
		end
		return ScopeReach.lineOf(pad)
	end)
	if ok and typeof(position) == "Vector3" then
		if typeof(facing) ~= "Vector3" then
			facing = Vector3.new(0, 0, 1)
		end
		return position, facing
	end
	return nil, nil
end

local function onLine()
	local position = firstLine()
	local character = LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not position or not root then
		return false
	end
	return (root.Position - position).Magnitude <= 8
end

local function lineLock()
	local position, facing = firstLine()
	if not position then
		return false, "no ScopeZone pad"
	end
	local character = LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not root then
		return false, "no character"
	end
	local flat = Vector3.new(facing.X, 0, facing.Z)
	if flat.Magnitude < 0.001 then
		flat = Vector3.new(0, 0, 1)
	end
	local ok = pcall(function()
		root.CFrame = CFrame.lookAt(position, position + flat.Unit)
	end)
	return ok, ok and nil or "teleport blocked"
end

---------------------------------------------------------------------------
-- target pick
---------------------------------------------------------------------------

-- mode "Rarest": only biome-top-tier animals. Falls back to the highest
-- rank on screen when no top-tier animal is spawned.
-- mode "Commons": only biome-bottom-tier animals. Falls back to the lowest.
local function pickTarget()
	local view = Workspace:FindFirstChild("HerdView")
	if not view then
		return nil, "no HerdView (walk to the hunting line)"
	end
	local models = herdModels()
	if #models == 0 then
		return nil, "HerdView is empty"
	end

	local camera = Workspace.CurrentCamera
	local origin = camera and camera.CFrame.Position or Vector3.zero

	local strict = {}
	local fallback = nil
	local blocked = 0

	for _, model in ipairs(models) do
		local position = aimPoint(model)
		if position then
			if not inReach(position) then
				blocked = blocked + 1
			else
				local name = model.Name
				local distance = (position - origin).Magnitude
				local candidate = {
					model = model,
					pos = position,
					name = name,
					tier = tierOf(name),
					rank = rankOf(name),
					dist = distance,
				}
				local wanted
				if cfg.mode == "Commons" then
					wanted = isBiomeCommon(name)
				else
					wanted = isBiomeRarest(name)
				end
				if wanted then
					strict[#strict + 1] = candidate
				end
				local better
				if cfg.mode == "Commons" then
					better = not fallback or candidate.rank < fallback.rank
				else
					better = not fallback or candidate.rank > fallback.rank
				end
				if better then
					fallback = candidate
				end
			end
		end
	end

	local pool = #strict > 0 and strict or (fallback and { fallback } or {})
	if #pool == 0 then
		return nil, ("all %d animals out of reach (edge %s)"):format(
			blocked,
			tostring(reachEdgeZ())
		)
	end

	-- Same tier: the farther animal is worth more cash (StageCash ladder).
	local chosen = pool[1]
	for index = 2, #pool do
		local candidate = pool[index]
		if candidate.rank == chosen.rank and candidate.dist > chosen.dist then
			chosen = candidate
		end
	end
	return chosen, nil
end

---------------------------------------------------------------------------
-- shoot
---------------------------------------------------------------------------

local function shoot(target)
	if not canFire then
		return false, "shot remotes missing"
	end
	local herdId = target.model:GetAttribute("HerdId")
	if herdId == nil then
		return false, "model has no HerdId"
	end

	-- The server reads reach from ScopeUse. Max zoom is max reach.
	if cfg.zoomHandshake and ScopeUse then
		pcall(function()
			ScopeUse:FireServer(1)
		end)
	end

	local ok = pcall(function()
		ShotFx:FireServer(target.pos)
		ShotTarget:FireServer(target.model, target.pos)
		HerdShoot:FireServer(herdId, cfg.lucky)
	end)
	if not ok then
		return false, "FireServer error"
	end

	stats.shots = stats.shots + 1
	stats.lastTarget = ("%s [%s]"):format(target.name or target.model.Name, target.tier or "?")
	return true
end

---------------------------------------------------------------------------
-- rare spawn watch
---------------------------------------------------------------------------

local alerted = {}   -- HerdId -> true, so one notice per animal
local alertedAt = {} -- HerdId -> os.clock(), pruned for memory
local ALERT_KEEP = 300

local function pruneAlerts(now)
	for id, at in pairs(alertedAt) do
		if now - at > ALERT_KEEP then
			alerted[id] = nil
			alertedAt[id] = nil
		end
	end
end

-- Sets are keyed by HerdId; reject anything that is not a scalar key.
local function forgetIfGone(seenNow)
	for herdId in pairs(alerted) do
		if not seenNow[herdId] then
			alerted[herdId] = nil
			alertedAt[herdId] = nil
		end
	end
end

local function watchRares()
	local models = herdModels()
	local seenNow = {}
	local found = {}

	for _, model in ipairs(models) do
		local herdId = model:GetAttribute("HerdId")
		seenNow[herdId] = true
		local name = model.Name
		if cfg.notifyRare and isBiomeRarest(name) and not alerted[herdId] then
			alerted[herdId] = true
			alertedAt[herdId] = os.clock()
			stats.rareSeen = stats.rareSeen + 1
			found[#found + 1] = name
		end
	end

	-- Forget animals that left the screen, so a return trip alerts again.
	forgetIfGone(seenNow)
	pruneAlerts(os.clock())

	for _, name in ipairs(found) do
		local stage = stageOf(name)
		local top = biomeTop[stage]
		local odds = "?"
		if Herd and Herd.catchOdds then
			local ok, value = pcall(Herd.catchOdds, name, 1)
			if ok and value then
				odds = tostring(value)
			end
		end
		local content = ("%s [%s] appeared in %s - rarest of that biome, 1 in %s"):format(
			name,
			tostring(top and top.tier or tierOf(name)),
			stage,
			odds
		)
		stats.lastReason = "rare: " .. name
		print("[Snipe] " .. content)
		notify("Rare animal", content)
	end
end

---------------------------------------------------------------------------
-- events
---------------------------------------------------------------------------

if HerdRefused then
	track(HerdRefused.OnClientEvent:Connect(function(herdId, reason)
		stats.refused = stats.refused + 1
		stats.lastReason = tostring(reason)
		print("[Snipe] refused: " .. tostring(reason))
	end))
end

if CatchAnnounce then
	track(CatchAnnounce.OnClientEvent:Connect(function()
		stats.caught = stats.caught + 1
	end))
end

---------------------------------------------------------------------------
-- status text
---------------------------------------------------------------------------

local function statusText()
	local edge = reachEdgeZ()
	local models = herdModels()
	local rares = 0
	for _, model in ipairs(models) do
		if isBiomeRarest(model.Name) then
			rares = rares + 1
		end
	end
	return ("herd %d | rarest here %d | reachZ %s | auto %s %.2fs | shots %d | caught %d | refused %d | last %s"):format(
		#models,
		rares,
		edge and tostring(math.floor(edge)) or "?",
		cfg.autoShoot and "ON" or "off",
		tonumber(cfg.delay) or 0,
		stats.shots,
		stats.caught,
		stats.refused,
		stats.lastTarget
	)
end

---------------------------------------------------------------------------
-- inventory: equip best gun + sell
---------------------------------------------------------------------------

-- Remote names change between updates, so the sell remote is found by name
-- instead of being hard-coded. The exact name is printed at load, and the
-- Session tab has a button that lists every remote.
local function remotesMatching(word)
	local out = {}
	local lowerWord = string.lower(word)
	for _, inst in ipairs(Remotes:GetChildren()) do
		local isRemote = inst:IsA("RemoteEvent") or inst:IsA("RemoteFunction")
		if isRemote and string.find(string.lower(inst.Name), lowerWord, 1, true) then
			out[#out + 1] = inst
		end
	end
	table.sort(out, function(a, b)
		return #a.Name < #b.Name
	end)
	return out
end

local function pickRemote(list, preferred)
	local byName = {}
	for _, inst in ipairs(list) do
		byName[inst.Name] = inst
	end
	for _, name in ipairs(preferred) do
		if byName[name] then
			return byName[name]
		end
	end
	return list[1]
end

local SELL_NAMES = {
	"SellAll", "SellAnimals", "AnimalSell", "SellAllAnimals",
	"SellCatch", "SellInventory", "Sell",
}

local sellRemote = pickRemote(remotesMatching("sell"), SELL_NAMES)

if sellRemote then
	print("[Snipe] sell remote: " .. sellRemote.Name .. " (" .. sellRemote.ClassName .. ")")
else
	warn("[Snipe] no sell remote found - open Session and press List remotes")
end

if not GunShopEquip then
	warn("[Snipe] GunShopEquip remote missing - equip best will not work")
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

local function equippedGunId()
	return LocalPlayer:GetAttribute("GunId")
end

-- Equips the strongest gun you own. GunShop.best() is the game's own pick;
-- the Order walk is the fallback when that function is missing.
local function equipBest()
	if not GunShopEquip then
		return false, "GunShopEquip remote missing"
	end

	if GunShop and GunShop.best then
		local ok, gun = pcall(GunShop.best, LocalPlayer)
		if ok and type(gun) == "table" and gun.Id then
			local name = tostring(gun.Name or gun.Id)
			if equippedGunId() ~= gun.Id then
				pcall(function()
					GunShopEquip:FireServer(gun.Id)
				end)
				stats.lastEquip = name
				return true, name
			end
			stats.lastEquip = name
			return true, name .. " (already held)"
		end
	end

	local owned = ownedMap()
	if not owned then
		return false, "owned gun list unavailable"
	end
	local best
	for _, gun in ipairs(gunList()) do
		if owned[gun.Id] and (not best or (gun.Order or 0) > (best.Order or 0)) then
			best = gun
		end
	end
	if not best then
		return false, "no gun owned"
	end
	local name = tostring(best.Name or best.Id)
	if equippedGunId() ~= best.Id then
		pcall(function()
			GunShopEquip:FireServer(best.Id)
		end)
	end
	stats.lastEquip = name
	return true, name
end

-- Sells everything the server will take. RemoteFunction returns the result;
-- RemoteEvent gets a plain call with no arguments.
local function sellNow()
	if not sellRemote then
		return false, "no sell remote found"
	end
	local ok, result = pcall(function()
		if sellRemote:IsA("RemoteFunction") then
			return sellRemote:InvokeServer()
		end
		sellRemote:FireServer()
		return true
	end)
	if not ok then
		return false, "sell call failed"
	end
	stats.sells = stats.sells + 1
	if result == true then
		return true, "sent"
	end
	return true, tostring(result)
end

local function listRemotes()
	local names = {}
	for _, inst in ipairs(Remotes:GetChildren()) do
		names[#names + 1] = inst.Name .. " (" .. inst.ClassName .. ")"
	end
	table.sort(names)
	print("[Snipe] remotes in ReplicatedStorage.Remotes:")
	for _, line in ipairs(names) do
		print("  " .. line)
	end
	return #names
end

---------------------------------------------------------------------------
-- Rayfield UI
---------------------------------------------------------------------------

local Rayfield = loadstring(game:HttpGet("https://sirius.menu/rayfield"))()

local Window = Rayfield:CreateWindow({
	Name = "Snipe For Animals " .. BUILD,
	LoadingTitle = "Snipe For Animals " .. BUILD,
	LoadingSubtitle = CHANGES,
	ConfigurationSaving = {
		Enabled = true,
		FolderName = "SnipeForAnimals",
		FileName = "main",
	},
	KeySystem = false,
})

notify = function(title, content)
	pcall(function()
		Rayfield:Notify({
			Title = title,
			Content = content,
			Duration = 6,
			Image = 4483362458,
		})
	end)
end

local shootTab = Window:CreateTab("Auto Shoot", 4483362458)
local watchTab = Window:CreateTab("Rare Watch", 4483362458)
local invTab = Window:CreateTab("Inventory", 4483362458)
local sessionTab = Window:CreateTab("Session", 4483362458)

-- Paragraph boxes are not in every Rayfield build. Try a paragraph first,
-- then a label. A failed box must not stop the script.
local function textBox(tab, title, content)
	local ok, para = pcall(function()
		return tab:CreateParagraph({ Title = title, Content = content })
	end)
	if ok and para then
		return para
	end
	warn("[Snipe] Paragraph failed: " .. tostring(para))
	local okLabel, label = pcall(function()
		return tab:CreateLabel(title .. " - " .. content)
	end)
	if okLabel and label then
		return {
			Set = function(_, settings)
				pcall(function()
					label:Set(tostring(settings.Title) .. " - " .. tostring(settings.Content))
				end)
			end,
		}
	end
	return { Set = function() end }
end

shootTab:CreateSection("Auto shoot")

shootTab:CreateToggle({
	Name = "Auto Shoot",
	CurrentValue = false,
	Flag = "AutoShoot",
	Callback = function(value)
		cfg.autoShoot = value
		print("[Snipe] auto shoot " .. (value and "on" or "off"))
		if value then
			-- Fire at once instead of waiting out the first delay.
			lastShot = 0
		end
		notify("Auto Shoot", value and "on" or "off")
	end,
})

shootTab:CreateDropdown({
	Name = "Target",
	Options = { "Rarest", "Commons" },
	CurrentOption = { cfg.mode },
	Flag = "Mode",
	Callback = function(option)
		local value = type(option) == "table" and option[1] or option
		if value == "Rarest" or value == "Commons" then
			cfg.mode = value
		end
	end,
})

textBox(shootTab, "Target rule", "Rarest = the last tier of the animal's own biome. Commons = the first tier. Falls back to the highest or lowest rank on screen.")

shootTab:CreateSlider({
	Name = "Fire delay",
	Range = { 0.35, 3 },
	Increment = 0.05,
	Suffix = "s",
	CurrentValue = cfg.delay,
	Flag = "Delay",
	Callback = function(value)
		cfg.delay = math.max(baseDelay, value)
	end,
})

shootTab:CreateToggle({
	Name = "Only shoot in reach",
	CurrentValue = true,
	Flag = "OnlyInReach",
	Callback = function(value)
		cfg.onlyInReach = value
	end,
})

shootTab:CreateToggle({
	Name = "Line lock (stay on the pad)",
	CurrentValue = true,
	Flag = "LineLock",
	Callback = function(value)
		cfg.lineLock = value
	end,
})

shootTab:CreateToggle({
	Name = "Zoom handshake (ScopeUse 1.0)",
	CurrentValue = true,
	Flag = "ZoomHandshake",
	Callback = function(value)
		cfg.zoomHandshake = value
	end,
})

shootTab:CreateButton({
	Name = "Shoot once (test)",
	Callback = function()
		local target, reason = pickTarget()
		if not target then
			notify("No shot", tostring(reason))
			return
		end
		local ok, err = shoot(target)
		notify("Shot", ok and (target.name .. " [" .. tostring(target.tier) .. "]") or tostring(err))
	end,
})

watchTab:CreateSection("Rare spawns")

watchTab:CreateToggle({
	Name = "Notify when a biome rarest spawns",
	CurrentValue = true,
	Flag = "NotifyRare",
	Callback = function(value)
		cfg.notifyRare = value
	end,
})

textBox(watchTab, "Why every biome's last tier", "Each biome has its own top tier. Farm ends at Mystery, Ocean ends at Mystery, Subzero ends at Mystery - the names differ. The watch reads Shared.Eggs.tierOf and the creature index, so it follows the live tables.")

watchTab:CreateButton({
	Name = "Scan now",
	Callback = function()
		watchRares()
		local count = #herdModels()
		notify("Scan", count == 0 and "no animals on screen" or (count .. " animals checked"))
	end,
})

-- Unload goes first in the tab. A long tab needs scrolling, so a button
-- at the bottom can sit out of sight. The top is always on screen.
sessionTab:CreateSection("Unload")

sessionTab:CreateButton({
	Name = "Unload UI",
	Callback = function()
		cfg.autoShoot = false
		notify("Unload UI", "closing the window")
		-- Defer: the notify needs one frame before the window is destroyed.
		task.defer(function()
			local api = shared.SnipeForAnimalsMain
			if api and api.destroy then
				pcall(api.destroy)
			end
		end)
	end,
})

print("[Snipe] Session tab: Unload UI button added")

invTab:CreateSection("Equip best gun")

invTab:CreateToggle({
	Name = "Auto Equip Best",
	CurrentValue = false,
	Flag = "AutoEquip",
	Callback = function(value)
		cfg.autoEquip = value
		if value then
			local ok, name = equipBest()
			notify("Auto Equip Best", tostring(name))
		end
	end,
})

invTab:CreateButton({
	Name = "Equip best now",
	Callback = function()
		local ok, name = equipBest()
		notify("Equip best", tostring(name))
	end,
})

invTab:CreateSection("This build")

textBox(invTab, "Build " .. BUILD, CHANGES)

invTab:CreateSection("Sell")

if sellRemote then
	textBox(invTab, "Sell remote", "Using " .. sellRemote.Name .. ". Sell now calls it once. Auto Sell calls it on the timer below.")
end

invTab:CreateToggle({
	Name = "Auto Sell",
	CurrentValue = false,
	Flag = "AutoSell",
	Callback = function(value)
		cfg.autoSell = value
		if value and not sellRemote then
			notify("Auto Sell", "no sell remote found - open Session, press List remotes")
		end
	end,
})

invTab:CreateSlider({
	Name = "Sell every",
	Range = { 5, 120 },
	Increment = 5,
	Suffix = "s",
	CurrentValue = 30,
	Flag = "SellDelay",
	Callback = function(value)
		cfg.sellDelay = value
	end,
})

invTab:CreateButton({
	Name = "Sell now",
	Callback = function()
		local ok, result = sellNow()
		notify("Sell", ok and ("sent - " .. tostring(result)) or tostring(result))
	end,
})

sessionTab:CreateSection("Session")

local statusParagraph = textBox(sessionTab, "Status", statusText())
refreshStatus = function()
	pcall(function()
		statusParagraph:Set({ Title = "Status", Content = statusText() })
	end)
end

sessionTab:CreateButton({
	Name = "Snap to the shooting line",
	Callback = function()
		local ok, err = lineLock()
		notify("Line lock", ok and "moved to the pad" or tostring(err))
	end,
})

sessionTab:CreateButton({
	Name = "List remotes (console)",
	Callback = function()
		local count = listRemotes()
		notify("Remotes", count .. " names printed in the console")
	end,
})

textBox(sessionTab, "About unload", "Unload UI closes the window and stops every loop. Run the router again to load it back.")

---------------------------------------------------------------------------
-- loops
---------------------------------------------------------------------------

track(RunService.Heartbeat:Connect(function()
	if dead then
		return
	end
	local now = os.clock()

	if cfg.lineLock and now - lastLine >= 3 then
		lastLine = now
		if not onLine() then
			pcall(lineLock)
		end
	end

	if now - lastWatch >= 0.5 then
		lastWatch = now
		pcall(watchRares)
	end

	local delay = tonumber(cfg.delay) or baseDelay
	if delay < baseDelay then
		delay = baseDelay
	end
	if cfg.autoShoot and now - lastShot >= delay then
		lastShot = now
		local target, reason = pickTarget()
		if target then
			local ok, err = shoot(target)
			if ok then
				print(("[Snipe] auto shot %s [%s]"):format(tostring(target.name), tostring(target.tier)))
			else
				stats.lastReason = tostring(err)
				print("[Snipe] auto shot failed: " .. tostring(err))
			end
		else
			stats.lastReason = tostring(reason)
			-- Quiet report, at most every 2s, so a wait is visible in the console.
			if now - lastSay >= 2 then
				lastSay = now
				print("[Snipe] auto: waiting - " .. tostring(reason))
			end
		end
	end

	if cfg.autoEquip and now - lastEquip >= 3 then
		lastEquip = now
		pcall(equipBest)
	end

	if cfg.autoSell and now - lastSell >= cfg.sellDelay then
		lastSell = now
		pcall(sellNow)
	end

	if now - lastStatus >= 1 then
		lastStatus = now
		refreshStatus()
	end
end))

---------------------------------------------------------------------------
-- teardown
---------------------------------------------------------------------------

local function destroy()
	if unloaded then
		return
	end
	unloaded = true
	dead = true
	cfg.autoShoot = false
	cfg.autoEquip = false
	cfg.autoSell = false

	for _, connection in ipairs(conns) do
		pcall(function()
			connection:Disconnect()
		end)
	end
	table.clear(conns)

	pcall(function()
		Rayfield:Destroy()
	end)

	if shared.SnipeForAnimalsMain and shared.SnipeForAnimalsMain.destroy == destroy then
		shared.SnipeForAnimalsMain = nil
	end
	print("[Snipe] unloaded")
end

shared.SnipeForAnimalsMain = { destroy = destroy }

print("[Snipe] build " .. BUILD .. " | " .. CHANGES)
print("[Snipe] loaded | herd " .. #herdModels() .. " | line " .. tostring(onLine()))
