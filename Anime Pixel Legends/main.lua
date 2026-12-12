--[[
	Anime Pixel Legends - hub (Rayfield UI)
	Game: Anime Pixel Legends (PlaceId 127888232241302, UniverseId 10774764208)

	Everything below is named the way the game names it, read out of the UPD3
	ReplicatedStorage dump, so these are paths rather than guesses:

	  ReplicatedStorage.Remotes.Battle      battle bus, OnClientEvent(key, payload)
	  ReplicatedStorage.Remotes.Special     Special:FireServer(unitId) -> that unit's ultimate
	  ReplicatedStorage.Remotes.Target      Target:FireServer(unitId | nil) -> focus
	  ReplicatedStorage.Remotes.Setting     Setting:FireServer("speed"|"auto"|"hold"|"opt", ...)
	  ReplicatedStorage.Remotes.Rush        Rush:InvokeServer("start", "bijuu") / ("continue") / ("quit") / ("leave")
	  ReplicatedStorage.Remotes.Data        Data.OnClientEvent(payload) -> player data (rushClearAt, rush, opts)
	  ReplicatedStorage.Shared.Defs         Chars, CharKeys, Rarities, Speeds, Awaken, ...
	  ReplicatedStorage.Shared.BossRush     one rush ("bijuu", 10 tailed beasts), Cooldown 3600
	  ReplicatedStorage.Client.Field        Field.views (unitId -> view), Field.focus
	  ReplicatedStorage.Client.Clock        Clock.set(n) -> Clock.k, clamped to Defs.Speeds
	  ReplicatedStorage.Client.Sync         Sync.Check / Sync.Skip, Sync.STALL = 1.5

	Battle bus keys the hub mirrors: state, wave, energy, cleared, defeat, attack,
	hit, die, heal, mend, evolve, summon, unsummon, stats, pet, loot, drop, target.

	What is not here, on purpose: currency, rolls, drops, gear, pets, damage. The
	dump is client-only (ReplicatedStorage), and the server owns all of that, so
	anything claiming to grant them from this side would be a lie.

	Tab 1  Combat  : auto ultimate + auto target with a lowest / boss / first pick
	Tab 2  Visuals : per-unit ESP tags
	Tab 3  Speed   : local Clock pacing, the Setting speed request, desync shield
	Tab 4  Debug   : battle bus log, focused-unit inspect, Field dump
	Tab 5  Session : anti-AFK (on by default), identifiers, module load state,
	         unload
	Tab 6  Boss Rush: hourly auto run - start "bijuu" 1-10, auto-continue each win,
	         bank the pile on clear (beast egg), wait out the 3600s rest, repeat.
	Tab 7  Farm     : pick one mode to farm - Infinite Floors, Boss Raid (boss +
	         difficulty), or Story boss stages only (the 5th stage of a
	         chapter: 1-5, 2-5, ...). The rush leaves any active story run /
	         raid before it starts.
	Tab 8  Food     : auto eat the selected dish whenever the server allows it
	         (4h or less left - each eat adds 1h, cap 5h). Never replaces a
	         different active meal.

	Usage:
	  loadstring(game:HttpGet("https://raw.githubusercontent.com/Rigu3l/Scrieopta/main/Anime%20Pixel%20Legends/main.lua"))()
--]]

local shared = getgenv and getgenv() or _G

if shared.APL then
	pcall(shared.APL.destroy)
	shared.APL = nil
end

