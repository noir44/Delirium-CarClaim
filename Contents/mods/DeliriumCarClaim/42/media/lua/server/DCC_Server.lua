-- Delirium CarClaim - the server side: claims, access lists, the login timer
-- and the one-time import of VehicleClaimWG claims.
--
-- The client only asks; the server checks distance, rights and limits and
-- changes the state, then sends the whole table to every client.
--
-- media/lua/server/ is also executed by connected clients, hence the guard
-- (see E:\mods\CLAUDE.md).

if isClient() then return end

require "DCC_Shared"

local M = DelCarClaim
local MODULE = M.MODULE
local STATE_KEY = M.STATE_KEY
-- Last time each player was online (os.time() of the server). Server only:
-- never transmitted, never compared with a client's clock.
local SEEN_KEY = "DelCarClaim_Seen"
local DAY = 24 * 60 * 60

local Commands = {}

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function log(msg)
	print("[DelCarClaim] " .. msg)
	writeLog("DelCarClaim", msg)
end

local function now()
	return math.floor(os.time())
end

local function state()
	local s = ModData.getOrCreate(STATE_KEY)
	if type(s.cars) ~= "table" then s.cars = {} end
	return s
end

local function seen()
	return ModData.getOrCreate(SEEN_KEY)
end

local function transmit()
	ModData.transmit(STATE_KEY)
end

-- The client turns the key into text in its own language.
local function notify(player, key, arg1, arg2)
	sendServerCommand(player, MODULE, "notify", { key = key, arg1 = arg1, arg2 = arg2 })
end

local function whose(entry)
	if entry.hall then return "hall " .. tostring(entry.hall) end
	return tostring(entry.owner)
end

local function describe(uid, entry)
	return string.format("%s %s (%s) at %s,%s", uid, tostring(entry.name), whose(entry), tostring(entry.x), tostring(entry.y))
end

-- A fresh id for a car claimed for the first time. Time plus a random part,
-- not a counter: a car saved with its id after the last world save would
-- otherwise share it with the next one claimed after a rollback.
local function newUid(s)
	for _ = 1, 20 do
		local uid = string.format("DCC-%.0f-%04d", os.time(), ZombRand(10000))
		if not s.cars[uid] then return uid end
	end
	return nil
end

local function vehicleFromArgs(args)
	local id = tonumber(args.vehicle)
	if not id then return nil end
	return getVehicleById(id)
end

local function near(player, vehicle)
	local dx = player:getX() - vehicle:getX()
	local dy = player:getY() - vehicle:getY()
	return dx * dx + dy * dy <= M.CLAIM_DISTANCE * M.CLAIM_DISTANCE
end

local function remember(entry, vehicle)
	entry.name = vehicle:getScript():getName()
	entry.x = math.floor(vehicle:getX())
	entry.y = math.floor(vehicle:getY())
	entry.z = math.floor(vehicle:getZ())
end

local function entryFromArgs(args)
	if type(args.uid) ~= "string" then return nil, nil end
	return state().cars[args.uid], args.uid
end

-- ---------------------------------------------------------------------------
-- The login timer
-- ---------------------------------------------------------------------------

local function onlinePlayers()
	local out = {}
	local players = getOnlinePlayers()
	if not players then return out end
	for i = 0, players:size() - 1 do
		local player = players:get(i)
		if player then table.insert(out, player) end
	end
	return out
end

local function touchOnline()
	local sn = seen()
	local t = now()
	for _, player in ipairs(onlinePlayers()) do
		sn[player:getUsername()] = t
	end
end
Events.EveryOneMinute.Add(touchOnline)

-- Last login of a player. Someone the mod has never seen (it was just
-- installed, or they have not logged in since) starts counting now.
local function lastSeen(sn, username, t)
	if not username then return nil end
	local value = tonumber(sn[username])
	if not value then
		sn[username] = t
		return t
	end
	return value
end

-- Latest login of the head and staff of an organization; nil if it has none.
local function hallLastSeen(sn, hall, t)
	local best = lastSeen(sn, hall.mayor, t)
	if type(hall.staff) == "table" then
		for username, _ in pairs(hall.staff) do
			local value = lastSeen(sn, username, t)
			if value and (not best or value > best) then best = value end
		end
	end
	return best
end

