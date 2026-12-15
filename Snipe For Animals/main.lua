--[[
	Snipe For Animals - auto shoot + rare spawn watch (Rayfield)

	Shoot path is the one the game's own client uses (Client_Hunt fire()):
		ShotFx:FireServer(hitPosition)
		HerdShoot:FireServer(herdId, luckySnipeOn, shotSeq)
	shotSeq counts animal shots per session. The 2026-12-15 game update
	made the server refuse shots without it, and manual shots advance the
	server's count, so the script counter starts high to stay ahead.
	ShotTarget is the tagged-target path; the game does not fire it for
	animals, and neither does this script.

	Targets: models under workspace.HerdView with an attribute "HerdId".
	Rarity:  Shared.Eggs.tierOf(name) + Shared.Eggs.TierRank (17 tiers).
	Biome:   Shared.Eggs.stageOf(name) -> "Farm", "Forest", "Ocean", ...
	"Rarest" = the top tier that actually exists in that animal's own biome.
	"Commons" = the bottom tier of that same biome.
	Biome:   only animals in the best biome that is in reach are shot.

	The Auto Shoot tab status shows herd / shots / caught / refused and the
	last reason (waiting reason or the server's HerdRefused reason) on
	screen, so a game update that breaks shooting says why without a
	console. Shot remotes re-resolve if they replicate late.

	Unload button removes the UI and stops every loop.

	Inventory tab: Auto Equip Best Pet and Auto Sell. Both use the EggAction remote:
		EggAction:FireServer("EquipBest")
		EggAction:FireServer("SellAll")
	"EquipBest" is the same call the game's own EQUIP BEST button sends
	(Pets menu -> Inventory.send("EquipBest")). It equips the best pets.

	Training tab: Auto 2x. While the player is in training
	(Player attribute "AfkTraining" == true) it fires
		AfkBoost:FireServer()
	The game's own x2 tap button sends the same empty call. The game keeps
	a tap cooldown in PlayerGui.Private attribute "AfkTapAt", so the boost
	fires when that time has passed and the boost is about to run out.

	Upgrades tab: auto upgrade the training area, auto buy the next gun and
	auto upgrade the base. Same calls the game's own boards send:
		AfkUpgrade:FireServer()        (UpgradePopup, training dummy level)
		GunShopBuy:FireServer(gunId)   (GunShopHud, buy a gun)
		FarmUpgrade:FireServer()       (FarmBoard, base level)
	Prices come from Farm.Prices, AfkStation.Levels and GunShop.ById, and the
	buy waits until the player attribute "Money" covers the price.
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

local BUILD = "2026-12-15f"
local CHANGES = "Shot sequence now mirrors the game's counter exactly (syncs on manual shots); UI elements that fail on this executor no longer blank tabs"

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
local Clock = tryRequire(Shared, "Clock")
local Farm = tryRequire(Shared, "Farm")
local AfkStation = tryRequire(Shared, "AfkStation")
local GunShop = tryRequire(Shared, "GunShop")

local ShotFx = Remotes:FindFirstChild("ShotFx")
local ShotTarget = Remotes:FindFirstChild("ShotTarget")
local HerdShoot = Remotes:FindFirstChild("HerdShoot")
local ScopeUse = Remotes:FindFirstChild("ScopeUse")
local HerdRefused = Remotes:FindFirstChild("HerdRefused")
local CatchAnnounce = Remotes:FindFirstChild("CatchAnnounce")

local AfkBoost = Remotes:FindFirstChild("AfkBoost")

-- The shot remotes are re-resolved on demand: if they replicate late (or a
-- game update moves them), a load-time miss must not disable shooting for
-- the whole session.
local function resolveShotRemotes()
	if not ShotFx then
		ShotFx = Remotes:FindFirstChild("ShotFx")
	end
	if not ShotTarget then
		ShotTarget = Remotes:FindFirstChild("ShotTarget")
	end
	if not HerdShoot then
		HerdShoot = Remotes:FindFirstChild("HerdShoot")
	end
	if not ScopeUse then
		ScopeUse = Remotes:FindFirstChild("ScopeUse")
	end
	return ShotFx ~= nil and HerdShoot ~= nil
end

-- Only the remotes an animal shot actually needs. ShotTarget is the
-- tagged-target path and is not fired for animals.
local function missingShotRemotes()
	local missing = {}
	if not ShotFx then
		missing[#missing + 1] = "ShotFx"
	end
	if not HerdShoot then
		missing[#missing + 1] = "HerdShoot"
	end
	return missing
end

if not resolveShotRemotes() then
	warn("[Snipe] shot remotes missing at load (ShotFx / ShotTarget / HerdShoot) - will keep looking")
end

if AfkBoost then
	print("[Snipe] AfkBoost found - auto 2x is ready")
else
	warn("[Snipe] AfkBoost remote missing - auto 2x will not work")
end

local FarmUpgrade = Remotes:FindFirstChild("FarmUpgrade")
local AfkUpgrade = Remotes:FindFirstChild("AfkUpgrade")
local GunShopBuy = Remotes:FindFirstChild("GunShopBuy")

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

-- Biome order from the game's own stage list: Farm first, later biomes after.
-- A higher number is a better biome, so the shooter can stay in the best one.
local stageOrder = {}

do
	if AnimalIndex and AnimalIndex.stages then
		local ok, stages = pcall(AnimalIndex.stages)
		if ok and type(stages) == "table" then
			for index, entry in ipairs(stages) do
				if type(entry) == "table" and type(entry.Name) == "string" then
					stageOrder[entry.Name] = tonumber(entry.Order) or index
				end
			end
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
	autoBoost = false,
	autoTrain = false,
	autoGun = false,
	autoBase = false,
	upgradeDelay = 3,
}

local stats = {
	shots = 0,
	caught = 0,
	refused = 0,
	rareSeen = 0,
	sells = 0,
	boosts = 0,
	lastBoost = "-",
	upgrades = 0,
	lastTarget = "-",
	lastReason = "-",
	lastEquip = "-",
	biome = "-",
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
local shootStatus = nil -- Auto Shoot tab status box, assigned in the UI section

-- Loop timers. They are declared before the UI, so a toggle callback can
-- reset one and the running loop sees the new value.
local lastShot = 0
local lastWatch = 0
local lastStatus = 0
local lastLine = 0
local lastEquip = 0
local lastSell = 0
local lastBoost = 0
local lastUpgrade = 0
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
	if #out == 0 then
		-- Update-proofing: the animals may be nested under folders now.
		for _, model in ipairs(view:GetDescendants()) do
			if model:IsA("Model") and model:GetAttribute("HerdId") ~= nil then
				out[#out + 1] = model
			end
		end
	end
	return out
end

-- How many models HerdView holds at all, HerdId or not. Herd 0 with models
-- present means the HerdId attribute changed in an update.
local function herdViewModelCount()
	local view = Workspace:FindFirstChild("HerdView")
	if not view then
		return -1
	end
	local count = 0
	for _, model in ipairs(view:GetDescendants()) do
		if model:IsA("Model") then
			count = count + 1
		end
	end
	return count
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

-- The stages the player can actually shoot into at the current zoom,
-- computed the way the game computes them (Client_CaveWalkers
-- reachStages): the stage at the reach edge and the stage one view
-- distance behind it. HerdView also draws nearby stages for scenery;
-- animals in those view-only stages are refused as "Gone", so the
-- target pick stays inside the reach stages like manual shooting does.
local function reachStages()
	if not ScopeReach or not ScopeReach.stageAt then
		return nil
	end
	local ok, stages = pcall(function()
		local edge = ScopeReach.edge(ScopeReach.zoomOf(LocalPlayer))
		if type(edge) ~= "number" then
			return nil
		end
		local set = {}
		local _, atEdge = ScopeReach.stageAt(edge - 0.01)
		if atEdge then
			set[atEdge] = true
		end
		local _, behind = ScopeReach.stageAt(edge - (ScopeReach.ViewDistance or 100))
		if behind then
			set[behind] = true
		end
		if next(set) == nil then
			return nil
		end
		return set
	end)
	if ok then
		return stages
	end
	return nil
end

local function stageNumberAt(z)
	if not ScopeReach or not ScopeReach.stageAt or type(z) ~= "number" then
		return nil
	end
	local ok, _, number = pcall(ScopeReach.stageAt, z)
	if ok then
		return number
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

-- The rule: shoot only in the best biome that is in reach. The biome list comes
-- from the game, so a later stage is a better biome. Inside that biome,
-- "Rarest" takes the top tier and "Commons" the bottom tier, with the same
-- fallback when neither is on screen.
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

	local stages = reachStages()
	local reachable = {}
	local blocked = 0
	local viewOnly = 0

	for _, model in ipairs(models) do
		local position = aimPoint(model)
		if position then
			if not inReach(position) then
				blocked = blocked + 1
			elseif stages and not stages[stageNumberAt(position.Z)] then
				-- Drawn for scenery, not in a stage the player can shoot
				-- into at this zoom. The server refuses these as "Gone".
				viewOnly = viewOnly + 1
			else
				local name = model.Name
				local stage = stageOf(name)
				reachable[#reachable + 1] = {
					model = model,
					pos = position,
					name = name,
					tier = tierOf(name),
					rank = rankOf(name),
					stage = stage,
					stageRank = stageOrder[stage] or 0,
					dist = (position - origin).Magnitude,
				}
			end
		end
	end

	if #reachable == 0 then
		if viewOnly > 0 and blocked == 0 then
			return nil, ("%d animals on screen are in view-only stages (scope in / raise RANGE to shoot farther)"):format(viewOnly)
		end
		return nil, ("all %d animals out of reach (edge %s)"):format(
			blocked + viewOnly,
			tostring(reachEdgeZ())
		)
	end

	-- Pick the best biome first. One animal in a better biome beats many
	-- animals in a lower one.
	local best = reachable[1]
	for index = 2, #reachable do
		local candidate = reachable[index]
		if candidate.stageRank > best.stageRank then
			best = candidate
		end
	end

	local biome = best.stage
	if stats.biome ~= biome then
		stats.biome = biome
		print("[Snipe] best reachable biome: " .. tostring(biome))
	end

	local strict = {}
	local fallback = nil
	for _, candidate in ipairs(reachable) do
		if candidate.stage == biome then
			local wanted
			if cfg.mode == "Commons" then
				wanted = isBiomeCommon(candidate.name)
			else
				wanted = isBiomeRarest(candidate.name)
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

	local pool = #strict > 0 and strict or (fallback and { fallback } or {})
	if #pool == 0 then
		return nil, ("no animals in the best reachable biome (%s)"):format(tostring(biome))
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

-- The game counts animal shots per session and sends the count as
-- HerdShoot's third argument (Client_Hunt fire(): seq = seq + 1, then
-- HerdShoot:FireServer(herdId, luckyOn, seq)). Since the 2026-12-15
-- update the server refuses shots that arrive without it, and the
-- refusal is "Gone" when the number is not the exact next one: a
-- counter starting at 100000 was refused every time, and so was one
-- starting at 1 after manual shots had advanced the game's count.
-- So this counter mirrors the game's exactly: it starts at 0 and a
-- namecall hook adopts the game's number whenever a manual shot fires.
local shotSeq = 0

pcall(function()
	if type(hookmetamethod) ~= "function" or type(getnamecallmethod) ~= "function" then
		return
	end
	local function wrap(fn)
		if type(newcclosure) == "function" then
			local ok, wrapped = pcall(newcclosure, fn)
			if ok then
				return wrapped
			end
		end
		return fn
	end
	local original
	original = hookmetamethod(game, "__namecall", wrap(function(self, ...)
		if not dead and self == HerdShoot and getnamecallmethod() == "FireServer" then
			local _, _, seq = ...
			if type(seq) == "number" and seq > shotSeq then
				shotSeq = seq
			end
		end
		return original(self, ...)
	end))
end)

local function shoot(target)
	if not resolveShotRemotes() then
		return false, "shot remotes missing: " .. table.concat(missingShotRemotes(), ", ")
	end
	local herdId = target.model:GetAttribute("HerdId")
	if herdId == nil then
		return false, "model has no HerdId"
	end

	-- ScopeUse tells the server the RANGE slider position. Firing max
	-- (1) while the client zoom is low inflates the reach edge, so the
	-- pick chooses far animals the server does not have registered for
	-- this player and refuses them as "Gone". Only initialize it when
	-- the player has no zoom set yet; otherwise leave the real value.
	if cfg.zoomHandshake and ScopeUse and LocalPlayer:GetAttribute("ScopeZoom") == nil then
		pcall(function()
			ScopeUse:FireServer(1)
		end)
	end

	shotSeq = shotSeq + 1
	local seq = shotSeq
	-- Mirror the game's herd path exactly: ShotFx, then HerdShoot.
	-- ShotTarget belongs to the tagged-target path; the game does not
	-- fire it for animals.
	local ok = pcall(function()
		ShotFx:FireServer(target.pos)
		HerdShoot:FireServer(herdId, cfg.lucky, seq)
	end)
	if not ok then
		return false, "FireServer error"
	end

	stats.shots = stats.shots + 1
	stats.lastTarget = ("%s [%s] st%s"):format(
		target.name or target.model.Name,
		target.tier or "?",
		tostring(stageNumberAt(target.pos and target.pos.Z) or "?")
	)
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

-- A level change is the server's answer, so print it.
track(LocalPlayer:GetAttributeChangedSignal("FarmLevel"):Connect(function()
	print("[Snipe] base level now " .. tostring(LocalPlayer:GetAttribute("FarmLevel")))
end))

track(LocalPlayer:GetAttributeChangedSignal("AfkTargetLevel"):Connect(function()
	print("[Snipe] training area level now " .. tostring(LocalPlayer:GetAttribute("AfkTargetLevel")))
end))

-- Entering training should boost at once, not after the next full wait.
track(LocalPlayer:GetAttributeChangedSignal("AfkTraining"):Connect(function()
	lastBoost = 0
	if cfg.autoBoost then
		print("[Snipe] training " .. (inTraining() and "started" or "ended"))
	end
end))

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
	local missing = missingShotRemotes()
	local herdNote = ""
	if #models == 0 then
		local total = herdViewModelCount()
		if total < 0 then
			herdNote = " (no HerdView)"
		elseif total > 0 then
			herdNote = (" (%d models, none with HerdId)"):format(total)
		else
			herdNote = " (HerdView empty)"
		end
	end
	return ("herd %d%s | rarest here %d | reachZ %s | biome %s\nauto %s %.2fs | shots %d | caught %d | refused %d | last %s\nremotes %s | seq %d | zoom %s | reason: %s"):format(
		#models,
		herdNote,
		rares,
		edge and tostring(math.floor(edge)) or "?",
		tostring(stats.biome),
		cfg.autoShoot and "ON" or "off",
		tonumber(cfg.delay) or 0,
		stats.shots,
		stats.caught,
		stats.refused,
		stats.lastTarget,
		#missing == 0 and "ok" or ("missing " .. table.concat(missing, ", ")),
		shotSeq,
		tostring(LocalPlayer:GetAttribute("ScopeZoom") or "unset"),
		tostring(stats.lastReason)
	)
end

---------------------------------------------------------------------------
-- inventory: equip best pet + sell
---------------------------------------------------------------------------

-- The game's Pets menu (Client_PetsHud) wires its EQUIP BEST button like this:
--   Inventory.send("EquipBest")  ->  EggAction:FireServer("EquipBest")
-- The same remote also sells:
--   Inventory.send("SellAll")    ->  EggAction:FireServer("SellAll")
-- So the client only sends the action name. The server picks the pets.
local EggAction = Remotes:FindFirstChild("EggAction")
local EggResult = Remotes:FindFirstChild("EggResult")

-- EggResult is the server's answer to an action. Print the answer for 5s after
-- an equip or a sell, so a failure is visible in the console.
local expectResultUntil = 0

if EggResult then
	track(EggResult.OnClientEvent:Connect(function(ok, text)
		if os.clock() <= expectResultUntil then
			print(("[Snipe] game said: ok=%s text=%s"):format(tostring(ok), tostring(text)))
		end
	end))
end

if EggAction then
	print("[Snipe] EggAction found - equip best pet and sell are ready")
else
	warn("[Snipe] EggAction remote missing - equip best pet and sell will not work")
end

-- Equips the best pets the player owns. The server chooses them.
local function equipBest()
	if not EggAction then
		return false, "EggAction remote missing"
	end
	local ok, err = pcall(function()
		EggAction:FireServer("EquipBest")
	end)
	if not ok then
		return false, "equip call failed: " .. tostring(err)
	end
	expectResultUntil = os.clock() + 5
	stats.lastEquip = os.date("%H:%M:%S")
	print("[Snipe] equip best pet sent")
	return true, "equip best pet sent"
end

-- Sells every animal the server will take.
local function sellNow()
	if not EggAction then
		return false, "EggAction remote missing"
	end
	local ok, err = pcall(function()
		EggAction:FireServer("SellAll")
	end)
	if not ok then
		return false, "sell call failed: " .. tostring(err)
	end
	expectResultUntil = os.clock() + 5
	stats.sells = stats.sells + 1
	print("[Snipe] sell all sent")
	return true, "SellAll sent"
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
-- training: auto 2x
---------------------------------------------------------------------------

-- The game's AfkStation script reads the boost tap cooldown from
-- PlayerGui.Private attribute "AfkTapAt" and the active boost from the player
-- attribute "AfkBoostUntil". We read the same two values, so we never send a
-- tap the server will throw away.

local function serverNow()
	if Clock and Clock.now then
		local ok, value = pcall(Clock.now)
		if ok and type(value) == "number" then
			return value
		end
	end
	return workspace:GetServerTimeNow()
end

local function privateHolder()
	local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
	return playerGui and playerGui:FindFirstChild("Private")
end

local function inTraining()
	return LocalPlayer:GetAttribute("AfkTraining") == true
end

-- Seconds of x2 boost left. 0 means no boost is running.
local function boostLeft()
	local untilAt = LocalPlayer:GetAttribute("AfkBoostUntil")
	if type(untilAt) ~= "number" then
		return 0
	end
	return math.max(0, untilAt - serverNow())
end

-- True when the game will accept a new tap.
local function tapReady()
	local holder = privateHolder()
	local at = holder and holder:GetAttribute("AfkTapAt")
	if type(at) ~= "number" then
		return true
	end
	return at <= serverNow()
end

local function trainingText()
	local where = inTraining() and "in training" or "not in training"
	local auto = cfg.autoBoost and "auto 2x ON" or "auto 2x off"
	return ("%s | %s | 2x left %.1fs | boosts sent %d | last %s"):format(
		where,
		auto,
		boostLeft(),
		stats.boosts,
		tostring(stats.lastBoost)
	)
end

-- Fires AfkBoost:FireServer(). The game's own tap button sends this empty call.
-- force = the button was pressed, so send it even if the cooldown says no.
local function boostNow(force)
	if not AfkBoost then
		return false, "AfkBoost remote missing"
	end
	if not inTraining() then
		return false, "not in training"
	end
	if not force and not tapReady() then
		return false, "waiting for the game tap cooldown"
	end
	local ok, err = pcall(function()
		AfkBoost:FireServer()
	end)
	if not ok then
		return false, "boost call failed: " .. tostring(err)
	end
	stats.boosts = stats.boosts + 1
	stats.lastBoost = os.date("%H:%M:%S")
	return true, "2x sent"
end

---------------------------------------------------------------------------
-- upgrades: training area, next gun, base
---------------------------------------------------------------------------

-- The game's own boards send these calls:
--   UpgradePopup -> AfkUpgrade:FireServer()      training dummy level
--   GunShopHud   -> GunShopBuy:FireServer(id)    own a gun
--   FarmBoard    -> FarmUpgrade:FireServer()     base (farm) level
-- Prices are read from the game's tables, so a price change is followed.
-- Money is the player attribute "Money"; the HUD reads the same value.

local function money()
	local value = LocalPlayer:GetAttribute("Money")
	if type(value) ~= "number" then
		return 0
	end
	return value
end

local function shortNum(value)
	if type(value) ~= "number" then
		return "?"
	end
	if value >= 1e15 then
		return ("%.2fQ"):format(value / 1e15)
	elseif value >= 1e12 then
		return ("%.2fT"):format(value / 1e12)
	elseif value >= 1e9 then
		return ("%.2fB"):format(value / 1e9)
	elseif value >= 1e6 then
		return ("%.2fM"):format(value / 1e6)
	elseif value >= 1e3 then
		return ("%.2fK"):format(value / 1e3)
	end
	return tostring(math.floor(value))
end

-- Base: level from the player attribute, cost from Farm.Prices.
local function baseNext()
	local level = LocalPlayer:GetAttribute("FarmLevel")
	if type(level) ~= "number" or not Farm or type(Farm.Prices) ~= "table" then
		return nil, nil
	end
	local cost = Farm.Prices[level + 1]
	if type(cost) ~= "number" then
		return nil, nil
	end
	return level + 1, cost
end

-- Training area: level from the player attribute, cost from AfkStation.Levels.
local function trainNext()
	local level = LocalPlayer:GetAttribute("AfkTargetLevel")
	if type(level) ~= "number" or not AfkStation or not AfkStation.after then
		return nil, nil
	end
	local ok, entry = pcall(AfkStation.after, level)
	if not ok or type(entry) ~= "table" or type(entry.Price) ~= "number" then
		return nil, nil
	end
	return entry.Name or tostring(level + 1), entry.Price
end

-- Next gun: the lowest Order that the player does not own yet.
local function gunNext()
	if not GunShop or type(GunShop.ById) ~= "table" then
		return nil
	end
	local owned = {}
	if GunShop.owned then
		local ok, set = pcall(GunShop.owned, LocalPlayer)
		if ok and type(set) == "table" then
			owned = set
		end
	end
	local best = nil
	for _, entry in pairs(GunShop.ById) do
		if type(entry) == "table" and entry.Id and not owned[entry.Id] then
			if not best or (entry.Order or 0) < (best.Order or 0) then
				best = entry
			end
		end
	end
	return best
end

local function gunPrice(entry)
	if not entry then
		return nil
	end
	if GunShop and GunShop.price then
		local ok, value = pcall(GunShop.price, LocalPlayer, entry)
		if ok and type(value) == "number" then
			return value
		end
	end
	return entry.Price
end

-- One print per level, not one per attempt.
local sentLevel = { base = nil, train = nil, gun = nil }

local function upgradeBase(force)
	if not FarmUpgrade then
		return false, "FarmUpgrade remote missing"
	end
	local level, cost = baseNext()
	if not level then
		return false, "base is at the top level"
	end
	if not force and money() < cost then
		return false, ("base needs %s, you have %s"):format(shortNum(cost), shortNum(money()))
	end
	local ok, err = pcall(function()
		FarmUpgrade:FireServer()
	end)
	if not ok then
		return false, "base upgrade call failed: " .. tostring(err)
	end
	stats.upgrades = stats.upgrades + 1
	if sentLevel.base ~= level then
		sentLevel.base = level
		print("[Snipe] base upgrade sent -> level " .. level)
	end
	return true, "base upgrade sent for level " .. level
end

-- The game's own popup only sends this while the player is in training, so
-- the auto loop keeps the same rule. The button sends it at any time.
local function upgradeTrain(force)
	if not AfkUpgrade then
		return false, "AfkUpgrade remote missing"
	end
	local name, cost = trainNext()
	if not name then
		return false, "training area is at the top level"
	end
	if not inTraining() then
		return false, "not in training - sit down first"
	end
	if not force and money() < cost then
		return false, ("training area needs %s, you have %s"):format(shortNum(cost), shortNum(money()))
	end
	local ok, err = pcall(function()
		AfkUpgrade:FireServer()
	end)
	if not ok then
		return false, "training upgrade call failed: " .. tostring(err)
	end
	stats.upgrades = stats.upgrades + 1
	if sentLevel.train ~= name then
		sentLevel.train = name
		print("[Snipe] training area upgrade sent -> " .. tostring(name))
	end
	return true, "training area upgrade sent for " .. tostring(name)
end

local function buyNextGun(force)
	if not GunShopBuy then
		return false, "GunShopBuy remote missing"
	end
	local entry = gunNext()
	if not entry then
		return false, "you own every gun"
	end
	local cost = gunPrice(entry) or 0
	if not force and money() < cost then
		return false, ("%s needs %s, you have %s"):format(tostring(entry.Name), shortNum(cost), shortNum(money()))
	end
	local ok, err = pcall(function()
		GunShopBuy:FireServer(entry.Id)
	end)
	if not ok then
		return false, "gun buy call failed: " .. tostring(err)
	end
	stats.upgrades = stats.upgrades + 1
	if sentLevel.gun ~= entry.Id then
		sentLevel.gun = entry.Id
		print(("[Snipe] gun buy sent: %s (id %s)"):format(tostring(entry.Name), tostring(entry.Id)))
	end
	return true, ("%s sent for %s"):format(tostring(entry.Name), shortNum(cost))
end

local function upgradesText()
	local baseLevel, baseCost = baseNext()
	local trainName, trainCost = trainNext()
	local entry = gunNext()
	local moneyNow = money()
	local parts = {
		"money " .. shortNum(moneyNow),
		"base " .. tostring(LocalPlayer:GetAttribute("FarmLevel") or "?"),
	}
	if baseLevel then
		parts[#parts + 1] = "next " .. shortNum(baseCost)
	else
		parts[#parts + 1] = "top level"
	end
	parts[#parts + 1] = "training " .. tostring(LocalPlayer:GetAttribute("AfkTargetLevel") or "?")
	if trainName then
		parts[#parts + 1] = "next " .. tostring(trainName) .. " " .. shortNum(trainCost)
	else
		parts[#parts + 1] = "top level"
	end
	if entry then
		parts[#parts + 1] = ("gun %s %s"):format(tostring(entry.Name), shortNum(gunPrice(entry)))
	else
		parts[#parts + 1] = "all guns owned"
	end
	parts[#parts + 1] = "sent " .. tostring(stats.upgrades)
	return table.concat(parts, " | ")
end

---------------------------------------------------------------------------
-- teardown (defined before the UI so the instance registers early: a
-- run that dies mid-build still gets cleaned up by the next run)
---------------------------------------------------------------------------

local Rayfield = nil

local function destroy()
	if unloaded then
		return
	end
	unloaded = true
	dead = true
	cfg.autoShoot = false
	cfg.autoEquip = false
	cfg.autoSell = false
	cfg.autoBoost = false
	cfg.autoTrain = false
	cfg.autoGun = false
	cfg.autoBase = false

	for _, connection in ipairs(conns) do
		pcall(function()
			connection:Disconnect()
		end)
	end
	table.clear(conns)

	if Rayfield then
		pcall(function()
			Rayfield:Destroy()
		end)
	end

	if shared.SnipeForAnimalsMain and shared.SnipeForAnimalsMain.destroy == destroy then
		shared.SnipeForAnimalsMain = nil
	end
	print("[Snipe] unloaded")
end

-- A previous run that died mid-build never registered itself, so its
-- window can still be on screen covering this one - which looks like
-- blank tabs no matter how fixed the new copy is. Destroy any leftover
-- Snipe window before creating a fresh one.
local function sweepStaleWindows()
	local roots = {}
	pcall(function()
		table.insert(roots, game:GetService("CoreGui"))
	end)
	pcall(function()
		table.insert(roots, LocalPlayer:WaitForChild("PlayerGui"))
	end)
	if type(gethui) == "function" then
		pcall(function()
			table.insert(roots, gethui())
		end)
	end
	for _, root in ipairs(roots) do
		if root then
			for _, gui in ipairs(root:GetChildren()) do
				if gui:IsA("ScreenGui") then
					local stale = false
					for _, descendant in ipairs(gui:GetDescendants()) do
						if descendant:IsA("TextLabel") and string.find(descendant.Text, "Snipe For Animals", 1, true) then
							stale = true
							break
						end
					end
					if stale then
						pcall(function()
							gui:Destroy()
						end)
					end
				end
			end
		end
	end
end

sweepStaleWindows()

---------------------------------------------------------------------------
-- Rayfield UI
---------------------------------------------------------------------------

Rayfield = loadstring(game:HttpGet("https://sirius.menu/rayfield"))()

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

-- Register now, before building tabs, so the next run can always clean
-- this window up even if construction fails partway.
shared.SnipeForAnimalsMain = { destroy = destroy }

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
local trainTab = Window:CreateTab("Training", 4483362458)
local upTab = Window:CreateTab("Upgrades", 4483362458)
local sessionTab = Window:CreateTab("Session", 4483362458)

-- On this executor some element creations throw "The current thread
-- cannot access 'Instance' (lacking capability Plugin)" - sections and
-- paragraphs first, which blanked every tab after Auto Shoot. Guard
-- every element creator so a failing element type degrades to a missing
-- decoration instead of a blank tab, and count the failures to report.
local elementFailures = 0
local firstElementError = nil
local function guardTab(tab)
	for _, method in ipairs({
		"CreateSection", "CreateDivider", "CreateLabel", "CreateParagraph",
		"CreateInput", "CreateButton", "CreateDropdown", "CreateSlider",
		"CreateToggle", "CreateKeybind", "CreateColorPicker",
	}) do
		local original = tab[method]
		if type(original) == "function" then
			tab[method] = function(self, ...)
				local ok, result = pcall(original, self, ...)
				if not ok then
					elementFailures = elementFailures + 1
					if not firstElementError then
						firstElementError = method .. ": " .. tostring(result)
					end
					return { Set = function() end, Refresh = function() end }
				end
				return result
			end
		end
	end
	return tab
end

guardTab(shootTab)
guardTab(watchTab)
guardTab(invTab)
guardTab(trainTab)
guardTab(upTab)
guardTab(sessionTab)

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

-- Each tab's content builds inside its own pcall: one tab failing must not
-- blank the rest or stop the loops, and the failure is reported on screen
-- (no console on mobile).
local trainStatus, upgradeStatus, statusParagraph
local buildErrors = {}
local function buildTab(name, build)
	local ok, err = pcall(build)
	if not ok then
		buildErrors[#buildErrors + 1] = name .. ": " .. tostring(err)
		warn("[Snipe] " .. name .. " tab failed to build: " .. tostring(err))
	end
end

buildTab("Auto Shoot", function()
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

textBox(shootTab, "Target rule", "Shoots only in the best biome that is in reach. Rarest = the last tier of that biome. Commons = the first tier. Falls back to the highest or lowest rank inside that biome.")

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
	Name = "Zoom handshake (init RANGE if unset)",
	CurrentValue = true,
	Flag = "ZoomHandshake",
	Callback = function(value)
		cfg.zoomHandshake = value
	end,
})

shootTab:CreateButton({
	Name = "Shoot once (test)",
	Callback = function()
		local okPick, target, reason = pcall(pickTarget)
		if not okPick then
			stats.lastReason = "pick error: " .. tostring(target)
			notify("No shot", stats.lastReason)
			return
		end
		if not target then
			stats.lastReason = tostring(reason)
			notify("No shot", tostring(reason))
			return
		end
		local refusedBefore = stats.refused
		local ok, err = shoot(target)
		if not ok then
			stats.lastReason = tostring(err)
		end
		notify("Shot", ok and (target.name .. " [" .. tostring(target.tier) .. "]") or tostring(err))
		if ok then
			-- The server's refusal arrives a beat later; surface it on screen.
			task.delay(0.8, function()
				if stats.refused > refusedBefore then
					notify("Refused", tostring(stats.lastReason))
				end
			end)
		end
	end,
})

shootStatus = textBox(shootTab, "Shoot status", statusText())
end)

buildTab("Rare Watch", function()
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

end)

-- Unload goes first in the tab. A long tab needs scrolling, so a button
-- at the bottom can sit out of sight. The top is always on screen.
buildTab("Session unload", function()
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
end)

buildTab("Inventory", function()
invTab:CreateSection("Pets")

textBox(invTab, "Auto Equip Best Pet", "Sends EggAction:FireServer(\"EquipBest\"). This is the same call the game's EQUIP BEST button in the Pets menu sends. Turn the toggle on and it repeats every 5 seconds.")

invTab:CreateToggle({
	Name = "Auto Equip Best Pet",
	CurrentValue = false,
	Flag = "AutoEquip",
	Callback = function(value)
		cfg.autoEquip = value
		lastEquip = 0
		if value then
			local ok, name = equipBest()
			notify("Auto Equip Best Pet", tostring(name))
		end
	end,
})

invTab:CreateButton({
	Name = "Equip best pet now",
	Callback = function()
		local ok, name = equipBest()
		notify("Equip best pet", tostring(name))
	end,
})

invTab:CreateSection("This build")

textBox(invTab, "Build " .. BUILD, CHANGES)

invTab:CreateSection("Sell")

if EggAction then
	textBox(invTab, "Sell remote", "EggAction:FireServer(\"SellAll\"). Sell now calls it once. Auto Sell calls it on the timer below.")
else
	textBox(invTab, "Sell remote", "EggAction remote is missing. Sell and equip will not work. Send me the List remotes output.")
end

invTab:CreateToggle({
	Name = "Auto Sell",
	CurrentValue = false,
	Flag = "AutoSell",
	Callback = function(value)
		cfg.autoSell = value
		if value and not EggAction then
			notify("Auto Sell", "EggAction remote missing - sell will not work")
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
end)

buildTab("Training", function()
trainTab:CreateSection("Auto 2x in training")

trainTab:CreateToggle({
	Name = "Auto 2x while in training",
	CurrentValue = false,
	Flag = "AutoBoost",
	Callback = function(value)
		cfg.autoBoost = value
		lastBoost = 0
		if value and not AfkBoost then
			notify("Auto 2x", "AfkBoost remote missing - boost will not work")
		elseif value then
			notify("Auto 2x", inTraining() and "on - boosting now" or "on - starts when you train")
		else
			notify("Auto 2x", "off")
		end
	end,
})

trainTab:CreateButton({
	Name = "Boost 2x now",
	Callback = function()
		local ok, result = boostNow(true)
		notify("2x boost", tostring(result))
	end,
})

trainStatus = textBox(trainTab, "Training status", trainingText())

textBox(trainTab, "How it works", "The game gives x2 training points for a short time when you tap the x2 button. This sends the same call while you sit in training, so the 2x stays on. It does nothing outside training.")
end)

buildTab("Upgrades", function()
upTab:CreateSection("Training area")

upTab:CreateToggle({
	Name = "Auto upgrade training area",
	CurrentValue = false,
	Flag = "AutoTrainUpgrade",
	Callback = function(value)
		cfg.autoTrain = value
		lastUpgrade = 0
		if value and not AfkUpgrade then
			notify("Training area", "AfkUpgrade remote missing - upgrade will not work")
		else
			notify("Training area", value and "auto upgrade on - only while in training" or "off")
		end
	end,
})

upTab:CreateButton({
	Name = "Upgrade training area now",
	Callback = function()
		local ok, result = upgradeTrain(true)
		notify("Training area", tostring(result))
	end,
})

upTab:CreateSection("Next gun")

upTab:CreateToggle({
	Name = "Auto buy next gun",
	CurrentValue = false,
	Flag = "AutoGun",
	Callback = function(value)
		cfg.autoGun = value
		lastUpgrade = 0
		if value and not GunShopBuy then
			notify("Next gun", "GunShopBuy remote missing - buying will not work")
		else
			notify("Next gun", value and "auto buy on" or "off")
		end
	end,
})

upTab:CreateButton({
	Name = "Buy next gun now",
	Callback = function()
		local ok, result = buyNextGun(true)
		notify("Next gun", tostring(result))
	end,
})

upTab:CreateSection("Base")

upTab:CreateToggle({
	Name = "Auto upgrade base",
	CurrentValue = false,
	Flag = "AutoBase",
	Callback = function(value)
		cfg.autoBase = value
		lastUpgrade = 0
		if value and not FarmUpgrade then
			notify("Base", "FarmUpgrade remote missing - upgrade will not work")
		else
			notify("Base", value and "auto upgrade on" or "off")
		end
	end,
})

upTab:CreateButton({
	Name = "Upgrade base now",
	Callback = function()
		local ok, result = upgradeBase(true)
		notify("Base", tostring(result))
	end,
})

upTab:CreateSlider({
	Name = "Try again every",
	Range = { 1, 15 },
	Increment = 1,
	Suffix = "s",
	CurrentValue = 3,
	Flag = "UpgradeDelay",
	Callback = function(value)
		cfg.upgradeDelay = value
	end,
})

upTab:CreateSection("Status")

upgradeStatus = textBox(upTab, "Upgrades", upgradesText())

textBox(upTab, "How it works", "The script reads the price from the game tables. It sends a buy only when your money covers the price. The training area upgrade works only while you sit in training, like the game's own popup.")
end)

buildTab("Session", function()
sessionTab:CreateSection("Session")

statusParagraph = textBox(sessionTab, "Status", statusText())
refreshStatus = function()
	if statusParagraph then
		pcall(function()
			statusParagraph:Set({ Title = "Status", Content = statusText() })
		end)
	end
	if shootStatus then
		pcall(function()
			shootStatus:Set({ Title = "Shoot status", Content = statusText() })
		end)
	end
	if trainStatus then
		pcall(function()
			trainStatus:Set({ Title = "Training status", Content = trainingText() })
		end)
	end
	if upgradeStatus then
		pcall(function()
			upgradeStatus:Set({ Title = "Upgrades", Content = upgradesText() })
		end)
	end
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
end)

if #buildErrors > 0 or elementFailures > 0 then
	local lines = {}
	for _, line in ipairs(buildErrors) do
		lines[#lines + 1] = line
	end
	if elementFailures > 0 then
		lines[#lines + 1] = ("%d UI elements failed (first: %s) - tabs built without them"):format(
			elementFailures,
			tostring(firstElementError)
		)
	end
	pcall(function()
		Rayfield:Notify({
			Title = "Some UI failed to build",
			Content = table.concat(lines, "\n"),
			Duration = 15,
			Image = 4483362458,
		})
	end)
end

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
		local okPick, target, reason = pcall(pickTarget)
		if not okPick then
			reason = "pick error: " .. tostring(target)
			target = nil
		end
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

	if cfg.autoEquip and now - lastEquip >= 5 then
		lastEquip = now
		pcall(equipBest)
	end

	if cfg.autoSell and now - lastSell >= cfg.sellDelay then
		lastSell = now
		pcall(sellNow)
	end

	-- Auto 2x: only inside training, and only when the game's tap gate is open.
	-- The check is cheap, so it runs twice a second.
	if cfg.autoBoost and now - lastBoost >= 0.5 then
		lastBoost = now
		if inTraining() and tapReady() and boostLeft() < 1 then
			local ok, err = boostNow(true)
			if ok then
				print("[Snipe] auto 2x sent (training)")
			else
				print("[Snipe] auto 2x failed: " .. tostring(err))
			end
		end
	end

	if (cfg.autoTrain or cfg.autoGun or cfg.autoBase) and now - lastUpgrade >= cfg.upgradeDelay then
		lastUpgrade = now
		if cfg.autoTrain and inTraining() then
			pcall(upgradeTrain)
		end
		if cfg.autoGun then
			pcall(buyNextGun)
		end
		if cfg.autoBase then
			pcall(upgradeBase)
		end
	end

	if now - lastStatus >= 1 then
		lastStatus = now
		refreshStatus()
	end
end))

print("[Snipe] build " .. BUILD .. " | " .. CHANGES)
print("[Snipe] loaded | herd " .. #herdModels() .. " | line " .. tostring(onLine()))