local ok, Rayfield = pcall(function()
	return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or type(Rayfield) ~= "table" then
	warn("[apl] library load failed: " .. tostring(Rayfield))
	return
end
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local LP = Players.LocalPlayer
local RS = ReplicatedStorage
local Shared = RS:WaitForChild("Shared", 60)
local ClientFolder = RS:WaitForChild("Client", 60)
local PlayerGui = LP:WaitForChild("PlayerGui", 60)

local function req(folder, name)
	if not folder then
		return nil
	end
	local mod = folder:FindFirstChild(name)
	if not mod then
		return nil
	end
	local ok, result = pcall(require, mod)
	if not ok then
		warn("[OPS] require " .. name .. " failed: " .. tostring(result))
		return nil
	end
	return result
end

local Defs = req(Shared, "Defs")
local Field = req(ClientFolder, "Field")
local Clock = req(ClientFolder, "Clock")
local Sync = req(ClientFolder, "Sync")
local BossRush = req(Shared, "BossRush")
local Raid = req(Shared, "Raid")
local Story = req(Shared, "Story")
local Ramen = req(Shared, "Ramen")
-- BannerUI and FX are already required by Client.UI at boot, so these are the live tables.
local BannerUI = req(ClientFolder, "BannerUI")
local FX = req(ClientFolder, "FX")

-- Client.UI builds screens at require time, so it is only touched when a guard needs it.
local UIMod = nil
local function uiModule()
	if UIMod == nil then
		UIMod = req(ClientFolder, "UI") or false
	end
	return UIMod or nil
end

local OPS = {}

-- ---------------------------------------------------------------- config

local CFG = {
	autoUlt = true,
	ultGap = 0.2,
	autoTarget = true,
	targetMode = "lowest", -- "lowest" | "boss" | "first"
	targetGap = 0.5,
	    espFoes = true,
    espTeam = false,
    skipSummonAnim = false,
	paceOverride = false,
	paceValue = 3,
	serverSpeed = 0,
	syncShield = true,
	busLog = false,
	bossRush = false,
	autoFarm = false,
	farmMode = "infinite", -- "infinite" | "raid" | "story"
	raidBoss = "raid_gun",
	raidDiff = 1,
	storyStage = 5, -- a boss stage: the 5th stage of a chapter (1-5, 2-5, ...)
	storyDiff = 1,
	autoEat = false,
	eatFood = "dragonbun",
	antiAfk = true, -- on by default: reset the idle timer so AFK farming is not kicked
	menu = true,
}

local ULT_READY = 100 -- Special button gate in Client.UI before it fires

local rushParagraph = nil -- Boss Rush status paragraph, assigned in the UI section
local farmParagraph = nil -- Farm status paragraph, assigned in the UI section
local storyStageParagraph = nil -- Selected story stage line, assigned in the UI section
local foodParagraph = nil -- Food status paragraph, assigned in the UI section
local antiAfkParagraph = nil -- Anti-AFK status paragraph, assigned in the UI section

-- ---------------------------------------------------------------- remotes

local REMOTES = {}

local function Remote(name)
	local cached = REMOTES[name]
	if cached and cached.Parent then
		return cached
	end
	local folder = RS:FindFirstChild("Remotes")
	local found = folder and folder:FindFirstChild(name) or nil
	REMOTES[name] = found
	return found
end

task.spawn(function()
	while true do
		local folder = RS:FindFirstChild("Remotes")
		if folder then
			for _, instance in ipairs(folder:GetChildren()) do
				if instance:IsA("RemoteEvent") or instance:IsA("RemoteFunction") then
					REMOTES[instance.Name] = instance
				end
			end
		end
		task.wait(1)
	end
end)

-- ---------------------------------------------------------------- bus tap

-- Forward declarations: the boss-rush controller lives below attachBus, but
-- onBattle (above it) answers rushwin / rushend, so these are declared here
-- and assigned in the controller blocks - never re-declared with `local`.
local RUSH
local callRush
local refreshRushStatus
local FARM
local refreshFarmStatus
local leaveActiveMode

local BUS = {
	mode = "idle",
	wave = 0,
	best = 0,
	gems = 0,
	auto = nil,
	energy = {},    -- unitId -> energy (0..100), fed by the `energy` key
	events = 0,
	lastKey = nil,
	log = {},       -- ring buffer, newest first
	logCap = 40,
	seen = {},      -- key -> count
}

local function busLogAdd(key, payload)
	table.insert(BUS.log, 1, tostring(key) .. "  " .. (type(payload) == "table" and "table" or tostring(payload)))
	while #BUS.log > BUS.logCap do
		table.remove(BUS.log)
	end
	if OPS.refreshLog then
		OPS.refreshLog()
	end
end

local function modeFromState(payload)
	if type(payload) ~= "table" then
		return nil
	end
	if payload.raid then return "raid" end
	if payload.duel then return "duel" end
	if payload.gboss then return "guild boss" end
	if payload.arena then return "arena" end
	if payload.rush then return "boss rush" end
	if payload.erush then return "element rush" end
	if payload.story then return "story" end
	if payload.secret then return "secret" end
	return "idle"
end

local function onBattle(key, payload)
	BUS.events = BUS.events + 1
	BUS.lastKey = key
	BUS.seen[key] = (BUS.seen[key] or 0) + 1

	if key == "energy" and type(payload) == "table" and payload.id ~= nil then
		BUS.energy[payload.id] = tonumber(payload.en) or BUS.energy[payload.id]
	elseif key == "state" and type(payload) == "table" then
		BUS.mode = modeFromState(payload) or BUS.mode
		if tonumber(payload.wave) then BUS.wave = math.floor(tonumber(payload.wave)) end
		if tonumber(payload.w) then BUS.wave = math.floor(tonumber(payload.w)) end
		if tonumber(payload.gems) then BUS.gems = math.floor(tonumber(payload.gems)) end
		if payload.auto ~= nil then BUS.auto = payload.auto and true or false end
		if type(payload.rush) == "table" then
			local idx = tonumber(payload.rush.idx)
			if idx then RUSH.boss = math.floor(idx) end
			local gems = tonumber(payload.rush.gems)
			if gems then RUSH.gems = math.floor(gems) end
		end
	elseif key == "wave" and type(payload) == "table" then
		local at = tonumber(payload.at) or tonumber(payload.wave)
		if at then BUS.wave = math.floor(at) end
	elseif key == "cleared" or key == "defeat" then
		if type(payload) == "table" and tonumber(payload.run) then
			BUS.wave = 1
		end
		if key == "defeat" and (BUS.mode == "raid" or BUS.mode == "story") then
			-- The run failed; its raidend / storyend key follows with the
			-- result. Unlock re-entry now, let the end key do the counting.
			FARM.inRun = false
			FARM.nextTryAt = os.clock() + 5
			refreshFarmStatus()
		end
	elseif key == "raidend" and type(payload) == "table" then
		FARM.inRun = false
		FARM.ended = true
		if tostring(payload.result) == "win" then
			FARM.wins = FARM.wins + 1
		else
			FARM.losses = FARM.losses + 1
		end
		FARM.lastMsg = "raid ended: " .. tostring(payload.result or "?")
		FARM.nextTryAt = os.clock() + 1
		refreshFarmStatus()
	elseif key == "storyend" and type(payload) == "table" then
		FARM.inRun = false
		FARM.ended = true
		if payload.win then
			FARM.wins = FARM.wins + 1
		else
			FARM.losses = FARM.losses + 1
		end
		FARM.lastMsg = "story stage " .. tostring(tonumber(payload.stage) or "?")
			.. (payload.win and " cleared" or " failed")
		FARM.nextTryAt = os.clock() + 1
		refreshFarmStatus()
	elseif key == "rushwin" and type(payload) == "table" then
		-- A beast just fell; the server is holding the CONTINUE / QUIT choice
		-- (15 s, then it banks by default). Answer at once, no waiting.
		local idx = tonumber(payload.idx)
		if idx then RUSH.boss = math.floor(idx) end
		local gems = tonumber(payload.gems)
		if gems then RUSH.gems = math.floor(gems) end
		if CFG.bossRush then
			-- A beast fell, so a rush is definitely in progress.
			RUSH.phase = "running"
			RUSH.lastMsg = "beast " .. tostring(RUSH.boss) .. "/10 down, continuing"
			callRush("continue")
			refreshRushStatus()
		end
	elseif key == "rushend" and type(payload) == "table" then
		-- Run over: result "clear" | "quit" | "lose". A full clear carries the
		-- beast egg (payload.beastEgg). Dismiss the result screen right away.
		RUSH.phase = "cooldown"
		local result = tostring(payload.result or "?")
		if result == "clear" then
			RUSH.clears = RUSH.clears + 1
			-- The 1-hour rest starts now; the loop times the next run off
			-- this instead of the server's rushClearAt, so a stale Data
			-- payload cannot stall the repeat.
			RUSH.clearedAt = os.time()
			local eggs = tonumber(payload.beastEgg)
			RUSH.eggs = RUSH.eggs + (eggs and eggs > 0 and math.floor(eggs) or 1)
			RUSH.lastMsg = "RUSH CLEARED 10/10 - beast egg banked"
			RUSH.nextTryAt = os.clock() + 5
		elseif result == "lose" then
			RUSH.losses = RUSH.losses + 1
			RUSH.lastMsg = "run lost at beast " .. tostring(RUSH.boss) .. "/10 - retrying in 60s"
			RUSH.nextTryAt = os.clock() + 60
		else
			RUSH.lastMsg = "run ended (" .. result .. ") - banked"
			RUSH.nextTryAt = os.clock() + 5
		end
		if CFG.bossRush then
			task.spawn(function()
				task.wait(1.5)
				callRush("leave")
			end)
			refreshRushStatus()
		end
	end

	if CFG.busLog then
		busLogAdd(key, payload)
	end
end

local busConn
local function attachBus()
	if busConn then
		return
	end
	local remote = Remote("Battle")
	if not remote then
		return
	end
	busConn = remote.OnClientEvent:Connect(function(key, payload)
		local ok, err = pcall(onBattle, key, payload)
		if not ok then
			warn("[OPS] bus handler: " .. tostring(err))
		end
	end)
end

-- ---------------------------------------------------------------- boss rush (hourly beast egg)
--
-- Protocol, read out of the UPD3 dump (Shared/BossRush + Client/BossRushUI):
--   * One rush, id "bijuu": 10 tailed beasts, levels 72..92. Entry is
--     Rush:InvokeServer("start", "bijuu") -> {ok = true} or {ok = false, msg}.
--   * After each win the server sends bus key "rushwin" {idx, of, gems,
--     nextKey, nextLevel, rec, lose, timeout}: "continue" fights the next
--     beast, "quit" banks the pile. No answer in 15 s banks by default.
--   * At the end the server sends bus key "rushend" {rush, result, reached,
--     of, gems, gear, beastEgg, firstClear, newBest, crest, ore, scrolls}:
--     result "clear" (10/10) grants the beast egg; "leave" dismisses the
--     result screen (it auto-closes after 30 s otherwise).
--   * Cooldown is server-side: BossRush.Cooldown = 3600 s from
--     player data rushClearAt. RestLeft(clearAt, ServerNow()) is 0 when the
--     beasts are ready again. The egg waits in PETS after a clear.
--   * The fight itself is the hub's existing auto ult / auto target, which
--     the loop keeps switched on while a rush is active.

local RUSH_ID = "bijuu"
local RUSH_BOSSES = 10

local PLAYER_DATA = nil
local dataConn = nil

RUSH = {
	phase = "idle", -- idle | running | cooldown
	boss = 0, -- beast currently being fought (1..10), from state/rushwin
	of = RUSH_BOSSES,
	gems = 0, -- current pile, from state/rushwin
	runs = 0,
	clears = 0,
	losses = 0,
	eggs = 0, -- beast eggs banked this session
	lastMsg = "auto rush is off",
	nextTryAt = 0,
	clearedAt = nil, -- os.time() of the last observed 10/10 clear, this session
}

local function attachData()
	if dataConn then
		return
	end
	local remote = Remote("Data")
	if not remote then
		return
	end
	dataConn = remote.OnClientEvent:Connect(function(payload)
		if type(payload) ~= "table" then
			return
		end
		PLAYER_DATA = payload
		if Defs and Defs.SetServerTime and tonumber(payload.now) then
			pcall(Defs.SetServerTime, tonumber(payload.now))
		end
	end)
end

local function rushClock(seconds)
	local left = math.max(0, math.ceil(seconds or 0))
	local h = left // 3600
	local m = left % 3600 // 60
	local s = left % 60
	if h > 0 then
		return string.format("%d:%02d:%02d", h, m, s)
	end
	return string.format("%d:%02d", m, s)
end

-- Seconds until the beasts are ready again; nil while the player data (or
-- the BossRush module / server clock) has not arrived yet.
local function rushRestLeft()
	if not BossRush or not BossRush.RestLeft then
		return nil
	end
	if not PLAYER_DATA or tonumber(PLAYER_DATA.rushClearAt) == nil then
		return nil
	end
	if not Defs or not Defs.ServerNow then
		return nil
	end
	local now = Defs.ServerNow()
	if not tonumber(now) then
		return nil
	end
	return BossRush.RestLeft(tonumber(PLAYER_DATA.rushClearAt), tonumber(now))
end

-- One Rush remote call, mirroring the game's own `call` wrapper: the server
-- answers {ok = true} or {ok = false, msg = "..."}; a refused call is a
-- message, not an error.
callRush = function(action, arg)
	local remote = Remote("Rush")
	if not remote then
		RUSH.lastMsg = "Rush remote missing"
		return nil
	end
	local ok, result = pcall(function()
		return remote:InvokeServer(action, arg)
	end)
	if not ok then
		RUSH.lastMsg = "Rush:" .. action .. " failed: " .. tostring(result)
		return nil
	end
	if type(result) == "table" and not result.ok and result.msg then
		RUSH.lastMsg = tostring(result.msg)
		return result
	end
	return result
end

-- Seconds until the beasts are ready again, from the clear this session if
-- one was observed, else from the server's rushClearAt. The local clear
-- time is the reliable one: it does not depend on the Data remote sending
-- an updated rushClearAt after the clear, which is what left the old code
-- waiting forever (it kept reading a stale rest and never retried).
local function rushRestSeconds()
	if RUSH.clearedAt and RUSH.clearedAt > 0 then
		return math.max(0, RUSH.clearedAt + 3600 - os.time())
	end
	return rushRestLeft()
end

-- Is a rush start allowed right now? A clear observed this session sets a
-- local 1-hour timer from the real clear time. Otherwise the server's rest
-- decides, and with no server data at all the start is attempted and the
-- server refuses (with its message) if the beasts are still resting.
local function rushReady()
	if RUSH.clearedAt and RUSH.clearedAt > 0 then
		return os.time() >= RUSH.clearedAt + 3600
	end
	local rest = rushRestLeft()
	return rest == nil or rest <= 0
end

refreshRushStatus = function()
	if not rushParagraph then
		return
	end
	local rest = rushRestSeconds()
	local best = 0
	if PLAYER_DATA and type(PLAYER_DATA.rush) == "table" then
		best = tonumber(PLAYER_DATA.rush[RUSH_ID]) or 0
	end
	local lines = {
		"auto rush: " .. (CFG.bossRush and "ON" or "OFF"),
		"state: " .. RUSH.phase
			.. (RUSH.phase == "running" and ("  -  beast " .. tostring(RUSH.boss) .. "/" .. tostring(RUSH.of)) or "")
			.. (RUSH.phase == "cooldown" and rest ~= nil and ("  -  beasts rest for " .. rushClock(rest)) or ""),
		"pile: " .. tostring(RUSH.gems) .. " gems    best run: " .. tostring(best) .. "/10",
		"this session: " .. tostring(RUSH.runs) .. " runs, " .. tostring(RUSH.clears) .. " clears, "
			.. tostring(RUSH.losses) .. " losses, " .. tostring(RUSH.eggs) .. " beast egg(s)",
		"last: " .. tostring(RUSH.lastMsg),
	}
	rushParagraph:Set({
		Title = "Boss Rush status",
		Content = table.concat(lines, "\n"),
	})
end

local function rushTryStart()
	if BUS.mode == "boss rush" then
		RUSH.phase = "running"
		return true
	end
	if not rushReady() then
		local rest = rushRestSeconds()
		RUSH.phase = "cooldown"
		if rest ~= nil then
			RUSH.lastMsg = "beasts resting, back in " .. rushClock(rest)
		else
			RUSH.lastMsg = "beasts resting - waiting for player data"
		end
		-- Check again in a minute, not every second.
		RUSH.nextTryAt = os.clock() + 60
		refreshRushStatus()
		return false
	end
	-- A rush cannot start while a story run or a raid is active: leave the
	-- farm first, wait for the mode to clear, then start the rush.
	if BUS.mode == "story" or BUS.mode == "raid" then
		RUSH.lastMsg = "leaving " .. BUS.mode .. " before the rush"
		refreshRushStatus()
		leaveActiveMode()
	end
	RUSH.nextTryAt = os.clock() + 30
	local result = callRush("start", RUSH_ID)
	if result and result.ok then
		RUSH.runs = RUSH.runs + 1
		RUSH.phase = "running"
		RUSH.boss = 1
		RUSH.gems = 0
		CFG.autoUlt = true
		CFG.autoTarget = true
		RUSH.lastMsg = "rush started - beast 1/10"
	elseif result then
		RUSH.phase = "cooldown"
		RUSH.lastMsg = "start refused: " .. tostring(RUSH.lastMsg)
		RUSH.nextTryAt = os.clock() + 60
	end
	refreshRushStatus()
	return RUSH.phase == "running"
end

local rushThread = nil

local function startRushLoop()
	if rushThread then
		return
	end
	rushThread = task.spawn(function()
		while true do
			if CFG.bossRush then
				if BUS.mode == "boss rush" then
					-- In a rush: combat on. Only promote idle to running:
					-- an end event sets cooldown, and the mode flag lags
					-- the end by a tick, so promoting cooldown back to
					-- running would resurrect a finished run.
					if RUSH.phase == "idle" then
						RUSH.phase = "running"
					end
					CFG.autoUlt = true
					CFG.autoTarget = true
					if RUSH.phase == "running" then
						RUSH.lastMsg = "in a rush - beast " .. tostring(RUSH.boss) .. "/10"
					end
				elseif RUSH.phase == "running" then
					-- Run ended without a rushend (rejoin, leave): fall back to cooldown.
					RUSH.phase = "cooldown"
				else
					RUSH.phase = rushReady() and "idle" or "cooldown"
					if os.clock() >= RUSH.nextTryAt then
						rushTryStart()
					end
				end
			end
			-- Refresh every tick whether the toggle is on or off, so the
			-- status always shows the real state instead of a stale "off".
			refreshRushStatus()
			task.wait(1)
		end
	end)
end

-- ---------------------------------------------------------------- farm picker (infinite / raid / story)
--
-- Protocol, read out of the UPD3 dump (Shared/Raid, Shared/Story,
-- Client/RaidUI, Client/StoryUI):
--   * Infinite Floors is the default mode: endless waves, no entry remote.
--     You are in it whenever no other mode flag is set (BUS.mode "idle").
--   * Boss Raid: Raid:InvokeServer("create", diffIndex, bossKey) builds a
--     solo lobby, then Raid:InvokeServer("start") begins the fight. The
--     live boss list rotates (Raid.List, refreshed by the module itself):
--     currently Gun Devil, Siege Golem, Twin Devils. Diffs are NORMAL (1),
--     NIGHTMARE (2), ABYSS (3). "leave" quits. The run ends on bus key
--     "raidend" {result = "win" | ..., boss, diff, time}.
--   * Story: Story:InvokeServer("start", stageN, diffIndex) with diff
--     NORMAL (1) / HARD (2); stages are Story.Stages (code "chapter-index",
--     name, level). Only the 5th stage of a chapter is farmed (the boss
--     stage: 1-5, 2-5, ...); storyBossStage snaps any value to one.
--     "leave" quits. The run ends on bus key "storyend"
--     {stage, diff, win, ko, wave, gems, frags}. The loop repeats the same
--     boss stage after each clear.
--   * Leaving a mode is what frees the slot: a rush (or another mode) can
--     only start once the active story run / raid is left.

FARM = {
	mode = "infinite",
	inRun = false,
	ended = false, -- an end key (raidend / storyend) fired; the result
		-- screen is still up and the mode flag has not cleared yet
	runs = 0,
	wins = 0,
	losses = 0,
	lastMsg = "off",
	nextTryAt = 0,
}

-- One Story / Raid remote call, same shape as callRush: the server answers
-- {ok = true} or {ok = false, msg = "..."}; a refusal is a message.
local function callModeRemote(remoteName, action, a, b)
	local remote = Remote(remoteName)
	if not remote then
		FARM.lastMsg = remoteName .. " remote missing"
		return nil
	end
	local ok, result = pcall(function()
		return remote:InvokeServer(action, a, b)
	end)
	if not ok then
		FARM.lastMsg = remoteName .. ":" .. action .. " failed: " .. tostring(result)
		return nil
	end
	if type(result) == "table" and not result.ok and result.msg then
		FARM.lastMsg = tostring(result.msg)
		return result
	end
	return result
end

local function callStory(action, a, b)
	return callModeRemote("Story", action, a, b)
end

local function callRaid(action, a, b)
	return callModeRemote("Raid", action, a, b)
end

-- Leave whatever server-side run is active (story / raid) and wait for the
-- mode flag to clear. Infinite has nothing to leave. Returns true when no
-- story / raid run is active anymore.
leaveActiveMode = function()
	local left = nil
	if BUS.mode == "story" then
		left = callStory("leave")
	elseif BUS.mode == "raid" then
		left = callRaid("leave")
	else
		return true
	end
	for _ = 1, 20 do
		if BUS.mode ~= "story" and BUS.mode ~= "raid" then
			return true
		end
		task.wait(0.25)
	end
	if left and left.ok then
		-- The leave went through but the server did not re-broadcast a
		-- state update, so the local mode flag is stale: the loop would
		-- keep thinking a finished run is still going and never re-enter
		-- (this is what stalled story farming after the first clear).
		-- Force it clear; the next real state update corrects the flag
		-- if a run is actually active.
		BUS.mode = "idle"
		return true
	end
	return BUS.mode ~= "story" and BUS.mode ~= "raid"
end

local function farmModeName(key)
	if key == "raid" then return "Boss Raid" end
	if key == "story" then return "Story" end
	return "Infinite Floors"
end

local function farmModeKey(name)
	if type(name) == "string" then
		local lower = string.lower(name)
		if string.find(lower, "raid", 1, true) then return "raid" end
		if string.find(lower, "story", 1, true) then return "story" end
	end
	return "infinite"
end

-- Raid boss list, live from the game's own rotation (Raid.List refreshes
-- itself; currently Gun Devil / Siege Golem / Twin Devils).
local function raidBossList()
	if Raid and type(Raid.List) == "table" and #Raid.List > 0 then
		return Raid.List
	end
	return { "raid_gun", "rb_golem", "rb_twin" }