-- Why a claim ends now, or nil.
local function expiry(entry, econ, sn, t, days)
	if entry.hall then
		-- The Economy state not loaded yet: say nothing about its halls.
		if not econ or type(econ.halls) ~= "table" then return nil end
		local hall = econ.halls[entry.hall]
		if not hall then return "organization deleted" end
		if days <= 0 then return nil end
		local last = hallLastSeen(sn, hall, t)
		if last and t - last > days * DAY then
			return string.format("nobody of the organization online for %.1f days", (t - last) / DAY)
		end
		return nil
	end
	if days <= 0 or not entry.owner then return nil end
	local last = lastSeen(sn, entry.owner, t)
	if t - last > days * DAY then
		return string.format("owner offline for %.1f days", (t - last) / DAY)
	end
	return nil
end

local function checkExpiry()
	local s = state()
	local econ = DelEcon.getState()
	local sn = seen()
	local t = now()
	local days = M.inactivityDays()
	local gone = {}
	for uid, entry in pairs(s.cars) do
		local reason = expiry(entry, econ, sn, t, days)
		if reason then table.insert(gone, { uid = uid, reason = reason }) end
	end
	for _, item in ipairs(gone) do
		log("Released " .. describe(item.uid, s.cars[item.uid]) .. ": " .. item.reason)
		s.cars[item.uid] = nil
	end
	return #gone > 0
end

-- ---------------------------------------------------------------------------
-- Loaded cars: position for the lists, wrecks, VehicleClaimWG leftovers
-- ---------------------------------------------------------------------------

-- A car imported from VehicleClaimWG, seen for the first time: that mod kept
-- the owner and the access list on the car, the list it saved was only a
-- copy. The car decides: free there means free here, its owner and access
-- list are taken over. Done once per car (the wg flag goes).
local function adoptOld(uid, entry, vehicle)
	local data = vehicle:getModData()
	local owner = M.oldOwnerOnCar(vehicle)
	entry.wg = nil
	if not owner then return "free in VehicleClaimWG" end
	if owner ~= entry.owner then
		log(string.format("Import %s: owner %s -> %s (as on the car)", uid, tostring(entry.owner), owner))
		entry.owner = owner
	end
	entry.allowed = entry.allowed or {}
	if type(data.allowed) == "table" then
		for _, name in pairs(data.allowed) do
			if type(name) == "string" and name ~= "" then entry.allowed[name] = true end
		end
	end
	return nil
end

-- getCell():getVehicles() is a java.util.Set: toArray() + ipairs
-- (see claude/Delirium-Zones-Vehicles.md). full: every claimed car (hourly:
-- positions, wrecks); otherwise only imported claims not compared with their
-- car yet (every minute).
local function scanLoaded(full)
	local cell = getCell()
	local set = cell and cell:getVehicles()
	if not set then return false end
	local s = state()
	local changed = false
	for _, vehicle in ipairs(set:toArray()) do
		local entry, uid = M.entryOf(s, vehicle)
		if entry and (full or entry.wg) then
			local reason = nil
			if entry.wg then
				reason = adoptOld(uid, entry, vehicle)
				changed = true
			end
			if not reason and M.isWreck(vehicle) then reason = "wreck" end
			if reason then
				log("Released " .. describe(uid, entry) .. ": " .. reason)
				s.cars[uid] = nil
				changed = true
			else
				local x, y = math.floor(vehicle:getX()), math.floor(vehicle:getY())
				if x ~= entry.x or y ~= entry.y then
					remember(entry, vehicle)
					changed = true
				end
			end
		end
	end
	return changed
end

local function everyHour()
	local changed = checkExpiry()
	if scanLoaded(true) then changed = true end
	if changed then transmit() end
end
Events.EveryHours.Add(everyHour)

-- An imported claim names the owner from VehicleClaimWG's saved list, which
-- could be stale; the car is the truth. Compared as soon as the car is loaded,
-- not at the next game hour: until then its real owner was locked out
-- (2026-11-07, NikaiTin, three real minutes). Nothing to do once every
-- imported claim has been compared.
local function hasUnchecked()
	for _, entry in pairs(state().cars) do
		if entry.wg then return true end
	end
	return false
end

local function everyMinute()
	if hasUnchecked() and scanLoaded(false) then transmit() end
