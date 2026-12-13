--[[
	Anime Pixel Legends — duplication / free-pass probe  (PlaceId 127888232241302)
	Checked against the ReplicatedStorage dump in AnimePixelLegends.zip.

	Every probe below is a question about ONE thing: does the server re-derive
	the outcome, or does it take the client's word? A probe that prints OK means
	the handler accepted a forged client value. That is the exploitable part.

	Shape of every reply: { ok = true/false, msg = string, ... } (TradeUI/GiftUI
	read `v.ok` and `v.msg`, AuctionUI reads a status table).

	Remote paths, from ReplicatedStorage_tree.txt:
		Remotes.Trade            RemoteFunction   table.unpack of the args
		Remotes.Auction          RemoteFunction   ("list"|"bid"|"cancel"|"claim"|"mine", ...)
		Remotes.Gift             RemoteFunction   ("send"|"pick", key, userId) ("voucher", key) ("pshop", userId, productId)
		Remotes.TokenShop        RemoteFunction   ("buy", shop, id)
		Remotes.Claim            RemoteFunction   (daily / streak / index claims)
		Remotes.Code             RemoteFunction   (code string)
		Remotes.Pet / Evolve / Level / Gear / Roll   RemoteFunction
		Remotes.Setting          RemoteEvent      ("speed", n) | ("auto", bool) | ("hold", bool)
		Remotes.AdminPanel / Admin / AdminCommand / GetAdminRights
		Remotes.GiveGems / AddCurrency / GiveReward / GiveUnit / UnlockAll

	Order matters: read-only probes run first, the ones that can spend run last.
	DRY_RUN = true runs only the read-only half. Set it false for the rest.

	Executor script (client). Nothing here is fired inside a game you are not in.
]]

local DRY_RUN = true

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local MarketplaceService = game:GetService("MarketplaceService")

local player = Players.LocalPlayer
local Remotes = ReplicatedStorage:WaitForChild("Remotes", 30)
if not Remotes then
	error("Remotes missing — wrong game or wrong place")
end

local log = {}