end

local function raidBossName(key)
	if Raid and type(Raid.Bosses) == "table" then
		local boss = Raid.Bosses[key]
		if boss and boss.name then return tostring(boss.name) end
	end
	return tostring(key)
end

local function raidBossOptions()
	local options = {}
	for _, key in ipairs(raidBossList()) do
		table.insert(options, raidBossName(key))
	end
	return options
end

local function raidBossKey(displayName)
	for _, key in ipairs(raidBossList()) do
		if raidBossName(key) == displayName then
			return key
		end
	end
	return raidBossList()[1]
end

local function raidDiffOptions()
	local options = {}
	if Raid and type(Raid.Diffs) == "table" then
		for _, diff in ipairs(Raid.Diffs) do
			if diff and diff.name then
				table.insert(options, tostring(diff.name))
			end
		end
	end
	if #options == 0 then
		options = { "NORMAL", "NIGHTMARE", "ABYSS" }
	end
	return options
end

local function storyDiffOptions()
	local options = {}
	if Story and type(Story.Diffs) == "table" then
		for _, diff in ipairs(Story.Diffs) do
			if diff and diff.name then
				table.insert(options, tostring(diff.name))
			end
		end
	end
	if #options == 0 then
		options = { "NORMAL", "HARD" }
	end
	return options
end

local function storyMaxStage()
	if Story and tonumber(Story.Count) then
		return math.floor(tonumber(Story.Count))
	end
	return 65
end

-- Story farming is boss stages only: the 5th stage of each chapter
-- (1-5, 2-5, ... 13-5). Snap any stage number down to the nearest boss
-- stage, never below 5, never above the last boss stage.
local function storyBossStage(n)
	local maxBoss = math.floor(storyMaxStage() / 5) * 5
	if maxBoss < 5 then
		maxBoss = 5
	end
	local snapped = math.floor((tonumber(n) or 5) / 5) * 5
	return math.clamp(snapped, 5, maxBoss)
end

local function storyStageText(n)
	if Story and Story.Stage then
		local stage = Story.Stage(n)
		if stage then
			return "STAGE " .. tostring(stage.code or n) .. "  " .. tostring(stage.name or "")
				.. "  (Lv " .. tostring(stage.level or "?") .. ")"
		end
	end
	return "Stage " .. tostring(n)
end

local function refreshStoryStageText()
	if not storyStageParagraph then
		return
	end
	storyStageParagraph:Set({
		Title = "Stage",
		Content = storyStageText(CFG.storyStage)
			.. "\nDifficulty: " .. (storyDiffOptions()[CFG.storyDiff] or "NORMAL"),
	})
end

refreshFarmStatus = function()
	if not farmParagraph then
		return
	end
	local lines = {
		"farming: " .. farmModeName(CFG.farmMode)
			.. (CFG.farmMode == "raid" and ("  -  " .. raidBossName(CFG.raidBoss)
				.. " (" .. (raidDiffOptions()[CFG.raidDiff] or "?") .. ")") or "")
			.. (CFG.farmMode == "story" and ("  -  " .. storyStageText(CFG.storyStage)) or "")
			.. (FARM.inRun and "  -  IN RUN" or ""),
		"this session: " .. tostring(FARM.runs) .. " runs, " .. tostring(FARM.wins) .. " wins, "
			.. tostring(FARM.losses) .. " losses",
		"last: " .. tostring(FARM.lastMsg),
		(CFG.autoFarm and "" or "auto farm is off - combat toggles still work on their own"),
	}
	farmParagraph:Set({
		Title = "Farm status",
		Content = table.concat(lines, "\n"),
	})
end

local function farmTryEnter()
	if not CFG.autoFarm then
		return false
	end
	if BUS.mode == "boss rush" or RUSH.phase == "running" then
		return false -- boss rush owns the slot
	end
	if os.clock() < FARM.nextTryAt then
		return false
	end
	if CFG.farmMode == "raid" then
		if BUS.mode == "raid" then
			FARM.inRun = true
			CFG.autoUlt = true
			CFG.autoTarget = true
			return true
		end
		if BUS.mode == "story" then
			leaveActiveMode()
		end
		FARM.nextTryAt = os.clock() + 10
		local boss = CFG.raidBoss
		if Raid and Raid.Boss then
			boss = Raid.Boss(boss) or boss
		end
		local created = callRaid("create", CFG.raidDiff, boss)
		if created and created.ok then
			local started = callRaid("start")
			if started and started.ok then
				FARM.runs = FARM.runs + 1
				FARM.inRun = true
				FARM.ended = false
				FARM.lastMsg = "raid started: " .. raidBossName(boss)
				CFG.autoUlt = true
				CFG.autoTarget = true
				refreshFarmStatus()
				return true
			end
			FARM.lastMsg = "raid start refused"
			callRaid("leave")
			FARM.nextTryAt = os.clock() + 30
		else
			FARM.nextTryAt = os.clock() + 60
		end
	elseif CFG.farmMode == "story" then
		if BUS.mode == "story" then
			FARM.inRun = true
			CFG.autoUlt = true
			CFG.autoTarget = true
			return true
		end
		if BUS.mode == "raid" then
			leaveActiveMode()
		end
		FARM.nextTryAt = os.clock() + 10
		local stage = storyBossStage(CFG.storyStage)
		local started = callStory("start", stage, CFG.storyDiff)
		if started and started.ok then
			FARM.runs = FARM.runs + 1
			FARM.inRun = true
			FARM.ended = false
			FARM.lastMsg = "story started: " .. storyStageText(stage)
			CFG.autoUlt = true
			CFG.autoTarget = true
			refreshFarmStatus()
			return true
		end
		FARM.nextTryAt = os.clock() + 60
	else -- infinite floors: the default mode, no entry call; just be there
		if BUS.mode == "story" or BUS.mode == "raid" then
			leaveActiveMode()
		end
		FARM.inRun = (BUS.mode == "idle")
		CFG.autoUlt = true
		CFG.autoTarget = true
		FARM.lastMsg = "farming infinite floors (wave " .. tostring(BUS.wave) .. ")"
		refreshFarmStatus()
		return true
	end
	refreshFarmStatus()
	return false