end
Events.EveryOneMinute.Add(everyMinute)

-- ---------------------------------------------------------------------------
-- Import from VehicleClaimWG (once). Its global ModData stays in the save
-- after the mod is switched off. Claims it was about to drop (its pending
-- list) are skipped; the access lists come later, from the cars themselves.
-- Everybody's timer starts at the import.
-- ---------------------------------------------------------------------------

local function importOld(s)
	if s.imported then return end
	s.imported = true
	local old = ModData.get("VehicleClaimWG_List")
	if type(old) ~= "table" then
		log("Import: no VehicleClaimWG claims in this save")
		return
	end
	local pending = ModData.get("VehicleClaimWG_PendingUnclaims")
	if type(pending) ~= "table" then pending = {} end
	local count, skipped = 0, 0
	for user, list in pairs(old) do
		if type(list) == "table" then
			for id, row in pairs(list) do
				local uid = tostring(id)
				if string.sub(uid, 1, 3) ~= "WG-" or pending[uid] or s.cars[uid] then
					skipped = skipped + 1
				else
					row = type(row) == "table" and row or {}
					s.cars[uid] = { owner = tostring(user), by = tostring(user), allowed = {}, name = row.name or "?",
						x = tonumber(row.x), y = tonumber(row.y), z = tonumber(row.z), wg = true }
					count = count + 1
				end
			end
		end
	end
	log(string.format("Import: %d claims taken over from VehicleClaimWG, %d skipped", count, skipped))
end

local function onInitGlobalModData()
	local s = state()
	importOld(s)
	-- Clients cannot see server functions: tell them whether places can be
	-- paid for (Economy builds before accountToHall cannot).
	s.feeApi = DelEcon.accountToHall ~= nil
	if not s.feeApi then log("Delirium Economy has no accountToHall: paid places are not sold") end
	-- B42 ids may come with a leading backslash ("\VehicleClaimWG").
	local mods = getActivatedMods()
	for i = 0, mods:size() - 1 do
		if string.find(tostring(mods:get(i)), "VehicleClaimWG", 1, true) then
			log("WARNING: VehicleClaimWG is enabled too - switch it off, the two mods lock cars differently")
		end
	end
end
Events.OnInitGlobalModData.Add(onInitGlobalModData)

-- Delirium Economy calls this when an organization is deleted (the hourly
-- check would catch it too, this is just sooner).
DelEcon.hallDeletedHooks = DelEcon.hallDeletedHooks or {}
table.insert(DelEcon.hallDeletedHooks, function(hallId)
	local s = state()
	local gone = {}
	for uid, entry in pairs(s.cars) do
		if entry.hall == hallId then table.insert(gone, uid) end
	end
	for _, uid in ipairs(gone) do
		log("Released " .. describe(uid, s.cars[uid]) .. ": organization deleted")
		s.cars[uid] = nil
	end
	if s.feeHall == hallId then
		-- Places stop being sold; the bought ones are not charged until the
		-- admin picks another organization.
		log("Fee organization " .. tostring(hallId) .. " deleted: paid places are not charged")
		s.feeHall = nil
		table.insert(gone, "fee")
	end
	if #gone > 0 then transmit() end
end)

-- ---------------------------------------------------------------------------
-- Paid places. MaxCars personal cars are free; up to MaxSlots more places
-- are bought one by one, SlotPrice each per game month, to the treasury of
-- the organization the admin chose (feeHall). The first month is paid at
-- once, then on every 1st of a game month. A place that cannot be paid goes
-- into debt: no new claims, the debt is taken from the account as soon as it
-- has the money, and a debt still there at the next billing takes the places
-- away (the newest cars over the limit lose their claim). Decided with the
-- user 2026-11-25.
-- ---------------------------------------------------------------------------

local function monthKey()
	local gt = getGameTime()
	return gt:getYear() * 12 + gt:getMonth()
end

local function onlinePlayer(username)
	for _, player in ipairs(onlinePlayers()) do
		if player:getUsername() == username then return player end
	end
	return nil
end

local function slotRecord(s, username)
	if type(s.slots) ~= "table" then s.slots = {} end
	local record = s.slots[username]
	if type(record) ~= "table" then
		record = { paid = 0, owed = 0 }
		s.slots[username] = record
	end
	return record
end