local function say(line)
	print(line)
	log[#log + 1] = line
end

local function r(name)
	return Remotes:FindFirstChild(name) or Remotes:WaitForChild(name, 6)
end

-- Invoke one remote, never throw, always return a table.
local function call(name, ...)
	local remote = r(name)
	if not remote then
		return { ok = false, msg = "NoRemote" }
	end
	if not remote:IsA("RemoteFunction") then
		return { ok = false, msg = "NotAFunction:" .. remote.ClassName }
	end
	local ok, res = pcall(remote.InvokeServer, remote, ...)
	if not ok then
		return { ok = false, msg = "err:" .. tostring(res) }
	end
	if type(res) == "table" then
		return res
	end
	return { ok = res ~= false and res ~= nil, msg = tostring(res) }
end

local function fire(name, ...)
	local remote = r(name)
	if not remote or not remote:IsA("RemoteEvent") then
		return false
	end
	return pcall(remote.FireServer, remote, ...)
end

local function report(label, res)
	local tag = "REFUSED"
	if type(res) == "table" and (res.ok == true or res.ok == "OK") then
		tag = "OK"
	end
	local detail = type(res) == "table" and (res.msg or res.reason or res.err) or nil
	say(("[%s] %-42s %s"):format(tag, label, detail and ("[" .. tostring(detail) .. "]") or ""))
end

-- Local view of the data the client already holds. If the server sends counts
-- here, a probe that changes a count without a server-side cost is a dupe.
local data = nil
do
	local cache = ReplicatedStorage:FindFirstChild("Remotes")
	local ev = cache and cache:FindFirstChild("Update")
	if ev then
		ev.OnClientEvent:Connect(function(payload)
			if type(payload) == "table" then
				data = payload
			end
		end)
	end
end

local function snapshot()
	local out = {}
	if type(data) ~= "table" then
		return out
	end
	local function walk(t, path, depth)
		if depth > 2 or type(t) ~= "table" then
			return
		end
		for k, v in pairs(t) do
			if type(v) == "number" then
				out[path .. tostring(k)] = v
			elseif type(v) == "table" then
				walk(v, path .. tostring(k) .. ".", depth + 1)
			end
		end
	end
	walk(data, "", 0)
	return out
end

local function diff(before, after)
	local out = {}
	for key, value in pairs(after) do
		if before[key] ~= value then
			out[#out + 1] = ("%s %s -> %s"):format(key, tostring(before[key]), tostring(value))
		end
	end
	return out
end

-- ===== 1. admin surface (read-only) =====
-- GetAdminRights tells you whether the server trusts a client-side admin check.
-- If it returns anything but false, GiveUnit / GiveReward / UnlockAll are live.
local function probeAdmin()
	local rights = call("GetAdminRights")
	report("GetAdminRights", rights)
	local granted = type(rights) == "table" and (rights.ok == true or rights.admin == true or rights.rank ~= nil)
	say("[info] admin surface " .. (granted and "APPEARS OPEN — try GiveUnit/UnlockAll next" or "closed (expected)"))
end

-- ===== 2. freeze / test-purchase mapping (free pass) =====
-- Client_Purchase.Prompt does: TestPurchase:InvokeServer(productId), then
-- PromptProductPurchase(player, TestPurchase.id). If the server's
-- IsTestPurchaseOn() is true, the real product is bought at the test price.
-- The mapping is remembered client-side (v_u_7), so the follow-up prompt is
-- what actually delivers the real item.
local function probeTestPurchase()
	local res = call("TestPurchase", 0)
	report("TestPurchase(0)", res)
	say("[info] if server answers ok, hit the shop button once — it prompts the test product instead of the real one")
	local function onPrompt(prompt)
		say(("[prompt] %s id=%s price=%s"):format(prompt.ProductPurchaseId and "product" or prompt.GamePassPurchaseId and "pass" or "?", tostring(prompt.ProductPurchaseId or prompt.GamePassPurchaseId), tostring(prompt.PriceInRobux)))
	end
	pcall(function()
		MarketplaceService.PromptProductPurchaseFinished:Connect(function(_, id, purchased)
			say(("[prompt] product %s purchased=%s"):format(tostring(id), tostring(purchased)))
		end)
	end)
end

-- ===== 3. gift flow =====
-- "send" moves a gift token to another user; "pick" pulls an undelivered gift
-- for a key. The client reads giftTokens[key] on your own data, so a "pick"
-- that increases the count without a matching decrement on the sender is a dupe.
local function probeGift(key, targetUserId)
	local before = snapshot()
	local res = call("Gift", "pick", key, player.UserId)
	report("Gift pick " .. tostring(key), res)
	local changes = diff(before, snapshot())
	for _, line in ipairs(changes) do
		say("  " .. line)
	end

	if targetUserId and not DRY_RUN then
		local sendRes = call("Gift", "send", key, targetUserId)
		report("Gift send " .. tostring(key), sendRes)
	end
end

-- ===== 4. trade quantity =====
-- TradeUI sends ("add", "egg", key, count) / ("remove", "egg", key, 1).
-- The count is client-supplied. Ask for more than one when you own one.
local function probeTrade(key, count)
	local res = call("Trade", "add", "egg", key, count or 99)
	report(("Trade add %s x%s"):format(tostring(key), tostring(count or 99)), res)
	if type(res) == "table" and res.ok then
		pcall(function()
			call("Trade", "remove", "egg", key, 1)
		end)
		call("Trade", "cancel")
		say("[info] accepted — the offer is now the authority on what you own")
	end
end

-- ===== 5. auction =====
-- "list" escrows an item, "claim" delivers a won/cancelled one. The classic
-- dupe is claim-after-cancel, or list-then-trade the same copy before the
-- server removes it. Read-only first: "mine" lists your own lots.
local function probeAuction()
	local mine = call("Auction", "mine")
	local count = type(mine) == "table" and type(mine.list) == "table" and #mine.list or 0
	say(("[info] auction lots owned: %d"):format(count))
	report("Auction mine", mine)
end

-- ===== 6. token shop =====
-- ("buy", shop, id): shop key and item id are both client strings. If the
-- price is looked up from the same table the client sent, sending the cheap
-- shop key with the expensive item id buys it at the cheap price.
local function probeTokenShop(shop, id)
	local before = snapshot()
	local res = call("TokenShop", "buy", shop, id)
	report(("TokenShop buy %s/%s"):format(tostring(shop), tostring(id)), res)
	local changes = diff(before, snapshot())
	for _, line in ipairs(changes) do
		say("  " .. line)
	end
end

-- ===== 7. claim / code replay =====
local function probeClaims(code)
	report("Claim", call("Claim"))
	if code then
		report("Code " .. code, call("Code", code))
	end
end

-- ===== 8. speed (client-authoritative setting) =====
local function probeSpeed()
	local fired = fire("Setting", "speed", 120)
	say("[info] Setting(speed,120) fired=" .. tostring(fired))
end

-- ===== 9. what passes the client already thinks it owns =====
local function probePasses()
	local list = type(data) == "table" and data.passes or nil
	say("[info] client pass list: " .. (type(list) == "table" and table.concat({ table.unpack(list, 1, math.min(#list, 20)) }, ",") or "no data yet"))
	local ok, pid = pcall(function()
		return game.GameId
	end)
	say("[info] GameId=" .. tostring(ok and pid or "?"))
end

-- ===== run =====
say("===== dupe probe — Anime Pixel Legends =====")
task.wait(1)
probeAdmin()
probePasses()
probeAuction()

local eggKey = nil
if type(data) == "table" and type(data.eggs) == "table" then
	for key in pairs(data.eggs) do
		eggKey = key
		break
	end
end

if not DRY_RUN then
	probeTestPurchase()
	if eggKey then
		probeGift(eggKey)
		probeTrade(eggKey, 99)
	end
	probeSpeed()
end

say("===== done. copy the lines above =====")
_G.APEDupeProbe = {
	call = call,
	fire = fire,
	gift = probeGift,
	trade = probeTrade,
	tokenShop = probeTokenShop,
	claims = probeClaims,
	testPurchase = probeTestPurchase,
	snapshot = snapshot,
}
say("[info] _G.APEDupeProbe.gift('egg_key'), .trade('egg_key', 99), .tokenShop(shop, id)")