end

local farmThread = nil

local function startFarmLoop()
	if farmThread then
		return
	end
	farmThread = task.spawn(function()
		while true do
			if CFG.autoFarm then
				if BUS.mode == "boss rush" or RUSH.phase == "running" then
					-- Boss rush owns the slot; farm waits it out.
					FARM.lastMsg = "boss rush running - farm paused"
				elseif BUS.mode == "raid" or BUS.mode == "story" then
					if FARM.ended then
						-- The run is over but the result screen is still up
						-- (the game hides it on its own only after
						-- Raid.ResultTimeout = 40 s). Leave at once, the same
						-- call the game's own LEAVE button makes, so the mode
						-- clears and the next run can start right away.
						FARM.ended = false
						leaveActiveMode()
					else
						-- Already in a run (manual or ours): fight it, do not re-enter.
						FARM.inRun = true
						CFG.autoUlt = true
						CFG.autoTarget = true
					end
				elseif CFG.bossRush and rushReady() then
					-- A rush is due: hold the slot open for it instead of
					-- starting a fresh farm run it would have to leave.
					FARM.lastMsg = "holding slot - boss rush is due"
				else
					farmTryEnter()
				end
				refreshFarmStatus()
			end
			task.wait(1)
		end
	end)
end

-- ---------------------------------------------------------------- auto eat food
--
-- Protocol, read out of the UPD3 dump (Shared/Ramen, Client/RamenUI):
--   * Dishes are Ramen.Meals (10): onigiri, dango, taiyaki, ramen, meatbone,
--     sushi, firecurry, shavedice, dragonbun, parfait. Each has buff stats
--     and an ingredient cost; cooking is a separate UI flow, this only eats
--     dishes the player already owns (data().foods[mealId]).
--   * Active meal is data().meal = {k = mealId, untilT = expiry}; the
--     helper Ramen.Meal(data) returns (mealDef, secondsLeft).
--   * Eat is Ramen:InvokeServer("eat", mealId, isSameMeal) -> {ok = true,
--     left = <seconds left>, stacked = <bool>} or {ok = false, msg} or
--     {need = "replace"} when a DIFFERENT meal is active (replacing it
--     LOSES its remaining time, the game's UI asks first - this loop never
--     confirms a replace, it waits for the active meal to run out).
--   * Each eat adds Ramen.Duration = 3600 s (1h); the total caps at
--     Ramen.MaxTime = 18000 s (5h). So the server refuses once the time
--     left is above 18000 - 3600 = 14400 s (4h): eat only when the time
--     left is at or under 4h, which tops the buff back up toward 5h.

local FOOD = {
	eats = 0,
	lastMsg = "off",
	nextTryAt = 0,
}

local function foodDuration()
	return (Ramen and tonumber(Ramen.Duration)) or 3600
end

local function foodMaxTime()
	return (Ramen and tonumber(Ramen.MaxTime)) or 18000
end

local function foodEatWindow()
	return foodMaxTime() - foodDuration() -- 14400 s (4h): eat at or under this
end

local function foodName(mealId)
	if Ramen and Ramen.MealById then
		local meal = Ramen.MealById[mealId]
		if meal and meal.name then
			return tostring(meal.name)
		end
	end
	return tostring(mealId)
end

local function foodOwned(mealId)
	if Ramen and PLAYER_DATA then
		return Ramen.Food(PLAYER_DATA, mealId)
	end
	return 0
end

local function activeMeal()
	if Ramen and PLAYER_DATA then
		local ok, meal, left = pcall(function()
			return Ramen.Meal(PLAYER_DATA)
		end)
		if ok then
			return meal, tonumber(left) or 0
		end
	end
	return nil, 0
end

local refreshFoodStatus -- forward declaration: foodCycle (below) calls it,
-- but its body is defined after callRamen

local function foodBuffText(mealId)
	if Ramen and Ramen.MealById then
		local meal = Ramen.MealById[mealId]
		if meal and meal.text then
			return tostring(meal.text)
		end
	end
	return ""
end

local function foodIds()
	local ids = {}
	if Ramen and type(Ramen.Meals) == "table" then
		for _, meal in ipairs(Ramen.Meals) do
			if meal and meal.id then
				table.insert(ids, meal.id)
			end
		end
	end
	if #ids == 0 then
		ids = { "dragonbun" }
	end
	return ids
end