local function dropEmpty(s, username)
	local record = s.slots and s.slots[username]
	if record and (record.paid or 0) <= 0 and (record.owed or 0) <= 0 then s.slots[username] = nil end
end

-- One place for one month, from the player's account to the fee
-- organization. Free places (SlotPrice 0) always succeed.
local function takeFee(s, username, price)
	if price <= 0 then return true end
	local hallId = M.feeHall(s)
	if not hallId or not DelEcon.accountToHall then return false end
	return DelEcon.accountToHall(username, hallId, price, "CarClaim") == true
end

-- More personal cars than places: the newest claims go first (imported ones
-- have no time and count as the oldest).
local function releaseOver(s, username)
	local own = {}
	for uid, entry in pairs(s.cars) do
		if not entry.hall and entry.owner == username then table.insert(own, { uid = uid, at = entry.at or 0 }) end
	end
	table.sort(own, function(a, b)
		if a.at ~= b.at then return a.at > b.at end
		return a.uid > b.uid
	end)
	local over = #own - M.limitOf(s, username)
	local released = 0
	for i = 1, over do
		local uid = own[i].uid
		log("Released " .. describe(uid, s.cars[uid]) .. ": paid place lost")
		s.cars[uid] = nil
		released = released + 1
	end
	return released
end

-- One game month for one player: an old debt takes its places away, then
-- every place left is charged.
local function billPlayer(s, username, record, price, hasFee)
	local player = onlinePlayer(username)
	if (record.owed or 0) > 0 then
		local lost = math.min(record.owed, record.paid or 0)
		record.paid = (record.paid or 0) - lost
		record.owed = 0
		local released = releaseOver(s, username)
		log(string.format("Slots: %s lost %d unpaid place(s), %d car(s) released", username, lost, released))
		if player then notify(player, "IGUI_DelCarClaim_SlotsLost", lost, released) end
	end
	if (record.paid or 0) <= 0 or price <= 0 or not hasFee then return end
	local paid, owed = 0, 0
	for _ = 1, record.paid do
		if takeFee(s, username, price) then paid = paid + 1 else owed = owed + 1 end
	end
	record.owed = owed
	record.owedPrice = price
	log(string.format("Slots: %s paid %d place(s) x %s, %d unpaid", username, paid, Currency.format(price), owed))
	if player then
		if owed > 0 then
			notify(player, "IGUI_DelCarClaim_SlotDebt", Currency.format(owed * price))
		else
			notify(player, "IGUI_DelCarClaim_SlotCharged", Currency.format(paid * price))
		end
	end
end

local function billAll(s, months)
	if type(s.slots) ~= "table" then return end
	local price = M.slotPrice()
	local hasFee = price <= 0 or (M.feeHall(s) ~= nil and DelEcon.accountToHall ~= nil)
	if not hasFee then
		log("Billing: no fee organization (or Economy without accountToHall) - paid places not charged")
	end
	local names = {}
	for username in pairs(s.slots) do table.insert(names, username) end
	table.sort(names)
	for _ = 1, months do
		for _, username in ipairs(names) do
			local record = s.slots[username]
			if record then
				billPlayer(s, username, record, price, hasFee)
				dropEmpty(s, username)
			end
		end
	end
end

-- A debt is taken as soon as the account has the money, place by place.
local function collectDebts(s)
	local changed = false
	for username, record in pairs(s.slots or {}) do
		local price = record.owedPrice or 0
		local paid = 0
		while (record.owed or 0) > 0 and takeFee(s, username, price) do
			record.owed = record.owed - 1
			paid = paid + 1
		end
		if paid > 0 then
			changed = true
			log(string.format("Slots: %s paid the debt for %d place(s), %d still owed", username, paid, record.owed))
			local player = onlinePlayer(username)
			if player then notify(player, "IGUI_DelCarClaim_SlotDebtPaid", Currency.format(paid * price)) end
		end
	end
	return changed
end

local function slotsHour()
	local s = state()
	local changed = collectDebts(s)
	local current = monthKey()
	if s.lastMonth == nil then
		s.lastMonth = current
	elseif current > s.lastMonth then
		-- One month normally; more only if the admin moved the clock.
		local months = math.min(current - s.lastMonth, 12)
		s.lastMonth = current
		billAll(s, months)
		changed = true
	end
	if changed then transmit() end