-- Step the selected food forward / back through the dish list. The food
-- picker used to be a Rayfield dropdown, but with 10 long options the
-- list is taller than Rayfield's fixed 180 px dropdown, so on mobile the
-- open list traps input and the whole UI stops responding. Plain buttons
-- cannot trap input, so picking is a step button now.
local function foodCycle(dir)
	local ids = foodIds()
	local at = 1
	for i, id in ipairs(ids) do
		if id == CFG.eatFood then
			at = i
			break
		end
	end
	at = ((at - 1 + dir) % #ids) + 1
	CFG.eatFood = ids[at]
	FOOD.nextTryAt = 0
	FOOD.lastMsg = "food: " .. foodName(CFG.eatFood)
	refreshFoodStatus()
end

local function callRamen(action, a, b)
	local remote = Remote("Ramen")
	if not remote then
		FOOD.lastMsg = "Ramen remote missing"
		return nil
	end
	local ok, result = pcall(function()
		return remote:InvokeServer(action, a, b)
	end)
	if not ok then
		FOOD.lastMsg = "Ramen:" .. action .. " failed: " .. tostring(result)
		return nil
	end
	if type(result) == "table" and not result.ok and result.msg then
		FOOD.lastMsg = tostring(result.msg)
		return result
	end
	return result
end

refreshFoodStatus = function()
	if not foodParagraph then
		return
	end
	local meal, left = activeMeal()
	local buff = foodBuffText(CFG.eatFood)
	local lines = {
		"eating: " .. foodName(CFG.eatFood) .. " (x" .. tostring(foodOwned(CFG.eatFood)) .. " owned)"
			.. (buff ~= "" and ("  -  " .. buff) or "")
			.. (meal and ("   -   now: " .. tostring(meal.name) .. " " .. rushClock(left) .. " left") or "   -   no meal active"),
		"this session: " .. tostring(FOOD.eats) .. " eaten",
		"last: " .. tostring(FOOD.lastMsg),
		(CFG.autoEat and "" or "auto eat is off"),
	}
	foodParagraph:Set({
		Title = "Food status",
		Content = table.concat(lines, "\n"),
	})
end

local function foodTryEat()
	if not CFG.autoEat then
		return false
	end
	if os.clock() < FOOD.nextTryAt then
		return false
	end
	local mealId = CFG.eatFood
	if foodOwned(mealId) < 1 then
		FOOD.lastMsg = "you have no " .. foodName(mealId) .. " - cook one first"
		FOOD.nextTryAt = os.clock() + 30
		refreshFoodStatus()
		return false
	end
	local active, left = activeMeal()
	if active and active.id ~= mealId then
		-- A different meal is active: eating would replace it and LOSE its
		-- remaining time, so wait for it to run out instead.
		FOOD.lastMsg = tostring(active.name) .. " is active (" .. rushClock(left)
			.. " left) - waiting for it to end"
		FOOD.nextTryAt = os.clock() + math.max(30, left)
		refreshFoodStatus()
		return false
	end
	if active and left > foodEatWindow() then
		-- Above 4h left: the server refuses, since one more hour would pass
		-- the 5h cap. Wait until it decays to 4h, then top it up.
		FOOD.lastMsg = tostring(active.name) .. " has " .. rushClock(left)
			.. " left - above 4h, waiting"
		FOOD.nextTryAt = os.clock() + (left - foodEatWindow())
		refreshFoodStatus()
		return false
	end
	-- Mirror the game's own first eat call: same-meal flag false, the
	-- server answers {need = "replace"} for a different active meal.
	local result = callRamen("eat", mealId, false)
	if result and result.ok then
		FOOD.eats = FOOD.eats + 1
		FOOD.lastMsg = "ate " .. foodName(mealId) .. " - "
			.. rushClock(tonumber(result.left) or foodDuration()) .. " in all"
		FOOD.nextTryAt = os.clock() + 30
	elseif result and result.need == "replace" then
		-- Server wants a replace confirm: never confirm it, wait it out.
		FOOD.lastMsg = "a different meal is active - waiting for it to end"
		FOOD.nextTryAt = os.clock() + 60
	else
		-- Refused (or the call failed): back off, the message is the reason.
		FOOD.nextTryAt = os.clock() + 60
	end
	refreshFoodStatus()
	return result and result.ok == true
end

local foodThread = nil

local function startFoodLoop()
	if foodThread then
		return
	end
	foodThread = task.spawn(function()
		while true do
			if CFG.autoEat then
				foodTryEat()
				refreshFoodStatus()
			end
			task.wait(5)
		end
	end)
end

-- ---------------------------------------------------------------- anti afk
--
-- Roblox kicks a player after about 20 minutes without input. The idle
-- timer is reset by a simulated input: the standard poke is VirtualUser
-- (CaptureController + a click), fired from LocalPlayer.Idled, which the
-- engine raises while the player is idle. A periodic backup covers the
-- case where Idled never fires on this executor: if no real input has
-- been seen for 4 minutes, poke anyway. On by default so a farming
-- session can be left alone; the Session tab has the toggle.

local ANTI_AFK = {
	resets = 0,
	lastResetAt = nil, -- os.time() of the last idle-timer reset
	lastInputAt = os.clock(), -- last real input (or poke), for the backup
}

local antiAfkIdleConn = nil
local antiAfkInputConn = nil
local antiAfkThread = nil
local refreshAntiAfkStatus

local function antiAfkPoke()
	local ok = pcall(function()
		local vu = game:GetService("VirtualUser")
		vu:CaptureController()
		vu:ClickButton2(Vector2.new())
	end)
	if not ok then
		ok = pcall(function()
			local vim = game:GetService("VirtualInputManager")
			vim:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
			vim:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
		end)
	end
	if ok then
		ANTI_AFK.resets = ANTI_AFK.resets + 1
		ANTI_AFK.lastResetAt = os.time()
		ANTI_AFK.lastInputAt = os.clock()
		if refreshAntiAfkStatus then
			refreshAntiAfkStatus()
		end
	end
	return ok
end

refreshAntiAfkStatus = function()
	if not antiAfkParagraph then
		return
	end
	local last = "none yet"
	if ANTI_AFK.lastResetAt then
		last = os.date("%H:%M:%S", ANTI_AFK.lastResetAt)
	end
	antiAfkParagraph:Set({
		Title = "Anti-AFK status",
		Content = "anti-afk: " .. (CFG.antiAfk and "ON" or "OFF")
			.. "\nidle timer resets: " .. tostring(ANTI_AFK.resets)
			.. " (last " .. last .. ")"
			.. "\n" .. (CFG.antiAfk
				and "you can AFK - the 20 minute idle kick will not hit"
				or "turn it on to AFK without getting kicked"),
	})
end

local function startAntiAfk()
	if antiAfkThread then
		return
	end
	-- Primary: the engine's own idle signal.
	pcall(function()
		antiAfkIdleConn = LP.Idled:Connect(function()
			if CFG.antiAfk then
				antiAfkPoke()
			end
		end)
	end)
	-- Track real input so the backup only pokes while actually AFK.
	pcall(function()
		antiAfkInputConn = game:GetService("UserInputService").InputBegan:Connect(function()
			ANTI_AFK.lastInputAt = os.clock()
		end)
	end)
	-- Backup: if no input for 4 minutes and anti-afk is on, poke anyway
	-- (in case Idled never fires on this executor).
	antiAfkThread = task.spawn(function()
		while true do
			if CFG.antiAfk and os.clock() - ANTI_AFK.lastInputAt >= 240 then
				antiAfkPoke()
			end
			task.wait(10)
		end
	end)
end

local function stopAntiAfk()
	if antiAfkIdleConn then
		pcall(function()
			antiAfkIdleConn:Disconnect()
		end)
		antiAfkIdleConn = nil
	end
	if antiAfkInputConn then
		pcall(function()
			antiAfkInputConn:Disconnect()
		end)
		antiAfkInputConn = nil
	end
	-- The backup thread keeps running but no-ops while CFG.antiAfk is off.
end

-- ---------------------------------------------------------------- field helpers

local function views()
	if Field and type(Field.views) == "table" then
		return Field.views
	end
	return {}
end

local function isOwn(view)
	if view.own == nil then
		return true
	end
	return view.own == LP.UserId
end

local function hpFrac(view)
	local hp = tonumber(view.hp) or 0
	local maxHp = tonumber(view.maxHp) or 0
	if maxHp <= 0 then
		return hp > 0 and 1 or 0
	end
	return math.clamp(hp / maxHp, 0, 1)
end

local function energyOf(view)
	local value = tonumber(view.energy)
	if value == nil then
		value = tonumber(BUS.energy[view.id])
	end
	return value or 0
end

local function isPreviewing()
	local ui = uiModule()
	if ui and type(ui.Previewing) == "function" then
		local ok, value = pcall(ui.Previewing)
		if ok then
			return value and true or false
		end
	end
	return false
end

local function labelFor(view)
	local key = tostring(view.key or "?")
	if view.boss then
		return key .. " [BOSS]"
	elseif view.elite then
		return key .. " [ELITE]"
	end
	return key
end

-- ---------------------------------------------------------------- auto ult

local ultSent = {}
local ultGap = 0

local function tryUlt()
	if not CFG.autoUlt or not Field then
		return
	end
	if isPreviewing() then
		return
	end
	local remote = Remote("Special")
	if not remote then
		return
	end
	local now = os.clock()
	if now - ultGap < CFG.ultGap then
		return
	end
	for id, view in pairs(views()) do
		if view.root and view.root.Parent and view.side == "team" and view.alive and isOwn(view) then
			if energyOf(view) >= ULT_READY then
				local last = ultSent[id] or 0
				if now - last >= CFG.ultGap then
					ultSent[id] = now
					ultGap = now
					pcall(function()
						remote:FireServer(id)
					end)
					return
				end
			end
		end
	end
end

-- ---------------------------------------------------------------- auto target

local targetGap = 0

local function pickFoe()
	local bestId, bestScore, bestBoss = nil, math.huge, false
	for id, view in pairs(views()) do
		if view.side == "foe" and view.alive and view.root and view.root.Parent then
			local boss = view.boss and true or false
			local score = hpFrac(view)
			if CFG.targetMode == "boss" then
				if boss and not bestBoss then
					bestId, bestScore, bestBoss = id, score, true
				elseif boss == bestBoss and score < bestScore then
					bestId, bestScore = id, score
				end
			elseif CFG.targetMode == "first" then
				if bestId == nil then
					bestId, bestScore = id, score
				end
			elseif score < bestScore then
				bestId, bestScore, bestBoss = id, score, boss
			end
		end
	end
	return bestId
end

local function tryTarget()
	if not CFG.autoTarget or not Field then
		return
	end
	if isPreviewing() then
		return
	end
	local remote = Remote("Target")
	if not remote then
		return
	end
	local now = os.clock()
	if now - targetGap < CFG.targetGap then
		return
	end
	local want = pickFoe()
	if want == nil then
		return
	end
	if Field.focus == want then
		return
	end
	targetGap = now
	pcall(function()
		remote:FireServer(want)
	end)
end

-- ---------------------------------------------------------------- esp

local ESP_GUI
local ESP_LABELS = {}
local ESP_RING = {}

local function ensureGui()
	if ESP_GUI and ESP_GUI.Parent then
		return ESP_GUI
	end
	local parent = PlayerGui
	if gethui then
		local ok, hidden = pcall(gethui)
		if ok and hidden then
			parent = hidden
		end
	end
	ESP_GUI = Instance.new("ScreenGui")
	ESP_GUI.Name = "APL_OPS_ESP"
	ESP_GUI.ResetOnSpawn = false
	ESP_GUI.IgnoreGuiInset = true
	ESP_GUI.DisplayOrder = 90
	ESP_GUI.Parent = parent
	return ESP_GUI
end

local function wantsEsp(view)
	if not view.root or not view.root.Parent then
		return false
	end
	if view.side == "foe" then
		return CFG.espFoes
	end
	return CFG.espTeam
end

local function ensureLabel(view)
	local root = view.root
	local entry = ESP_LABELS[root]
	if entry and entry.Parent == root then
		return entry
	end
	local frame = Instance.new("Frame")
	frame.Name = "OPS_TAG"
	frame.BackgroundColor3 = Color3.fromRGB(8, 6, 14)
	frame.BackgroundTransparency = 0.25
	frame.BorderSizePixel = 0
	frame.Size = UDim2.fromOffset(112, 30)
	frame.AnchorPoint = Vector2.new(0.5, 1)
	frame.Position = UDim2.new(0.5, 0, 0, -6)
	frame.ZIndex = 30
	frame.Visible = false
	frame.Parent = root

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 4)
	corner.Parent = frame

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(90, 220, 255)
	stroke.Thickness = 1
	stroke.Parent = frame

	local name = Instance.new("TextLabel")
	name.Name = "TagName"
	name.BackgroundTransparency = 1
	name.Size = UDim2.new(1, -4, 0, 13)
	name.Position = UDim2.fromOffset(2, 1)
	name.Font = Enum.Font.Code
	name.TextSize = 10
	name.TextColor3 = Color3.fromRGB(235, 235, 245)
	name.TextXAlignment = Enum.TextXAlignment.Left
	name.ZIndex = 31
	name.Text = ""
	name.Parent = frame

	local info = Instance.new("TextLabel")
	info.Name = "TagInfo"
	info.BackgroundTransparency = 1
	info.Size = UDim2.new(1, -4, 0, 13)
	info.Position = UDim2.fromOffset(2, 14)
	info.Font = Enum.Font.Code
	info.TextSize = 10
	info.TextColor3 = Color3.fromRGB(255, 196, 46)
	info.TextXAlignment = Enum.TextXAlignment.Left
	info.ZIndex = 31
	info.Text = ""
	info.Parent = frame

	ESP_LABELS[root] = frame
	return frame
end

local function ensureRing(view)
	local root = view.root
	local ring = ESP_RING[root]
	if ring and ring.Parent == root then
		return ring
	end
	ring = Instance.new("Frame")
	ring.Name = "OPS_RING"
	ring.BackgroundTransparency = 1
	ring.Size = UDim2.fromScale(1, 1)
	ring.ZIndex = 29
	ring.Visible = false
	ring.Parent = root

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0.5, 0)
	corner.Parent = ring

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(255, 90, 120)
	stroke.Thickness = 2
	stroke.Parent = ring

	ESP_RING[root] = ring
	return ring
end

local function sweepEsp()
	for root, frame in pairs(ESP_LABELS) do
		if not root.Parent then
			frame:Destroy()
			ESP_LABELS[root] = nil
			local ring = ESP_RING[root]
			if ring then
				ring:Destroy()
				ESP_RING[root] = nil
			end
		end
	end

	for _, view in pairs(views()) do
		if wantsEsp(view) then
			local frame = ensureLabel(view)
			local ring = ensureRing(view)
			local focused = Field and Field.focus == view.id
			local pct = math.floor(hpFrac(view) * 100 + 0.5)
			frame.TagName.Text = labelFor(view) .. "  " .. tostring(pct) .. "%"
			frame.TagInfo.Text = string.format("hp %s/%s  en %d", tostring(view.hp or "?"), tostring(view.maxHp or "?"), math.floor(energyOf(view)))
			frame.UIStroke.Color = focused and Color3.fromRGB(255, 196, 46) or (view.boss and Color3.fromRGB(255, 90, 120) or Color3.fromRGB(90, 220, 255))
			frame.Visible = true
			ring.Visible = focused
		else
			local frame = view.root and ESP_LABELS[view.root]
			if frame then
				frame.Visible = false
			end
			local ring = view.root and ESP_RING[view.root]
			if ring then
				ring.Visible = false
			end
		end
	end
end

-- ---------------------------------------------------------------- hud

-- ---------------------------------------------------------------- pace + shield

local origCheck, origSkip

local function applyShield()
	if not Sync then
		return
	end
	if CFG.syncShield then
		if origCheck == nil then
			origCheck = Sync.Check
			origSkip = Sync.Skip
		end
		Sync.Check = function()
			return false
		end
		Sync.Skip = function()
			return false
		end
	elseif origCheck ~= nil then
		Sync.Check = origCheck
		Sync.Skip = origSkip
	end
end

local function applyPace()
	if not Clock then
		return
	end
	if not CFG.paceOverride then
		return
	end
	-- The server re-asserts its own speed (the game's LocalScript "speed"
	-- handler calls Clock.set on every speed payload), so a one-time set
	-- does not stick: re-apply whenever the live value drifted from the
	-- target.
	if tonumber(Clock.speed) ~= CFG.paceValue then
		pcall(function()
			Clock.set(CFG.paceValue)
		end)
	end
end

local function resetPace()
	if not Clock then
		return
	end
	pcall(function()
		Clock.set(Defs and Defs.DefaultSpeed or 1)
	end)
end

-- Keeps the override applied: the game resets Clock whenever the server
-- sends a speed update, so this re-asserts the target twice a second.
local paceThread = nil

local function startPaceLoop()
	if paceThread then
		return
	end
	paceThread = task.spawn(function()
		while true do
			if CFG.paceOverride then
				applyPace()
			end
			task.wait(0.5)
		end
	end)
end

-- ---------------------------------------------------------------- summon anim

-- Four intros live in BannerUI.MythicIntro and only the generic mythic branch
-- checks OwnScenes, so a Clock or Emperor roll bypasses it. The predicates are
-- checked first, so both they and the intro bodies get replaced.
local origIntro = nil
local origPredicates = nil
local origFxOpts = nil
local origAutoSkip = nil
local tapThread = nil

-- reveal waits for a tap on a full-screen TextButton overlay: 3 s per card on a
-- single pull, 1.2 s on a multi, 30 s on the bulk result screen. The overlay's
-- Activated handler only fires a BindableEvent, and the wait polls that event,
-- so firing that handler collapses the wait to one frame with no mouse input.
local function overlayButton()
	for _, d in ipairs(PlayerGui:GetDescendants()) do
		if d:IsA("TextButton")
			and d.ZIndex == 60
			and d.AutoButtonColor == false
			and d.Size.X.Scale == 1
			and d.Size.Y.Scale == 1
			and d.BackgroundTransparency < 1 then
			return d
		end
	end
	return nil
end

-- The overlay's Activated handler only does v_u_785:Fire(), so firing that
-- connection in-process collapses the wait without any synthetic mouse input.
-- No real click is ever sent, so the cursor stays the player's.
local function pressOverlay(btn)
	if type(getconnections) == "function" then
		local fired = false
		pcall(function()
			for _, conn in ipairs(getconnections(btn.Activated)) do
				local sent = pcall(function()
					conn:Fire()
				end)
				if not sent then
					sent = pcall(function()
						conn:fire()
					end)
				end
				fired = fired or sent
			end
		end)
		if fired then
			return true
		end
	end
	if type(firesignal) == "function" then
		return pcall(firesignal, btn.Activated)
	end
	return false
end

local function startTap()
	if tapThread then
		return
	end
	tapThread = task.spawn(function()
		while CFG.skipSummonAnim do
			local btn = overlayButton()
			if btn then
				pressOverlay(btn)
			end
			task.wait(0.15)
		end
		tapThread = nil
	end)
end

local function stopTap()
	if tapThread then
		tapThread = nil
	end
end

local function sweepIntroStages()
	pcall(function()
		for _, gui in ipairs(PlayerGui:GetDescendants()) do
			local n = gui.Name
			if n == "EmperorStage" or n == "DivineStage" or n == "ClockStage"
				or n == "MythicSky" or n == "SummonFlash" then
				gui:Destroy()
			end
		end
	end)
end

local function applySummonSkip()
	if not BannerUI then
		return
	end
	if CFG.skipSummonAnim then
		if origIntro == nil then
			origIntro = {
				EmperorIntro = BannerUI.EmperorIntro,
				DivineIntro = BannerUI.DivineIntro,
				ClockIntro = BannerUI.ClockIntro,
				OwnScenes = BannerUI.OwnScenes,
			}
			origPredicates = {
				HasEmperor = BannerUI.HasEmperor,
				HasClock = BannerUI.HasClock,
			}
		end
		-- MythicIntro pcalls each branch and destroys its own stage on error,
		-- so the stubs must succeed quietly rather than throw.
		BannerUI.EmperorIntro = function() end
		BannerUI.DivineIntro = function() end
		BannerUI.ClockIntro = function() end
		BannerUI.HasEmperor = function()
			return false
		end
		BannerUI.HasClock = function()
			return false
		end
		BannerUI.OwnScenes = false

		if FX then
			origFxOpts = origFxOpts or {
				flash = FX.Opts and FX.Opts.flash,
				fx = FX.Opts and FX.Opts.fx,
				shake = FX.Opts and FX.Opts.shake,
				nums = FX.Opts and FX.Opts.nums,
			}
			local opts = { flash = false, fx = 1, shake = false, nums = false }
			if type(FX.SetOpts) == "function" then
				pcall(FX.SetOpts, opts)
			else
				FX.Opts = opts
			end
		end

		-- AutoSkipOn() is evaluated at the DoRoll call site and becomes reveal's third
		-- argument: with it true, sub-mythic cards skip straight to the bulk result
		-- screen and the waits drop (1.2 s instead of 3 s, 1.5 s instead of 30 s).
		local uiTable = uiModule()
		if uiTable and type(uiTable.AutoSkipOn) == "function" then
			if origAutoSkip == nil then
				origAutoSkip = uiTable.AutoSkipOn
			end
			uiTable.AutoSkipOn = function()
				return true
			end
		end

		sweepIntroStages()
		startTap()
	else
		if origIntro ~= nil then
			BannerUI.EmperorIntro = origIntro.EmperorIntro
			BannerUI.DivineIntro = origIntro.DivineIntro
			BannerUI.ClockIntro = origIntro.ClockIntro
			BannerUI.OwnScenes = origIntro.OwnScenes
			origIntro = nil
		end
		if origPredicates ~= nil then
			BannerUI.HasEmperor = origPredicates.HasEmperor
			BannerUI.HasClock = origPredicates.HasClock
			origPredicates = nil
		end
		if FX and origFxOpts ~= nil then
			local opts = {
				flash = origFxOpts.flash ~= false,
				fx = origFxOpts.fx == 1 and 1 or 2,
				shake = origFxOpts.shake ~= false,
				nums = origFxOpts.nums ~= false,
			}
			if type(FX.SetOpts) == "function" then
				pcall(FX.SetOpts, opts)
			else
				FX.Opts = opts
			end
			origFxOpts = nil
		end
		stopTap()
		local uiTable = uiModule()
		if uiTable and origAutoSkip ~= nil then
			uiTable.AutoSkipOn = origAutoSkip
			origAutoSkip = nil
		end
		sweepIntroStages()
	end
end

-- The real ceiling for the server speed: 3 with the 3x SPEED pass
-- (149 Robux, "2x IS FREE"), 2 without it. Only trust the check when the
-- player data actually carries the pass table; otherwise leave the request
-- alone and let the server clamp it.
local function serverSpeedCeiling()
	if Defs and Defs.MaxSpeed and PLAYER_DATA and type(PLAYER_DATA.passOwn) == "table" then
		local ok, ceiling = pcall(function()
			return Defs.MaxSpeed(PLAYER_DATA)
		end)
		if ok and tonumber(ceiling) then
			return math.floor(tonumber(ceiling))
		end
	end
	return Defs and tonumber(Defs.Speeds) or 3
end

local function requestServerSpeed()
	local remote = Remote("Setting")
	if not remote then
		return
	end
	local ceiling = serverSpeedCeiling()
	local value = math.clamp(math.floor(CFG.serverSpeed), 1, math.max(1, ceiling))
	if value < math.floor(CFG.serverSpeed) then
		notify("Speed", "3x needs the 3x SPEED pass - the server caps you at " .. value .. "x (2x is free).", 5)
	end
	pcall(function()
		remote:FireServer("speed", value)
	end)
end

----------------------------------------------------------------------
-- Window
----------------------------------------------------------------------

local Window = Rayfield:CreateWindow({
    Name = "Scrieopta | Anime Pixel Legends",
    LoadingTitle = "Anime Pixel Legends",
    LoadingSubtitle = "by Scrieopta",
    ConfigurationSaving = {
        Enabled = false,
        FolderName = "Scrieopta",
        FileName = "AnimePixelLegends",
    },
    DisableRayfieldPrompts = true,
    KeySystem = false,
})

local CombatTab = Window:CreateTab("Combat", 4483362458)
local VisualsTab = Window:CreateTab("Visuals", 4483362458)
local SpeedTab = Window:CreateTab("Speed", 4483362458)
local DebugTab = Window:CreateTab("Debug", 4483362458)
local SessionTab = Window:CreateTab("Session", 4483362458)
local BossRushTab = Window:CreateTab("Boss Rush", 4483362458)
local FarmTab = Window:CreateTab("Farm", 4483362458)
local FoodTab = Window:CreateTab("Food", 4483362458)

local function notify(title, content, duration)
    Rayfield:Notify({
        Title = title,
        Content = content,
        Duration = duration or 3,
        Image = 4483362458,
    })
end



----------------------------------------------------------------------
-- Combat tab
----------------------------------------------------------------------

CombatTab:CreateSection("Ultimates")

CombatTab:CreateToggle({
    Name = "Auto Ult",
    CurrentValue = CFG.autoUlt,
    Flag = "autoUlt",
    Callback = function(enabled)
        CFG.autoUlt = enabled
    end,
})

CombatTab:CreateSlider({
    Name = "Ult Granularity",
    Range = { 0.05, 1 },
    Increment = 0.05,
    Suffix = "s",
    CurrentValue = CFG.ultGap,
    Flag = "ultGap",
    Callback = function(value)
        CFG.ultGap = value
    end,
})

CombatTab:CreateParagraph({
    Title = "How the ult fires",
    Content = "Special:FireServer(unitId) is the same call the game's own special button makes at "
        .. "energy >= 100 (Client.UI). The overlay reads energy off Field.views and the `energy` "
        .. "bus key, sends one unit per gap, and never fires for units you do not own. "
        .. "The server still checks the charge, so a premature send is refused, not granted.",
})

CombatTab:CreateSection("Targeting")

CombatTab:CreateToggle({
    Name = "Auto Target",
    CurrentValue = CFG.autoTarget,
    Flag = "autoTarget",
    Callback = function(enabled)
        CFG.autoTarget = enabled
    end,
})

CombatTab:CreateDropdown({
    Name = "Priority",
    Options = { "lowest", "boss", "first" },
    CurrentOption = { CFG.targetMode },
    Flag = "targetMode",
    Callback = function(option)
        local picked = option

        if type(picked) == "table" then
            picked = picked[1]
        end

        if type(picked) == "string" then
            CFG.targetMode = string.lower(picked)
        end
    end,
})

CombatTab:CreateParagraph({
    Title = "Targeting rules",
    Content = "lowest: lowest HP% foe first. boss: boss-tier foes before trash, then lowest HP%. "
        .. "first: first alive foe in Field.views order. Target:FireServer(unitId) is only sent "
        .. "when Field.focus disagrees with the pick, so it never fights your own taps and the "
        .. "server's echoed `target` key keeps the two in step.",
})

----------------------------------------------------------------------
-- Boss Rush tab
----------------------------------------------------------------------

BossRushTab:CreateSection("Auto Rush")

BossRushTab:CreateToggle({
    Name = "Auto Boss Rush (hourly)",
    CurrentValue = CFG.bossRush,
    Flag = "bossRush",
    Callback = function(enabled)
        CFG.bossRush = enabled
        if enabled then
            startRushLoop()
            RUSH.lastMsg = "auto rush on - checking the beasts"
            refreshRushStatus()
            notify("Boss Rush", "Auto rush on: runs 1-10, banks the egg, repeats hourly.", 4)
        else
            RUSH.phase = "idle"
            RUSH.lastMsg = "auto rush is off"
            refreshRushStatus()
        end
    end,
})

rushParagraph = BossRushTab:CreateParagraph({
    Title = "Boss Rush status",
    Content = "auto rush is off",
})