end
Events.EveryHours.Add(slotsHour)

-- ---------------------------------------------------------------------------
-- Commands
-- ---------------------------------------------------------------------------

-- args.vehicle = vehicle:getId(); args.hall = organization id for an
-- organization's car, absent for a personal one.
function Commands.claim(player, args)
	local vehicle = vehicleFromArgs(args)
	if not vehicle then
		notify(player, "IGUI_DelCarClaim_NotFound")
		return
	end
	if not near(player, vehicle) then
		notify(player, "IGUI_DelCarClaim_TooFar")
		return
	end
	if M.isWreck(vehicle) then
		notify(player, "IGUI_DelCarClaim_Wreck")
		return
	end
	local s = state()
	local username = player:getUsername()
	local existing, oldUid = M.entryOf(s, vehicle)
	if existing and existing.wg then
		local reason = adoptOld(oldUid, existing, vehicle)
		if reason then
			log("Released " .. describe(oldUid, existing) .. ": " .. reason)
			s.cars[oldUid] = nil
			existing = nil
		end
		transmit()
	end
	if existing then
		notify(player, "IGUI_DelCarClaim_AlreadyClaimed")
		return
	end

	local hallId = nil
	if args.hall ~= nil then
		hallId = tostring(args.hall)
		local hall = DelEcon.getHall(DelEcon.getState(), hallId)
		if not DelEcon.canManage(hall, player) then return end
		local limit = M.orgMaxCars()
		if M.countHall(s, hallId) >= limit then
			notify(player, "IGUI_DelCarClaim_OrgLimit", limit)
			return
		end
	else
		if M.inDebt(s, username) then
			notify(player, "IGUI_DelCarClaim_SlotDebtNoClaim", Currency.format(M.debtOf(s, username)))
			return
		end
		local limit = M.limitOf(s, username)
		if M.countOwner(s, username) >= limit then
			notify(player, "IGUI_DelCarClaim_Limit", limit)
			return
		end
	end

	local uid = M.vehicleUid(vehicle)
	if not uid then
		uid = newUid(s)
		if not uid then return end
		vehicle:getModData()[M.ID_KEY] = uid
		vehicle:transmitModData()
	end
	local entry = { by = username, allowed = {}, at = now() }
	if hallId then entry.hall = hallId else entry.owner = username end
	remember(entry, vehicle)
	s.cars[uid] = entry
	seen()[username] = now()
	log(string.format("Claim: %s by %s", describe(uid, entry), username))
	transmit()
	if hallId then
		notify(player, "IGUI_DelCarClaim_ClaimedOrg")
	else
		notify(player, "IGUI_DelCarClaim_Claimed")
	end
end

function Commands.release(player, args)
	local entry, uid = entryFromArgs(args)
	if not entry then
		notify(player, "IGUI_DelCarClaim_NotClaimed")
		return
	end
	if not M.canManage(entry, player) then return end
	log(string.format("Release: %s by %s", describe(uid, entry), player:getUsername()))
	state().cars[uid] = nil
	transmit()
	notify(player, "IGUI_DelCarClaim_Released")
end

function Commands.allow(player, args)
	local entry, uid = entryFromArgs(args)
	if not entry or not M.canEditAccess(entry, player) then return end
	local name = M.trim(args.name)
	if name == "" then return end
	if M.isAllowed(entry, name) then
		notify(player, "IGUI_DelCarClaim_AlreadyAllowed", name)
		return
	end
	if M.allowedCount(entry) >= M.MAX_ALLOWED then
		notify(player, "IGUI_DelCarClaim_AllowedFull", M.MAX_ALLOWED)
		return
	end
	entry.allowed = entry.allowed or {}
	entry.allowed[name] = true
	log(string.format("Allow: %s gets %s from %s", name, describe(uid, entry), player:getUsername()))
	transmit()
	notify(player, "IGUI_DelCarClaim_Allowed", name)
end

function Commands.deny(player, args)
	local entry, uid = entryFromArgs(args)
	if not entry or not M.canEditAccess(entry, player) then return end
	local name = M.trim(args.name)
	if not M.isAllowed(entry, name) then return end
	entry.allowed[name] = nil
	log(string.format("Deny: %s loses %s, by %s", name, describe(uid, entry), player:getUsername()))
	transmit()
	notify(player, "IGUI_DelCarClaim_Denied", name)