BossRushTab:CreateButton({
    Name = "Start Rush Now",
    Callback = function()
        startRushLoop()
        rushTryStart()
        if RUSH.phase ~= "running" then
            notify("Boss Rush", RUSH.lastMsg, 5)
        end
    end,
})

BossRushTab:CreateButton({
    Name = "Answer Continue",
    Callback = function()
        local result = callRush("continue")
        notify("Boss Rush", result and "continue sent" or RUSH.lastMsg, 4)
    end,
})

BossRushTab:CreateParagraph({
    Title = "How it works",
    Content = "One rush, \"bijuu\": 10 tailed beasts back to back (levels 72-92). "
        .. "The loop starts it with Rush:InvokeServer(\"start\", \"bijuu\"), answers "
        .. "\"continue\" the moment the server sends the rushwin choice after each "
        .. "beast (no 15 s wait), and sends \"leave\" when rushend arrives. A 10/10 "
        .. "clear banks the beast egg (it waits in PETS - hatch it there). The "
        .. "beasts then rest 3600 s; the loop reads rushClearAt from your player "
        .. "data and starts the next run the moment the rest is over. Before a rush "
        .. "starts it leaves any active story run or raid first, since a rush cannot "
        .. "start while one is running. While a run "
        .. "is active it keeps Auto Ult and Auto Target on so the fight is handled "
        .. "by the Combat tab. If a run is lost it waits 60 s before trying again.",
})

----------------------------------------------------------------------
-- Farm tab
----------------------------------------------------------------------

FarmTab:CreateSection("Where to farm")

FarmTab:CreateToggle({
    Name = "Auto Farm",
    CurrentValue = CFG.autoFarm,
    Flag = "autoFarm",
    Callback = function(enabled)
        CFG.autoFarm = enabled
        if enabled then
            startFarmLoop()
            FARM.lastMsg = "auto farm on - " .. farmModeName(CFG.farmMode)
            refreshFarmStatus()
            notify("Farm", "Auto farm on: " .. farmModeName(CFG.farmMode) .. ".", 4)
        else
            FARM.lastMsg = "off"
            refreshFarmStatus()
        end
    end,
})

FarmTab:CreateDropdown({
    Name = "Farm mode",
    Options = { "Infinite Floors", "Boss Raid", "Story" },
    CurrentOption = { farmModeName(CFG.farmMode) },
    Flag = "farmMode",
    Callback = function(option)
        local picked = option
        if type(picked) == "table" then
            picked = picked[1]
        end
        if type(picked) == "string" then
            CFG.farmMode = farmModeKey(picked)
            FARM.lastMsg = "mode: " .. farmModeName(CFG.farmMode)
            refreshFarmStatus()
        end
    end,
})

farmParagraph = FarmTab:CreateParagraph({
    Title = "Farm status",
    Content = "off",
})

FarmTab:CreateSection("Boss Raid")

FarmTab:CreateDropdown({
    Name = "Raid boss",
    Options = raidBossOptions(),
    CurrentOption = { raidBossName(CFG.raidBoss) },
    Flag = "raidBoss",
    Callback = function(option)
        local picked = option
        if type(picked) == "table" then
            picked = picked[1]
        end
        if type(picked) == "string" then
            CFG.raidBoss = raidBossKey(picked)
            FARM.lastMsg = "raid boss: " .. raidBossName(CFG.raidBoss)
            refreshFarmStatus()
        end
    end,
})

FarmTab:CreateDropdown({
    Name = "Raid difficulty",
    Options = raidDiffOptions(),
    CurrentOption = { raidDiffOptions()[CFG.raidDiff] or "NORMAL" },
    Flag = "raidDiff",
    Callback = function(option)
        local picked = option
        if type(picked) == "table" then
            picked = picked[1]
        end
        if type(picked) == "string" then
            local options = raidDiffOptions()
            for i, name in ipairs(options) do
                if name == picked then
                    CFG.raidDiff = i
                    break
                end
            end
            FARM.lastMsg = "raid difficulty: " .. (raidDiffOptions()[CFG.raidDiff] or "?")
            refreshFarmStatus()
        end
    end,
})

FarmTab:CreateSection("Story")

FarmTab:CreateSlider({
    Name = "Story stage (boss stages only)",
    Range = { 5, storyBossStage(storyMaxStage()) },
    Increment = 5,
    Suffix = "",
    CurrentValue = storyBossStage(CFG.storyStage),
    Flag = "storyStage",
    Callback = function(value)
        CFG.storyStage = storyBossStage(value)
        refreshStoryStageText()
        refreshFarmStatus()
    end,
})

storyStageParagraph = FarmTab:CreateParagraph({
    Title = "Stage",
    Content = storyStageText(CFG.storyStage),
})

FarmTab:CreateDropdown({
    Name = "Story difficulty",
    Options = storyDiffOptions(),
    CurrentOption = { storyDiffOptions()[CFG.storyDiff] or "NORMAL" },
    Flag = "storyDiff",
    Callback = function(option)
        local picked = option
        if type(picked) == "table" then
            picked = picked[1]
        end
        if type(picked) == "string" then
            local options = storyDiffOptions()
            for i, name in ipairs(options) do
                if name == picked then
                    CFG.storyDiff = i
                    break
                end
            end
            refreshStoryStageText()
            refreshFarmStatus()
        end
    end,
})

FarmTab:CreateParagraph({
    Title = "How it works",
    Content = "Pick one mode and the loop stays in it. Infinite Floors is the default "
        .. "endless waves - no entry call, the loop just keeps the fight going and "
        .. "leaves any story run or raid first. Boss Raid creates a solo lobby with "
        .. "Raid:InvokeServer(\"create\", difficulty, boss) then \"start\", and repeats "
        .. "after each raidend - the boss list follows the game's own rotation. Story "
        .. "farms only the 5th stage of a chapter, the boss stage (1-5, 2-5, ...): it "
        .. "starts that stage with Story:InvokeServer(\"start\", stage, "
        .. "difficulty) and repeats the same boss stage after each storyend. A run that is "
        .. "already going (yours or the loop's) is fought, never re-entered. When the "
        .. "hourly Boss Rush is due, the farm holds the slot open for it, and the rush "
        .. "leaves any active story run or raid before it starts.",
})

----------------------------------------------------------------------
-- Food tab
----------------------------------------------------------------------

FoodTab:CreateSection("Auto eat")

FoodTab:CreateToggle({
    Name = "Auto Eat Food",
    CurrentValue = CFG.autoEat,
    Flag = "autoEat",
    Callback = function(enabled)
        CFG.autoEat = enabled
        if enabled then
            startFoodLoop()
            FOOD.nextTryAt = 0
            FOOD.lastMsg = "auto eat on - " .. foodName(CFG.eatFood)
            refreshFoodStatus()
            notify("Food", "Auto eat on: " .. foodName(CFG.eatFood) .. ".", 4)
        else
            FOOD.lastMsg = "off"
            refreshFoodStatus()
        end
    end,
})

FoodTab:CreateButton({
    Name = "◀ Prev food",
    Callback = function()
        foodCycle(-1)
    end,
})

FoodTab:CreateButton({
    Name = "Next food ▶",
    Callback = function()
        foodCycle(1)
    end,
})

foodParagraph = FoodTab:CreateParagraph({
    Title = "Food status",
    Content = "off",
})

FoodTab:CreateButton({
    Name = "Eat Now",
    Callback = function()
        if not CFG.autoEat then
            CFG.autoEat = true
            startFoodLoop()
            notify("Food", "Auto eat turned on.", 3)
        end
        FOOD.nextTryAt = 0
        foodTryEat()
    end,
})

FoodTab:CreateParagraph({
    Title = "How it works",
    Content = "Each eat adds 1 hour to the meal, and the total caps at 5 hours, so the "
        .. "game refuses once more than 4 hours are left. This loop eats the selected "
        .. "food the moment it is allowed (4 hours or less left), keeping the buff "
        .. "topped up toward 5 hours. If a different meal is active it waits instead "
        .. "of replacing it, since replacing throws the remaining time away. It only "
        .. "eats food you already own - cook in the game's Ramen menu first if the "
        .. "count is 0.",
})

----------------------------------------------------------------------
-- Visuals tab
----------------------------------------------------------------------

VisualsTab:CreateSection("Overlay")

VisualsTab:CreateToggle({
    Name = "ESP Foes",
    CurrentValue = CFG.espFoes,
    Flag = "espFoes",
    Callback = function(enabled)
        CFG.espFoes = enabled
    end,
})

VisualsTab:CreateToggle({
    Name = "ESP Team",
    CurrentValue = CFG.espTeam,
    Flag = "espTeam",
    Callback = function(enabled)
        CFG.espTeam = enabled
    end,
})

VisualsTab:CreateSection("Summon")

VisualsTab:CreateToggle({
    Name = "Skip Summon Animation",
    CurrentValue = CFG.skipSummonAnim,
    Flag = "skipSummonAnim",
    Callback = function(enabled)
        CFG.skipSummonAnim = enabled
        applySummonSkip()
    end,
})

VisualsTab:CreateParagraph({
    Title = "Summon",
    Content = "Forces UI.AutoSkipOn true, which is reveal's own skip argument: sub-mythic cards jump to "
        .. "the bulk result screen and the tap waits drop off 3 s / 30 s. Fires the reveal "
        .. "overlay's own Activated handler so each remaining card clears in one frame without "
        .. "touching your mouse, and stubs BannerUI EmperorIntro / "
        .. "DivineIntro / ClockIntro with OwnScenes off. FX flash and the front layer go off too. "
        .. "Toggling off restores every original function.", 
})

VisualsTab:CreateParagraph({
    Title = "Tags",
    Content = "Unit key, HP%, hp/maxHp and energy, plus a [BOSS] / [ELITE] marker and a gold ring "
        .. "on the focused target. Tags are parented to the unit model, so they follow sprite "
        .. "movement without polling positions. Nothing is drawn for units outside Field.views.",
})

----------------------------------------------------------------------
-- Speed tab
----------------------------------------------------------------------

SpeedTab:CreateSection("Local pacing")

local paceToggle = SpeedTab:CreateToggle({
    Name = "Pace Override",
    CurrentValue = CFG.paceOverride,
    Flag = "paceOverride",
    Callback = function(enabled)
        CFG.paceOverride = enabled
        if enabled then
            applyPace()
        else
            resetPace()
        end
    end,
})

SpeedTab:CreateSlider({
    Name = "Pace Value",
    Range = { 1, Defs and tonumber(Defs.Speeds) or 3 },
    Increment = 1,
    CurrentValue = CFG.paceValue,
    Flag = "paceValue",
    Callback = function(value)
        CFG.paceValue = math.floor(value)
        -- Moving the slider turns the override on by itself: on its own the
        -- slider did nothing unless the toggle was already on.
        if not CFG.paceOverride then
            CFG.paceOverride = true
            if paceToggle then
                pcall(function() paceToggle:Set(true) end)
            end
        end
        applyPace()
    end,
})