end

-- A paid place: the first month at once.
function Commands.buySlot(player, args)
	local s = state()
	local username = player:getUsername()
	if not M.slotsOnSale(s) then
		notify(player, "IGUI_DelCarClaim_SlotsOff")
		return
	end
	if M.inDebt(s, username) then
		notify(player, "IGUI_DelCarClaim_SlotDebtNoClaim", Currency.format(M.debtOf(s, username)))
		return
	end
	local max = M.maxSlots()
	if (M.slotsOf(s, username).paid or 0) >= max then
		notify(player, "IGUI_DelCarClaim_SlotMax", max)
		return
	end
	local price = M.slotPrice()
	if not takeFee(s, username, price) then
		notify(player, "IGUI_DelCarClaim_SlotNoMoney", Currency.format(price))
		return
	end
	local record = slotRecord(s, username)
	record.paid = (record.paid or 0) + 1
	log(string.format("Slots: %s bought a place for %s, now %d", username, Currency.format(price), record.paid))
	transmit()
	notify(player, "IGUI_DelCarClaim_SlotBought", M.limitOf(s, username))
end

-- Give a place back (no refund). An unpaid place goes first, its debt with
-- it. Only a place no car stands on.
function Commands.dropSlot(player, args)
	local s = state()
	local username = player:getUsername()
	if (M.slotsOf(s, username).paid or 0) <= 0 then return end
	if M.countOwner(s, username) > M.limitOf(s, username) - 1 then
		notify(player, "IGUI_DelCarClaim_SlotInUse")
		return
	end
	local record = slotRecord(s, username)
	record.paid = record.paid - 1
	if (record.owed or 0) > 0 then record.owed = record.owed - 1 end
	log(string.format("Slots: %s gave a place back, now %d", username, record.paid))
	dropEmpty(s, username)
	transmit()
	notify(player, "IGUI_DelCarClaim_SlotDropped", M.limitOf(s, username))
end

-- Admin: the organization places are paid to (args.hall; none stops the
-- sale).
function Commands.setFeeHall(player, args)
	if not M.isAdmin(player) then return end
	local s = state()
	local hallId = args.hall ~= nil and tostring(args.hall) or nil
	if hallId and not DelEcon.getHall(DelEcon.getState(), hallId) then return end
	s.feeHall = hallId
	log(string.format("Fee organization: %s by %s", tostring(hallId), player:getUsername()))
	transmit()
end

-- Admin list: days since each owner (or the most recent member of an
-- organization) was online, computed here - the client's clock is not ours.
function Commands.getSeen(player, args)
	if not M.isAdmin(player) then return end
	local s = state()
	local econ = DelEcon.getState()
	local sn = seen()
	local t = now()
	local rows = {}
	for uid, entry in pairs(s.cars) do
		local last
		if entry.hall then
			local hall = econ and type(econ.halls) == "table" and econ.halls[entry.hall]
			last = hall and hallLastSeen(sn, hall, t)
		else
			last = lastSeen(sn, entry.owner, t)
		end
		if last then rows[uid] = math.floor((t - last) / DAY * 10) / 10 end
	end
	sendServerCommand(player, MODULE, "seen", { rows = rows })
end

-- ---------------------------------------------------------------------------
-- Smashed windows of claimed cars, by people who may not use them: for
-- settling disputes (the client sends vehicle/smashWindow).
-- ---------------------------------------------------------------------------

local function onVehicleCommand(command, player, args)
	if command ~= "smashWindow" and command ~= "damageWindow" then return end
	local vehicle = args and getVehicleById(tonumber(args.vehicle) or -1)
	if not vehicle then return end
	local entry, uid = M.entryOf(state(), vehicle)
	if not entry or M.canUse(entry, player) then return end
	log(string.format("Window: %s smashed %s on %s", player:getUsername(), tostring(args.part), describe(uid, entry)))
end

local function onClientCommand(module, command, player, args)
	if module == "vehicle" then
		onVehicleCommand(command, player, args)
		return
	end
	if module ~= MODULE then return end
	local handler = Commands[command]
	if handler then handler(player, args or {}) end
end
Events.OnClientCommand.Add(onClientCommand)