SpeedTab:CreateParagraph({
    Title = "What local pacing is",
    Content = "Client.Clock.set(n) rescales Clock.k, which the game uses for its own animation and "
        .. "ui pacing. It changes what this client draws, not how fast the server resolves a wave - "
        .. "the ceil is Defs.Speeds (3). Moving this slider turns Pace Override on, and the hub "
        .. "re-applies it twice a second, because the server resets Clock whenever it sends a "
        .. "speed update. The real battle speed is the Requested Speed below.",
})

SpeedTab:CreateSection("Server pacing")

SpeedTab:CreateSlider({
    Name = "Requested Speed",
    Range = { 0, Defs and tonumber(Defs.Speeds) or 3 },
    Increment = 1,
    CurrentValue = CFG.serverSpeed,
    Flag = "serverSpeed",
    Callback = function(value)
        CFG.serverSpeed = math.floor(value)

        if CFG.serverSpeed > 0 then
            requestServerSpeed()
        end
    end,
})

SpeedTab:CreateButton({
    Name = "Re-apply server speed",
    Callback = function()
        if CFG.serverSpeed <= 0 then
            notify("Speed", "Requested speed is 0 - nothing to send", 3)
            return
        end

        requestServerSpeed()
        notify("Speed", "Setting:FireServer(\"speed\", " .. CFG.serverSpeed .. ")", 3)
    end,
})

SpeedTab:CreateParagraph({
    Title = "Server speed is a request",
    Content = "Setting:FireServer(\"speed\", n) is the legitimate speed control the game's own "
        .. "settings menu uses. The server clamps n to its own ceiling and can refuse it outright, "
        .. "so treat this as asking rather than setting. 3x is the 3x SPEED pass (149 Robux) - "
        .. "2x is free - so without the pass the server caps you at 2x and this slider tells you so.",
})

SpeedTab:CreateSection("Sync")

SpeedTab:CreateToggle({
    Name = "Desync Shield",
    CurrentValue = CFG.syncShield,
    Flag = "syncShield",
    Callback = function(enabled)
        CFG.syncShield = enabled
        applyShield()
    end,
})

SpeedTab:CreateParagraph({
    Title = "What the shield does",
    Content = "Client.Sync.Check / Sync.Skip are the frame-drop guard: past Sync.STALL (1.5s) the "
        .. "client is expected to ask the server for a Resync. The shield stubs both to false so a "
        .. "local hitch cannot force that request mid fight. The built-in Sync.Resync path is left "
        .. "intact for when you turn the shield off.",
})

----------------------------------------------------------------------
-- Debug tab
----------------------------------------------------------------------

local statusParagraph = nil

DebugTab:CreateSection("Battle bus")

DebugTab:CreateToggle({
    Name = "Log Battle Bus",
    CurrentValue = CFG.busLog,
    Flag = "busLog",
    Callback = function(enabled)
        CFG.busLog = enabled

        if not enabled then
            BUS.log = {}
        end
    end,
})

DebugTab:CreateParagraph({
    Title = "Mirrored keys",
    Content = "state, wave, energy, cleared, defeat, attack, hit, die, heal, mend, evolve, summon, "
        .. "unsummon, stats, pet, loot, drop, target, nuked. The ring buffer keeps the last 40 and "
        .. "the HUD shows the newest three, plus the total event count.",
})

DebugTab:CreateSection("Field")

DebugTab:CreateButton({
    Name = "Inspect focused unit",
    Callback = function()
        if not Field then
            notify("Inspect", "Field module unavailable", 4)
            return
        end

        local view = Field.views and Field.views[Field.focus]

        if not view then
            notify("Inspect", "No focused unit", 4)
            return
        end

        print(string.format(
            "[apl] %s id=%s side=%s key=%s hp=%s/%s en=%s boss=%s elite=%s",
            tostring(Field.focus),
            tostring(view.id),
            tostring(view.side),
            tostring(view.key),
            tostring(view.hp),
            tostring(view.maxHp),
            tostring(view.energy),
            tostring(view.boss),
            tostring(view.elite)
        ))

        notify("Inspect", tostring(view.key) .. "  " .. tostring(view.hp) .. "/" .. tostring(view.maxHp), 4)
    end,
})

DebugTab:CreateButton({
    Name = "Dump field",
    Callback = function()
        local count = 0

        for id, view in pairs(views()) do
            count = count + 1

            print(string.format(
                "[apl] %s id=%s side=%s key=%s hp=%s/%s en=%s alive=%s",
                tostring(id),
                tostring(view.id),
                tostring(view.side),
                tostring(view.key),
                tostring(view.hp),
                tostring(view.maxHp),
                tostring(view.energy),
                tostring(view.alive)
            ))
        end

        notify("Field", tostring(count) .. " units in Field.views", 4)
    end,
})

DebugTab:CreateButton({
    Name = "Clear bus log",
    Callback = function()
        BUS.log = {}
        notify("Bus", "log cleared", 2)
    end,
})

DebugTab:CreateSection("Status")

statusParagraph = DebugTab:CreateParagraph({
    Title = "Status",
    Content = "reading...",
})

----------------------------------------------------------------------
-- Session tab
----------------------------------------------------------------------

SessionTab:CreateSection("Anti-AFK")

SessionTab:CreateToggle({
    Name = "Anti-AFK",
    CurrentValue = CFG.antiAfk,
    Flag = "antiAfk",
    Callback = function(enabled)
        CFG.antiAfk = enabled
        if enabled then
            startAntiAfk()
            ANTI_AFK.lastInputAt = os.clock()
        end
        refreshAntiAfkStatus()
        notify("Anti-AFK", enabled and "Anti-AFK on: you can AFK without getting kicked." or "Anti-AFK off.", 4)
    end,
})

antiAfkParagraph = SessionTab:CreateParagraph({
    Title = "Anti-AFK status",
    Content = "anti-afk: ON",
})

SessionTab:CreateButton({
    Name = "Reset idle timer now",
    Callback = function()
        antiAfkPoke()
        notify("Anti-AFK", "Idle timer reset (" .. tostring(ANTI_AFK.resets) .. " total).", 3)
    end,
})

SessionTab:CreateSection("Game")

SessionTab:CreateParagraph({
    Title = "Identifiers",
    Content = "PlaceId 127888232241302\nUniverseId 10774764208\n\n"
        .. "battle bus: ReplicatedStorage.Remotes.Battle\n"
        .. "ult: ReplicatedStorage.Remotes.Special\n"
        .. "target: ReplicatedStorage.Remotes.Target\n"
        .. "settings: ReplicatedStorage.Remotes.Setting",
})

SessionTab:CreateSection("Modules")

SessionTab:CreateParagraph({
    Title = "Read off the client",
    Content = string.format(
        "Defs %s   Field %s   Clock %s   Sync %s\nClient.UI %s",
        Defs and "ok" or "missing",
        Field and "ok" or "missing",
        Clock and "ok" or "missing",
        Sync and "ok" or "missing",
        ClientFolder:FindFirstChild("UI") and "present (not required)" or "missing"
    ),
})

local heartbeat = nil

local function teardown()
    CFG.autoUlt = false
    CFG.autoTarget = false
    CFG.bossRush = false
    CFG.autoFarm = false
    CFG.autoEat = false
    CFG.antiAfk = false
    CFG.paceOverride = false
    CFG.syncShield = false
    CFG.skipSummonAnim = false

    pcall(applyPace)
    pcall(applyShield)
    pcall(applySummonSkip)

    if heartbeat then
        pcall(function()
            heartbeat:Disconnect()
        end)
        heartbeat = nil
    end

    if busConn then
        pcall(function()
            busConn:Disconnect()
        end)
        busConn = nil
    end

    if dataConn then
        pcall(function()
            dataConn:Disconnect()
        end)
        dataConn = nil
    end

    stopAntiAfk()

    -- Tags are parented to the unit models, so the ESP root alone does not take them.
    for root, frame in pairs(ESP_LABELS) do
        pcall(function()
            frame:Destroy()
        end)
        ESP_LABELS[root] = nil
    end

    for root, ring in pairs(ESP_RING) do
        pcall(function()
            ring:Destroy()
        end)
        ESP_RING[root] = nil
    end

    

    if ESP_GUI then
        pcall(function()
            ESP_GUI:Destroy()
        end)
        ESP_GUI = nil
    end

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.APL and shared.APL.destroy == teardown then
        shared.APL = nil
    end
end

SessionTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.APL = {
    destroy = teardown,
    config = CFG,
    bus = BUS,
    rush = RUSH,
    farm = FARM,
    food = FOOD,
    antiAfk = ANTI_AFK,
    views = views,
    applyPace = applyPace,
    applyShield = applyShield,
    applySummonSkip = applySummonSkip,
    sweepEsp = sweepEsp,
}

----------------------------------------------------------------------
-- Boot
----------------------------------------------------------------------

local function refreshStatus()
    if not statusParagraph then
        return
    end

    local teamAlive, foeAlive = 0, 0

    for _, view in pairs(views()) do
        if view.alive and view.root and view.root.Parent then
            if view.side == "team" then
                teamAlive = teamAlive + 1
            elseif view.side == "foe" then
                foeAlive = foeAlive + 1
            end
        end
    end

    statusParagraph:Set({
        Title = "Status",
        Content = string.format(
            "mode: %s\nwave: %d\ngems: %s\nauto (game): %s\nfocus: %s\n"
                .. "team alive: %d   foes alive: %d\nbus events: %d   last key: %s",
            tostring(BUS.mode),
            BUS.wave,
            tostring(BUS.gems),
            tostring(BUS.auto),
            tostring(Field and Field.focus),
            teamAlive,
            foeAlive,
            BUS.events,
            tostring(BUS.lastKey)
        ),
    })
end

local function boot()
    local gui = ensureGui()

    applyShield()
    applyPace()
    attachData()
    startRushLoop()
    startFarmLoop()
    startPaceLoop()
    startFoodLoop()
    startAntiAfk()
    refreshRushStatus()
    refreshFarmStatus()
    refreshFoodStatus()
    refreshAntiAfkStatus()

    local espClock, statusClock = 0, 0

    heartbeat = RunService.Heartbeat:Connect(function()
        local now = os.clock()

        attachBus()
        tryUlt()
        tryTarget()

        if now - espClock >= 0.06 then
            espClock = now

            if CFG.espFoes or CFG.espTeam then
                local ok, err = pcall(sweepEsp)

                if not ok then
                    warn("[apl] esp sweep failed: " .. tostring(err))
                end
            end
        end

        		if now - statusClock >= 0.25 then
			statusClock = now

			applyPace()
			refreshStatus()
		end
    end)
end

local bootOk, bootErr = pcall(boot)

if not bootOk then
    warn("[apl] boot failed: " .. tostring(bootErr))
end

notify("APL OPS", "Loaded - RightShift toggles the panel", 6)

print("[apl] Anime Pixel Legends hub ready (PlaceId " .. tostring(game.PlaceId) .. ")")
