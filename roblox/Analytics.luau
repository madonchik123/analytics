--!strict
-- ServerStorage.Analytics — Game-agnostic drop-in server-only analytics module (edit config & allowlists below for your game).
-- 1:1 real-time mirror of Roblox Creator Hub Analytics (Overview, Engagement, Retention,
-- Monetization, Acquisition, Economy, Funnels, Custom, Performance/Errors + Game Stats).
-- Dual-sink: Roblox AnalyticsService + sharded DataStore (Analytics_v1 / _test_v1).
local AnalyticsService = game:GetService("AnalyticsService")
local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local LocalizationService = game:GetService("LocalizationService")
local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ScriptContext = game:GetService("ScriptContext")
local Stats = game:GetService("Stats")

local PROD_PLACE_IDS: { [number]: boolean } = {} -- Add your production PlaceIds here, e.g. [123456] = true
local SHARD_COUNT = 4
local FLUSH_INTERVAL_SEC = 60
local MAX_UNIQUE_PER_SHARD = 5000
local MAX_UNIQUE_PER_STEP = 2500
local MAX_LIVE_ITEMS = 35
local MAX_EVENTS_PER_PLAYER_MIN = 60
local MAX_CUSTOM_ROLLUPS = 250
local MAX_ERRORS_PER_SHARD = 25
local MAX_STR_LEN = 36
local MAX_RETRY = 3
local ENABLE_UI_REMOTE = true
local UI_MIN_INTERVAL_SEC = 0.5
local UI_MAX_PER_MIN = 12
local WRITE_IN_STUDIO = false
local DEBUG = false

local IS_STUDIO = RunService:IsStudio()
local IS_SERVER = RunService:IsServer()
local IS_HOTEL = workspace:FindFirstChild("Hotel") ~= nil
local PLACE_TAG = if IS_HOTEL then "hotel" else "lobby"
local IS_PROD = not IS_STUDIO and PROD_PLACE_IDS[game.PlaceId] == true
local STORE_NAME = if IS_PROD then "Analytics_v1" else "Analytics_test_v1"

local ALLOWED_CURRENCIES: { [string]: boolean } = { Tickets = true, Revives = true }
local ALLOWED_FUNNELS: { [string]: boolean } = {
	Onboarding = true, LobbyToMatch = true, ShiftLoop = true, Chapter1Arc = true,
	GuestService = true, HazardRecovery = true, MagpieShop = true, OutAndRevive = true,
}
local ALLOWED_EVENTS: { [string]: boolean } = {
	GuestOutcome = true, PlayerDown = true, ShiftEnd = true, MinigameResult = true,
	HazardOutcome = true, TeleportOutcome = true, ShopFailure = true,
	EndlessMilestone = true, LoreNoteRead = true,
}
local ALLOWED_UI_CODES: { [string]: boolean } = {
	shop_open = true, tab_skin = true, tab_tag = true, tab_fit = true, tab_pass = true, tab_pack = true,
	plat_pc = true, plat_mob = true, plat_tab = true, plat_con = true, plat_vr = true,
}
local PLATFORM_LABELS: { [string]: string } = {
	plat_pc = "Desktop", plat_mob = "Mobile", plat_tab = "Tablet", plat_con = "Console", plat_vr = "VR",
}
local ONBOARDING_STEPS: { [number]: string } = {
	[1] = "Lobby Joined", [2] = "Entered Elevator", [3] = "Elevator Departed",
	[4] = "First Interaction", [5] = "First Task Completed", [6] = "Shift 1 Completed",
}
local RETENTION_DAYS: { [number]: string } = { [0] = "d0", [1] = "d1", [3] = "d3", [7] = "d7", [14] = "d14", [30] = "d30" }
local FIELD_KEYS = {
	Enum.AnalyticsCustomFieldKeys.CustomField01,
	Enum.AnalyticsCustomFieldKeys.CustomField02,
	Enum.AnalyticsCustomFieldKeys.CustomField03,
}

local function dbg(...) if DEBUG then print("[Analytics]", ...) end end
local function sanitizeStr(v: any, maxLen: number?): string
	local s = tostring(v or ""):gsub("[%c|]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
	local limit = maxLen or MAX_STR_LEN
	return if #s > limit then s:sub(1, limit) else s
end
local function sanitizeNum(v: any, fallback: number?): number
	local n = tonumber(v)
	return if (not n or n ~= n or n == math.huge or n == -math.huge) then (fallback or 0) else n
end
local function fnv1a32(input: string): number
	local h = 2166136261
	for i = 1, #input do
		h = bit32.bxor(h, string.byte(input, i))
		local lo, hi = bit32.band(h, 0xFFFF), bit32.rshift(h, 16)
		h = (lo * 16777619 + ((hi * 16777619) % 65536) * 65536) % 4294967296
	end
	return h
end
local function hash32Base36(input: string): string
	local h, chars = fnv1a32(input), "0123456789abcdefghijklmnopqrstuvwxyz"
	if h == 0 then return "0" end
	local out = {}
	while h > 0 do
		local rem = (h % 36) + 1
		table.insert(out, 1, chars:sub(rem, rem))
		h = math.floor(h / 36)
	end
	return table.concat(out)
end
local function userHash(p: any): string
	local uid = if typeof(p) == "Instance" and p:IsA("Player") then tostring(p.UserId) else tostring(p or "0")
	return hash32Base36("rbx:" .. uid)
end
local function utcDay(ts: number?): string return os.date("!%Y-%m-%d", ts or os.time()) :: string end
local function utcMidnight(ts: number): number local t = os.date("!*t", ts) :: any return os.time({ year = t.year, month = t.month, day = t.day, hour = 0 }) end
local function utcHour(ts: number?): string return tostring(tonumber(os.date("!%H", ts or os.time())) or 0) end
local function isGuidLike(s: any): boolean
	return type(s) == "string" and #s >= 8 and #s <= 64 and s:match("^[%w%-_]+$") ~= nil
end
local function accountAgeBucket(days: number): string
	if days < 30 then return "<30d" elseif days < 180 then return "1-6m"
	elseif days < 365 then return "6-12m" elseif days < 1095 then return "1-3y" else return "3y+" end
end
local function normLocale(loc: any): string
	local s = string.lower(tostring(loc or "")):gsub("[^%a%-]", "")
	local lang = s:match("^(%a%a)")
	return if lang then string.upper(lang) else "Unknown"
end
local function sessionBucket(sec: number): string
	if sec < 60 then return "<1m" elseif sec < 300 then return "1-5m" elseif sec < 900 then return "5-15m"
	elseif sec < 1800 then return "15-30m" elseif sec < 3600 then return "30-60m" else return "60m+" end
end
local function toRobloxFields(fields: any): { [string]: string }?
	if type(fields) ~= "table" then return nil end
	local out: { [string]: string }, n = {}, 0
	if #fields > 0 then
		for i = 1, math.min(#fields, 3) do
			local v = sanitizeStr(fields[i], 48)
			if v ~= "" then n += 1 out[FIELD_KEYS[n].Name] = v end
		end
	else
		local keys = {}
		for k in fields do table.insert(keys, tostring(k)) end
		table.sort(keys)
		for i = 1, math.min(#keys, 3) do
			local k, v = sanitizeStr(keys[i], 18), sanitizeStr(fields[keys[i]], 28)
			if k ~= "" and v ~= "" then n += 1 out[FIELD_KEYS[n].Name] = k .. " - " .. v end
		end
	end
	return if n > 0 then out else nil
end
local function fieldArray(fields: any): { string }
	local out: { string } = {}
	if type(fields) ~= "table" then return out end
	if #fields > 0 then
		for i = 1, math.min(#fields, 3) do table.insert(out, sanitizeStr(fields[i], 28)) end
	else
		local keys = {}
		for k in fields do table.insert(keys, tostring(k)) end
		table.sort(keys)
		for i = 1, math.min(#keys, 3) do table.insert(out, sanitizeStr(keys[i], 14) .. "=" .. sanitizeStr(fields[keys[i]], 20)) end
	end
	return out
end

local analyticsStore: DataStore? = nil
local function getStore(): DataStore?
	if analyticsStore then return analyticsStore end
	if not IS_SERVER or (IS_STUDIO and not WRITE_IN_STUDIO) or game.GameId == 0 then return nil end
	local ok, ds = pcall(function() return DataStoreService:GetDataStore(STORE_NAME) end)
	if ok and ds then analyticsStore = ds return ds end
	warn("[Analytics] DataStore unavailable:", ds)
	return nil
end

local JOB_TAG = if game.JobId ~= "" then game.JobId:gsub("[^%w]", ""):sub(1, 8) else ("st" .. tostring(game.PlaceId):sub(-6))
local SHARD = fnv1a32(if game.JobId ~= "" then game.JobId else tostring(game.PlaceId) .. ":studio") % SHARD_COUNT
local serverRunId: string = HttpService:GenerateGUID(false)
local funnelSessions: { [string]: { [Player]: string } } = {}
local onboardingDone: { [Player]: { [number]: boolean } } = {}
local funnelStepDone: { [string]: { [Player]: { [number]: boolean } } } = {}
local playerRate: { [Player]: { win: number, n: number } } = {}
local uiRate: { [Player]: { last: number, win: number, n: number } } = {}
local shopTabsSeen: { [Player]: { [string]: boolean } } = {}
local platSent: { [Player]: boolean } = {}
local sessionStartTs: { [Player]: number } = {}
local sessionEnded: { [Player]: boolean } = {}
local teleportingOut: { [Player]: boolean } = {}
local playerJoinedLogged: { [Player]: boolean } = {}
local productPriceCache: { [string]: number } = {}
local fpsSamples: { number } = {}

type Delta = {
	day: string, u: { [string]: boolean }, un: { [string]: boolean }, ur: { [string]: boolean },
	pl: { [string]: number }, hr: { [string]: number }, hc: { [string]: { [string]: boolean } },
	pccu: { [string]: number }, cnt: { [string]: number },
	ses: { n: number, s: number, mn: number, mx: number, b: { [string]: number } },
	plat: { [string]: { [string]: boolean } }, ctry: { [string]: { [string]: boolean } },
	loc: { [string]: { [string]: boolean } }, age: { [string]: { [string]: boolean } },
	prem: { [string]: boolean },
	acq: { [string]: { [string]: boolean } },
	coh: { [string]: { [string]: { [string]: boolean } } },
	rev: { robux: number, gp: number, dp: number, tx: number, pu: { [string]: boolean }, skus: { [string]: { n: number, r: number, k: string, u: { [string]: boolean } } } },
	perf: { fpsS: number, fpsN: number, memS: number, memN: number, pingS: number, pingN: number },
	errs: { [string]: { msg: string, n: number, t: number, p: string } },
	dur: { [string]: { n: number, s: number, mn: number, mx: number } },
	econ: { [string]: { ["in"]: number, out: number, src: { [string]: number }, sink: { [string]: number }, srcN: number, sinkN: number, balS: number, balN: number, u: { [string]: boolean } } },
	fun: { [string]: { [string]: { n: number, u: { [string]: boolean }, name: string } } },
	gst: { [string]: { sv: number, rg: number, dn: number, t: number } }, dth: { [string]: number },
	mg: { [string]: { ok: number, miss: number, burn: number, t: number } },
	hz: { [string]: { start: number, ok: number, fail: number, t: number } },
	tp: { [string]: number },
	ev: { [string]: { n: number, s: number, mn: number, mx: number, u: { [string]: boolean }, name: string, f: { string } } },
	dirty: boolean,
}
local function newDelta(day: string): Delta
	return {
		day = day, u = {}, un = {}, ur = {}, pl = {}, hr = {}, hc = {}, pccu = {}, cnt = {},
		ses = { n = 0, s = 0, mn = 0, mx = 0, b = {} },
		plat = {}, ctry = {}, loc = {}, age = {}, prem = {}, acq = {}, coh = {},
		rev = { robux = 0, gp = 0, dp = 0, tx = 0, pu = {}, skus = {} },
		perf = { fpsS = 0, fpsN = 0, memS = 0, memN = 0, pingS = 0, pingN = 0 },
		errs = {}, dur = {}, econ = {}, fun = {}, gst = {}, dth = {}, mg = {}, hz = {}, tp = {}, ev = {}, dirty = false,
	}
end

local currentDelta: Delta = newDelta(utcDay())
local liveQueue: { { t: number, p: string, k: string, m: string, u: string? } } = {}
local flushing, busyCount = false, 0
local flushDelta: (delta: Delta, liveSnap: { any }?) -> ()

local function ensureDeltaDay(): Delta
	local today = utcDay()
	if currentDelta.day ~= today then
		local stale = currentDelta
		currentDelta = newDelta(today)
		if stale.dirty then task.spawn(flushDelta, stale, nil) end
	end
	return currentDelta
end
local function allowPlayerEvent(p: Player?): boolean
	if not p then return true end
	local now, r = os.clock(), playerRate[p]
	if not r or now - r.win >= 60 then playerRate[p] = { win = now, n = 1 } return true end
	if r.n >= MAX_EVENTS_PER_PLAYER_MIN then return false end
	r.n += 1
	return true
end
local function touchUser(d: Delta, h: string, isNew: boolean?)
	d.u[h] = true
	if isNew == true then d.un[h] = true elseif isNew == false then d.ur[h] = true end
	local hr = utcHour()
	d.hr[hr] = (d.hr[hr] or 0) + 1
	d.hc[hr] = d.hc[hr] or {}
	d.hc[hr][h] = true
	local ccu = #Players:GetPlayers()
	if ccu > (d.pccu[hr] or 0) then d.pccu[hr] = ccu end
	d.dirty = true
end
local function addToSetMap(map: { [string]: { [string]: boolean } }, key: string, h: string)
	if key == "" then return end
	local s = map[key]
	if not s then s = {} map[key] = s end
	s[h] = true
end
local function addCnt(d: Delta, k: string, n: number?)
	local amt = sanitizeNum(n, 1)
	if amt ~= 0 then d.cnt[k] = (d.cnt[k] or 0) + amt d.dirty = true end
end
local function addDur(d: Delta, k: string, value: number)
	local v = sanitizeNum(value, 0)
	if v < 0 then return end
	local b = d.dur[k]
	if not b then d.dur[k] = { n = 1, s = v, mn = v, mx = v }
	else b.n += 1 b.s += v if v < b.mn then b.mn = v end if v > b.mx then b.mx = v end end
	d.dirty = true
end
local function pushLive(kind: string, message: string, p: Player?)
	table.insert(liveQueue, { t = os.time(), p = PLACE_TAG, k = sanitizeStr(kind, 16), m = sanitizeStr(message, 100), u = if p then userHash(p) else nil })
	if #liveQueue > MAX_LIVE_ITEMS then table.remove(liveQueue, 1) end
	currentDelta.dirty = true
end
local function mergeHashList(existing: any, additions: { [string]: boolean }, cap: number): { string }
	local out: { string }, seen: { [string]: boolean } = {}, {}
	if type(existing) == "table" then
		for _, h in ipairs(existing) do
			if type(h) == "string" and not seen[h] then
				seen[h] = true table.insert(out, h)
				if #out >= cap then return out end
			end
		end
	end
	for h in pairs(additions) do
		if not seen[h] then
			seen[h] = true table.insert(out, h)
			if #out >= cap then break end
		end
	end
	return out
end
local function addMap(dst: any, src: any)
	dst = if type(dst) == "table" then dst else {}
	for k, v in pairs(src) do dst[k] = (tonumber(dst[k]) or 0) + v end
	return dst
end
local function mergeSetMap(dst: any, src: { [string]: { [string]: boolean } }, cap: number)
	dst = if type(dst) == "table" then dst else {}
	for k, set in pairs(src) do dst[k] = mergeHashList(dst[k], set, cap) end
	return dst
end
local function mergeDeltaIntoDoc(old: any, delta: Delta): { [string]: any }
	local doc = if type(old) == "table" then old else {}
	doc.v, doc.day, doc.shard, doc.env, doc.updatedAt = 2, delta.day, SHARD, (if IS_PROD then "prod" else "test"), os.time()
	doc.u = mergeHashList(doc.u, delta.u, MAX_UNIQUE_PER_SHARD)
	if next(delta.un) then doc.un = mergeHashList(doc.un, delta.un, MAX_UNIQUE_PER_SHARD) end
	if next(delta.ur) then doc.ur = mergeHashList(doc.ur, delta.ur, MAX_UNIQUE_PER_SHARD) end
	doc.pl, doc.hr, doc.cnt, doc.dth, doc.tp = addMap(doc.pl, delta.pl), addMap(doc.hr, delta.hr), addMap(doc.cnt, delta.cnt), addMap(doc.dth, delta.dth), addMap(doc.tp, delta.tp)
	doc.hc = mergeSetMap(doc.hc, delta.hc, 2500)
	doc.pccu = if type(doc.pccu) == "table" then doc.pccu else {}
	for hr, v in pairs(delta.pccu) do doc.pccu[hr] = math.max(tonumber(doc.pccu[hr]) or 0, v) end
	doc.plat = mergeSetMap(doc.plat, delta.plat, 2500)
	doc.ctry = mergeSetMap(doc.ctry, delta.ctry, 2000)
	doc.loc = mergeSetMap(doc.loc, delta.loc, 2000)
	doc.age = mergeSetMap(doc.age, delta.age, 2500)
	if next(delta.prem) then doc.prem = mergeHashList(doc.prem, delta.prem, MAX_UNIQUE_PER_SHARD) end
	doc.acq = mergeSetMap(doc.acq, delta.acq, 3000)
	-- Retention cohorts: cohortDay -> { d0=[hashes], d1=[hashes], ... }
	doc.coh = if type(doc.coh) == "table" then doc.coh else {}
	for cDay, buckets in pairs(delta.coh) do
		doc.coh[cDay] = mergeSetMap(doc.coh[cDay], buckets, 2000)
	end
	-- Session time stats + histogram buckets
	local ds = if type(doc.ses) == "table" then doc.ses else { n = 0, s = 0, mn = 0, mx = 0, b = {} }
	ds.n = (tonumber(ds.n) or 0) + delta.ses.n
	ds.s = (tonumber(ds.s) or 0) + delta.ses.s
	if delta.ses.n > 0 then
		ds.mn = if (tonumber(ds.mn) or 0) > 0 then math.min(tonumber(ds.mn) or delta.ses.mn, delta.ses.mn) else delta.ses.mn
		ds.mx = math.max(tonumber(ds.mx) or 0, delta.ses.mx)
	end
	ds.b = addMap(ds.b, delta.ses.b)
	doc.ses = ds
	-- Monetization / Robux Revenue
	local rv = if type(doc.rev) == "table" then doc.rev else { robux = 0, gp = 0, dp = 0, tx = 0, pu = {}, skus = {} }
	rv.robux = (tonumber(rv.robux) or 0) + delta.rev.robux
	rv.gp = (tonumber(rv.gp) or 0) + delta.rev.gp
	rv.dp = (tonumber(rv.dp) or 0) + delta.rev.dp
	rv.tx = (tonumber(rv.tx) or 0) + delta.rev.tx
	rv.pu = mergeHashList(rv.pu, delta.rev.pu, 3000)
	rv.skus = if type(rv.skus) == "table" then rv.skus else {}
	for sku, info in pairs(delta.rev.skus) do
		local c = if type(rv.skus[sku]) == "table" then rv.skus[sku] else { n = 0, r = 0, k = info.k, u = {} }
		c.n, c.r, c.k, c.u = (tonumber(c.n) or 0) + info.n, (tonumber(c.r) or 0) + info.r, info.k or c.k, mergeHashList(c.u, info.u, 1500)
		rv.skus[sku] = c
	end
	doc.rev = rv
	-- Performance samples
	local pf = if type(doc.perf) == "table" then doc.perf else { fpsS = 0, fpsN = 0, memS = 0, memN = 0, pingS = 0, pingN = 0 }
	for _, k in ipairs({ "fpsS", "fpsN", "memS", "memN", "pingS", "pingN" }) do pf[k] = (tonumber(pf[k]) or 0) + delta.perf[k] end
	doc.perf = pf
	-- Error report (deduped by hash signature, capped)
	doc.errs = if type(doc.errs) == "table" then doc.errs else {}
	local errN = 0 for _ in pairs(doc.errs) do errN += 1 end
	for sig, e in pairs(delta.errs) do
		local c = doc.errs[sig]
		if type(c) == "table" then c.n, c.t = (tonumber(c.n) or 0) + e.n, math.max(tonumber(c.t) or 0, e.t)
		elseif errN < MAX_ERRORS_PER_SHARD then doc.errs[sig] = { msg = e.msg, n = e.n, t = e.t, p = e.p } errN += 1 end
	end
	-- Durations, Economy, Funnels, Guests, Minigames, Hazards, Custom Events
	doc.dur = if type(doc.dur) == "table" then doc.dur else {}
	for k, b in pairs(delta.dur) do
		local c = doc.dur[k]
		if type(c) ~= "table" then doc.dur[k] = { n = b.n, s = b.s, mn = b.mn, mx = b.mx }
		else c.n = (tonumber(c.n) or 0) + b.n c.s = (tonumber(c.s) or 0) + b.s c.mn = math.min(tonumber(c.mn) or b.mn, b.mn) c.mx = math.max(tonumber(c.mx) or b.mx, b.mx) end
	end
	doc.econ = if type(doc.econ) == "table" then doc.econ else {}
	for cur, e in pairs(delta.econ) do
		local c = if type(doc.econ[cur]) == "table" then doc.econ[cur] else { ["in"] = 0, out = 0, src = {}, sink = {}, srcN = 0, sinkN = 0, balS = 0, balN = 0, u = {} }
		c["in"], c.out = (tonumber(c["in"]) or 0) + e["in"], (tonumber(c.out) or 0) + e.out
		c.srcN, c.sinkN = (tonumber(c.srcN) or 0) + e.srcN, (tonumber(c.sinkN) or 0) + e.sinkN
		c.balS, c.balN = (tonumber(c.balS) or 0) + e.balS, (tonumber(c.balN) or 0) + e.balN
		c.src, c.sink = addMap(c.src, e.src), addMap(c.sink, e.sink)
		c.u = mergeHashList(c.u, e.u, 3000)
		doc.econ[cur] = c
	end
	doc.fun = if type(doc.fun) == "table" then doc.fun else {}
	for fname, steps in pairs(delta.fun) do
		local f = if type(doc.fun[fname]) == "table" then doc.fun[fname] else {}
		doc.fun[fname] = f
		for sk, s in pairs(steps) do
			local st = if type(f[sk]) == "table" then f[sk] else { n = 0, u = {}, name = s.name }
			f[sk], st.n, st.name, st.u = st, (tonumber(st.n) or 0) + s.n, s.name or st.name, mergeHashList(st.u, s.u, MAX_UNIQUE_PER_STEP)
		end
	end
	doc.gst = if type(doc.gst) == "table" then doc.gst else {}
	for gid, g in pairs(delta.gst) do
		local c = if type(doc.gst[gid]) == "table" then doc.gst[gid] else { sv = 0, rg = 0, dn = 0, t = 0 }
		doc.gst[gid], c.sv, c.rg, c.dn, c.t = c, (tonumber(c.sv) or 0) + g.sv, (tonumber(c.rg) or 0) + g.rg, (tonumber(c.dn) or 0) + g.dn, (tonumber(c.t) or 0) + g.t
	end
	doc.mg = if type(doc.mg) == "table" then doc.mg else {}
	for k, m in pairs(delta.mg) do
		local c = if type(doc.mg[k]) == "table" then doc.mg[k] else { ok = 0, miss = 0, burn = 0, t = 0 }
		doc.mg[k], c.ok, c.miss, c.burn, c.t = c, (tonumber(c.ok) or 0) + m.ok, (tonumber(c.miss) or 0) + m.miss, (tonumber(c.burn) or 0) + m.burn, (tonumber(c.t) or 0) + m.t
	end
	doc.hz = if type(doc.hz) == "table" then doc.hz else {}
	for k, h in pairs(delta.hz) do
		local c = if type(doc.hz[k]) == "table" then doc.hz[k] else { start = 0, ok = 0, fail = 0, t = 0 }
		doc.hz[k], c.start, c.ok, c.fail, c.t = c, (tonumber(c.start) or 0) + h.start, (tonumber(c.ok) or 0) + h.ok, (tonumber(c.fail) or 0) + h.fail, (tonumber(c.t) or 0) + h.t
	end
	doc.ev = if type(doc.ev) == "table" then doc.ev else {}
	local ec = 0 for _ in pairs(doc.ev) do ec += 1 end
	for k, e in pairs(delta.ev) do
		local c = doc.ev[k]
		if type(c) == "table" then
			c.n, c.s = (tonumber(c.n) or 0) + e.n, (tonumber(c.s) or 0) + e.s
			c.mn, c.mx = math.min(tonumber(c.mn) or e.mn, e.mn), math.max(tonumber(c.mx) or e.mx, e.mx)
			c.u = mergeHashList(c.u, e.u, 1500)
			c.name, c.f = c.name or e.name, c.f or e.f
		elseif ec < MAX_CUSTOM_ROLLUPS then
			doc.ev[k] = { n = e.n, s = e.s, mn = e.mn, mx = e.mx, u = mergeHashList(nil, e.u, 1500), name = e.name, f = e.f }
			ec += 1
		end
	end
	return doc
end

local function samplePerfAndHeartbeat(delta: Delta)
	if #fpsSamples > 0 then
		local sum = 0 for _, v in ipairs(fpsSamples) do sum += v end
		delta.perf.fpsS += sum / #fpsSamples
		delta.perf.fpsN += 1
		table.clear(fpsSamples)
	end
	local memOk, memMb = pcall(function() return Stats:GetTotalMemoryUsageMb() end)
	if memOk and type(memMb) == "number" and memMb > 0 then
		delta.perf.memS += memMb
		delta.perf.memN += 1
	end
	local pSum, pN = 0, 0
	for _, p in ipairs(Players:GetPlayers()) do
		local ok, ping = pcall(function() return p:GetNetworkPing() * 1000 end)
		if ok and type(ping) == "number" and ping > 0 and ping < 10000 then pSum += ping pN += 1 end
	end
	if pN > 0 then delta.perf.pingS += pSum / pN delta.perf.pingN += 1 end
	local hr, ccu = utcHour(), #Players:GetPlayers()
	if ccu > (delta.pccu[hr] or 0) then delta.pccu[hr] = ccu end
	delta.dirty = true
end

flushDelta = function(delta: Delta, liveSnap: { any }?)
	local ds = getStore()
	if not ds then return end
	busyCount += 1
	if delta.dirty then
		local key = ("d_%s_%d"):format(delta.day, SHARD)
		for i = 1, MAX_RETRY do
			local ok, err = pcall(ds.UpdateAsync, ds, key, function(old) return mergeDeltaIntoDoc(old, delta) end)
			if ok then break end
			dbg("flush retry", i, key, err)
			task.wait(i * 2)
		end
	end
	-- Update live feed + live server CCU heartbeat in one shot
	local now, ccu = os.time(), #Players:GetPlayers()
	local avgPing = if delta.perf.pingN > 0 then math.round(delta.perf.pingS / delta.perf.pingN) else 0
	local avgFps = if delta.perf.fpsN > 0 then math.round((delta.perf.fpsS / delta.perf.fpsN) * 10) / 10 else 0
	local avgMem = if delta.perf.memN > 0 then math.round(delta.perf.memS / delta.perf.memN) else 0
	pcall(ds.UpdateAsync, ds, ("live_%d"):format(SHARD), function(old)
		local items = if type(old) == "table" and type(old.items) == "table" then old.items else {}
		if liveSnap then for _, it in ipairs(liveSnap) do table.insert(items, it) end end
		while #items > MAX_LIVE_ITEMS do table.remove(items, 1) end
		local srvs = if type(old) == "table" and type(old.srvs) == "table" then old.srvs else {}
		for k, s in pairs(srvs) do if type(s) ~= "table" or now - (tonumber(s.t) or 0) > 180 then srvs[k] = nil end end
		if ccu > 0 then srvs[JOB_TAG] = { ccu = ccu, p = PLACE_TAG, fps = avgFps, mem = avgMem, ping = avgPing, t = now }
		else srvs[JOB_TAG] = nil end
		return { v = 2, shard = SHARD, env = if IS_PROD then "prod" else "test", updatedAt = now, items = items, srvs = srvs }
	end)
	busyCount -= 1
end

local function flushNow()
	if flushing then return end
	flushing = true
	samplePerfAndHeartbeat(currentDelta)
	local sd, sl = currentDelta, (if #liveQueue > 0 then table.clone(liveQueue) else nil)
	currentDelta = newDelta(utcDay())
	table.clear(liveQueue)
	local ok, err = pcall(flushDelta, sd, sl)
	if not ok then warn("[Analytics] Flush error:", err) end
	flushing = false
end

local function callAS(method: string, ...)
	if IS_STUDIO or not IS_SERVER then return end
	local args = { ... }
	pcall(function() (AnalyticsService :: any)[method](AnalyticsService, table.unpack(args)) end)
end

local function lookupRobuxPrice(id: number, isPass: boolean, fallback: number?): number
	local ck = (if isPass then "gp:" else "dp:") .. tostring(id)
	if productPriceCache[ck] then return productPriceCache[ck] end
	local ok, info = pcall(MarketplaceService.GetProductInfoAsync, MarketplaceService, id, if isPass then Enum.InfoType.GamePass else Enum.InfoType.Product)
	local price = ok and type(info) == "table" and tonumber(info.PriceInRobux) or nil
	if price and price >= 0 then productPriceCache[ck] = price return price end
	return sanitizeNum(fallback, 0)
end

-- ============================================================================
-- Public API
-- ============================================================================
local Analytics = {}
function Analytics.getRunId(): string return serverRunId end
function Analytics.setRunId(rid: any): string if isGuidLike(rid) then serverRunId = rid end return serverRunId end
function Analytics.newRunId(): string serverRunId = HttpService:GenerateGUID(false) return serverRunId end
function Analytics.getPlace(): string return PLACE_TAG end
function Analytics.getStoreName(): string return STORE_NAME end
function Analytics.flush() flushNow() end

function Analytics.getSessionStartTs(p: Player): number
	return sessionStartTs[p] or os.time()
end

function Analytics.setSessionStartTs(p: Player, ts: any)
	local n = tonumber(ts)
	if n and n > 1700000000 and n <= os.time() + 60 then sessionStartTs[p] = math.floor(n) end
end
function Analytics.markTeleporting(p: Player, v: boolean?)
	teleportingOut[p] = if v == false then nil else true
end

local function detectJoinSource(p: Player): string
	local ok, jd = pcall(function() return p:GetJoinData() end)
	if ok and type(jd) == "table" then
		if jd.SourceGameId == game.GameId then return "Same Universe" end
		if type(jd.LaunchData) == "string" and jd.LaunchData ~= "" then return "Launch / Link" end
		if (tonumber(jd.ReferredByPlayerId) or 0) > 0 then return "Friend Referral" end
		if (tonumber(jd.SourcePlaceId) or 0) > 0 and jd.SourceGameId ~= game.GameId then return "External Teleport" end
	end
	if p.FollowUserId ~= 0 then return "Friend Join" end
	return "Home / Search / Direct"
end

function Analytics.playerJoin(p: Player, isNew: boolean?, fromSameUniverse: boolean?, firstTs: number?)
	pcall(function()
		if playerJoinedLogged[p] then return end
		playerJoinedLogged[p] = true
		local d, h, now = ensureDeltaDay(), userHash(p), os.time()
		-- Preserve universe session start across Lobby->Hotel teleport
		local jd = select(2, pcall(function() return p:GetJoinData() end))
		local td = type(jd) == "table" and type(jd.TeleportData) == "table" and jd.TeleportData or nil
		local passedSt = td and ((type(td.stMap) == "table" and td.stMap[tostring(p.UserId)]) or td.st)
		if passedSt then Analytics.setSessionStartTs(p, passedSt) else sessionStartTs[p] = sessionStartTs[p] or now end

		touchUser(d, h, if fromSameUniverse then nil else (isNew == true))
		d.pl[PLACE_TAG] = (d.pl[PLACE_TAG] or 0) + 1

		-- Real-time retention cohort tracking (D0, D1, D3, D7, D14, D30)
		-- Skip same-universe teleports unless an explicit first-join timestamp was passed
		-- (otherwise returning players without firstTs would pollute today's D0 cohort).
		if (not fromSameUniverse) or (type(firstTs) == "number" and firstTs > 1700000000) then
			local fTs = (type(firstTs) == "number" and firstTs > 1700000000) and firstTs or now
			local cDay = utcDay(fTs)
			local diff = math.floor((utcMidnight(now) - utcMidnight(fTs)) / 86400)
			local rk = RETENTION_DAYS[diff]
			if rk then
				d.coh[cDay] = d.coh[cDay] or {}
				addToSetMap(d.coh[cDay], rk, h)
			end
		end

		if not fromSameUniverse then
			addCnt(d, "joins", 1)
			addCnt(d, "joins_" .. PLACE_TAG, 1)
			if isNew then addCnt(d, "new_players", 1) end
			addToSetMap(d.acq, detectJoinSource(p), h)
			addToSetMap(d.loc, normLocale(p.LocaleId), h)
			addToSetMap(d.age, accountAgeBucket(p.AccountAge), h)
			if p.MembershipType == Enum.MembershipType.Premium then d.prem[h] = true end
			pushLive("join", (if isNew then "New player joined " else "Player joined ") .. PLACE_TAG, p)
		end

		-- Server-side country lookup (zero client input)
		task.spawn(function()
			local ok, cc = pcall(LocalizationService.GetCountryRegionForPlayerAsync, LocalizationService, p)
			if ok and type(cc) == "string" and #cc >= 2 then
				addToSetMap(ensureDeltaDay().ctry, cc:upper():sub(1, 3), h)
				ensureDeltaDay().dirty = true
			end
		end)
	end)
end

function Analytics.playerLeave(p: Player)
	pcall(function()
		if sessionEnded[p] or teleportingOut[p] then return end
		sessionEnded[p] = true
		local st = sessionStartTs[p]
		if not st then return end
		local dur = math.clamp(os.time() - st, 0, 86400)
		local d = ensureDeltaDay()
		local s = d.ses
		s.n += 1
		s.s += dur
		s.mn = if s.n == 1 then dur else math.min(s.mn, dur)
		s.mx = math.max(s.mx, dur)
		local bk = sessionBucket(dur)
		s.b[bk] = (s.b[bk] or 0) + 1
		d.dirty = true
	end)
end

function Analytics.monetization(p: Player?, kind: string, productId: number, sku: string, robuxOverride: number?)
	pcall(function()
		local isPass = kind == "GamePass"
		local robux = if robuxOverride and robuxOverride >= 0 then robuxOverride else lookupRobuxPrice(productId, isPass, 0)
		local d = ensureDeltaDay()
		d.rev.robux += robux
		d.rev.tx += 1
		if isPass then d.rev.gp += robux else d.rev.dp += robux end
		local h = if p then userHash(p) else nil
		if h then d.rev.pu[h] = true touchUser(d, h) end
		local sKey = sanitizeStr(sku, 28)
		local s = d.rev.skus[sKey] or { n = 0, r = 0, k = kind, u = {} }
		s.n += 1 s.r += robux if h then s.u[h] = true end
		d.rev.skus[sKey] = s
		d.dirty = true
		pushLive("iap", ("%s %s (R$%d)"):format(isPass and "Pass" or "Product", sKey, math.round(robux)), p)
	end)
end

function Analytics.onboarding(p: Player, step: number, fields: any?)
	pcall(function()
		local name = ONBOARDING_STEPS[step]
		if not name or not p then return end
		local seen = onboardingDone[p] or {}
		onboardingDone[p] = seen
		if seen[step] then return end
		seen[step] = true
		callAS("LogOnboardingFunnelStepEvent", p, step, name, toRobloxFields(fields))
		local d, h = ensureDeltaDay(), userHash(p)
		touchUser(d, h)
		d.fun.Onboarding = d.fun.Onboarding or {}
		local sk = tostring(step)
		local s = d.fun.Onboarding[sk] or { n = 0, u = {}, name = name }
		d.fun.Onboarding[sk], s.n, s.u[h] = s, s.n + 1, true
		d.dirty = true
	end)
end

function Analytics.funnelStart(p: Player, funnelName: string, sessionId: string?): string?
	if not ALLOWED_FUNNELS[funnelName] or not p then return nil end
	local sid = if isGuidLike(sessionId) then sessionId :: string else HttpService:GenerateGUID(false)
	funnelSessions[funnelName] = funnelSessions[funnelName] or {}
	funnelSessions[funnelName][p] = sid
	funnelStepDone[funnelName] = funnelStepDone[funnelName] or {}
	funnelStepDone[funnelName][p] = {}
	return sid
end
function Analytics.funnelEnd(p: Player, funnelName: string)
	if funnelSessions[funnelName] then funnelSessions[funnelName][p] = nil end
	if funnelStepDone[funnelName] then funnelStepDone[funnelName][p] = nil end
end
function Analytics.funnelStep(p: Player, funnelName: string, step: number, stepName: string, fields: any?, autoSid: string?)
	pcall(function()
		if not ALLOWED_FUNNELS[funnelName] or not p then return end
		local stNum, cleanName = math.floor(sanitizeNum(step, 0)), sanitizeStr(stepName, 40)
		if stNum < 1 or stNum > 100 or cleanName == "" then return end
		local sid = funnelSessions[funnelName] and funnelSessions[funnelName][p] or Analytics.funnelStart(p, funnelName, autoSid)
		if not sid then return end
		local done = funnelStepDone[funnelName] and funnelStepDone[funnelName][p]
		if done then if done[stNum] then return end done[stNum] = true end
		callAS("LogFunnelStepEvent", p, funnelName, sid, stNum, cleanName, toRobloxFields(fields))
		local d, h = ensureDeltaDay(), userHash(p)
		touchUser(d, h)
		d.fun[funnelName] = d.fun[funnelName] or {}
		local sk = tostring(stNum)
		local s = d.fun[funnelName][sk] or { n = 0, u = {}, name = cleanName }
		d.fun[funnelName][sk], s.n, s.u[h] = s, s.n + 1, true
		d.dirty = true
	end)
end

function Analytics.economy(p: Player, flow: string, currency: string, amount: number, balAfter: number, txType: string, itemSku: string, fields: any?)
	pcall(function()
		if not ALLOWED_CURRENCIES[currency] or not p then return end
		local amt, bal = sanitizeNum(amount, 0), math.max(0, sanitizeNum(balAfter, 0))
		if amt <= 0 then return end
		local isSrc, h = flow == "Source", userHash(p)
		local tx, sku = sanitizeStr(txType, 24), sanitizeStr(itemSku, 32)
		callAS("LogEconomyEvent", p, if isSrc then Enum.AnalyticsEconomyFlowType.Source else Enum.AnalyticsEconomyFlowType.Sink, currency, amt, bal, tx, sku, toRobloxFields(fields))
		local d = ensureDeltaDay()
		touchUser(d, h)
		local ec = d.econ[currency] or { ["in"] = 0, out = 0, src = {}, sink = {}, srcN = 0, sinkN = 0, balS = 0, balN = 0, u = {} }
		d.econ[currency] = ec
		ec.u[h] = true
		ec.balS += bal
		ec.balN += 1
		local k = tx .. ":" .. sku
		if isSrc then ec["in"] += amt ec.srcN += 1 ec.src[k] = (ec.src[k] or 0) + amt
		else ec.out += amt ec.sinkN += 1 ec.sink[k] = (ec.sink[k] or 0) + amt end
		if tx == "Shop" then addCnt(d, "shop_buys", 1) pushLive("shop", ("Bought %s (%d %s)"):format(sku, amt, currency), p)
		elseif tx == "IAP" then pushLive("iap", ("Grant %s (+%d %s)"):format(sku, amt, currency), p) end
		d.dirty = true
	end)
end

function Analytics.event(p: Player?, eventName: string, value: number?, fields: any?)
	pcall(function()
		if not ALLOWED_EVENTS[eventName] or not allowPlayerEvent(p) then return end
		local v = sanitizeNum(value, 1)
		if p then callAS("LogCustomEvent", p, eventName, v, toRobloxFields(fields)) end
		local d = ensureDeltaDay()
		local h = if p then userHash(p) else nil
		if h then touchUser(d, h) end
		local f = fieldArray(fields)
		local k = eventName .. "|" .. table.concat(f, "|")
		local b = d.ev[k]
		if not b then b = { n = 1, s = v, mn = v, mx = v, u = {}, name = eventName, f = f } d.ev[k] = b
		else b.n += 1 b.s += v b.mn = math.min(b.mn, v) b.mx = math.max(b.mx, v) end
		if h then b.u[h] = true end
		d.dirty = true
	end)
end

-- Game-specific helpers
function Analytics.shiftStarted(shift: number, isEndless: boolean, crewSize: number)
	pcall(function()
		addCnt(ensureDeltaDay(), "shifts_started", 1)
		pushLive("shift", ("Shift %d (%s) started · crew %d"):format(shift, isEndless and "Endless" or "Story", crewSize))
	end)
end
function Analytics.shiftEnded(shift: number, outcome: string, durationSec: number, isEndless: boolean, crewSize: number)
	pcall(function()
		local d, mode = ensureDeltaDay(), if isEndless then "Endless" else "Story"
		if outcome == "Complete" then addCnt(d, "shifts_completed", 1) elseif outcome == "Failed" then addCnt(d, "shifts_failed", 1) end
		addDur(d, "shift_" .. math.min(shift, 10), durationSec)
		if isEndless then addDur(d, "endless_night", math.max(1, shift - 2)) end
		pushLive("shift", ("Shift %d %s (%s, %ds)"):format(shift, outcome, mode, math.round(durationSec)))
		for _, p in ipairs(Players:GetPlayers()) do
			Analytics.event(p, "ShiftEnd", math.round(durationSec), { shift = "S" .. shift, outcome = outcome, mode = mode })
		end
	end)
end
function Analytics.finaleCompleted(durationSec: number)
	pcall(function()
		addCnt(ensureDeltaDay(), "finales_completed", 1)
		pushLive("win", ("Chapter 1 Finale completed! (%ds)"):format(math.round(durationSec)))
	end)
end
function Analytics.guestOutcome(p: Player?, guestId: string, outcome: string, durationSec: number, shift: number)
	pcall(function()
		local gid, d = sanitizeStr(guestId, 8), ensureDeltaDay()
		local g = d.gst[gid] or { sv = 0, rg = 0, dn = 0, t = 0 }
		d.gst[gid] = g
		if outcome == "Served" then g.sv += 1 g.t += sanitizeNum(durationSec, 0) addCnt(d, "guests_served", 1) addDur(d, "guest_" .. gid, durationSec)
		elseif outcome == "Rage" then g.rg += 1 addCnt(d, "guests_raged", 1) pushLive("rage", ("Guest %s raged (Shift %d)"):format(gid, shift), p) end
		d.dirty = true
		Analytics.event(p, "GuestOutcome", math.round(durationSec), { guestId = gid, outcome = outcome, shift = "S" .. shift })
	end)
end
function Analytics.playerDown(p: Player, guestId: string, rawReason: string, livesLeft: number, shift: number)
	pcall(function()
		local gid, r = sanitizeStr(guestId, 8), string.lower(tostring(rawReason or ""))
		local cause = if r:find("sleepwalk") then "Sleepwalker" elseif r:find("dark") or r:find("power") then "Dark"
			elseif r:find("light") or r:find("led it") then "Light" elseif r:find("wait") then "Wait" else "Other"
		local d = ensureDeltaDay()
		touchUser(d, userHash(p))
		addCnt(d, "downs", 1)
		d.dth[cause] = (d.dth[cause] or 0) + 1
		local g = d.gst[gid] or { sv = 0, rg = 0, dn = 0, t = 0 }
		d.gst[gid], g.dn, d.dirty = g, g.dn + 1, true
		pushLive("down", ("Downed by Guest %s (%s) · %d lives left"):format(gid, cause, livesLeft), p)
		Analytics.event(p, "PlayerDown", livesLeft, { guestId = gid, cause = cause, shift = "S" .. shift })
	end)
end
function Analytics.minigameResult(p: Player?, mgType: string, outcome: string, durationSec: number, shift: number)
	pcall(function()
		local t, d = sanitizeStr(mgType, 12), ensureDeltaDay()
		local m = d.mg[t] or { ok = 0, miss = 0, burn = 0, t = 0 }
		d.mg[t] = m
		if outcome == "Done" then m.ok += 1 m.t += sanitizeNum(durationSec, 0) addDur(d, "mg_" .. t, durationSec)
		elseif outcome == "Miss" then m.miss += 1 elseif outcome == "Burn" then m.burn += 1 end
		d.dirty = true
		if outcome == "Done" or outcome == "Burn" then
			Analytics.event(p, "MinigameResult", math.round(durationSec * 10) / 10, { type = t, outcome = outcome, shift = "S" .. shift })
		end
	end)
end
function Analytics.hazard(hazardType: string, outcome: string, durationSec: number?, shift: number?)
	pcall(function()
		local ht, d = sanitizeStr(string.lower(hazardType), 16), ensureDeltaDay()
		local h = d.hz[ht] or { start = 0, ok = 0, fail = 0, t = 0 }
		d.hz[ht] = h
		if outcome == "Start" then h.start += 1 pushLive("hazard", ("Hazard started: %s (Shift %d)"):format(ht, shift or 0))
		elseif outcome == "Resolved" then h.ok += 1 if durationSec then h.t += sanitizeNum(durationSec, 0) addDur(d, "hz_" .. ht, durationSec) end pushLive("hazard", ("Hazard resolved: %s (%ds)"):format(ht, math.round(durationSec or 0)))
		elseif outcome == "Expired" or outcome == "Fail" then h.fail += 1 end
		d.dirty = true
		if outcome ~= "Start" then Analytics.event(Players:GetPlayers()[1], "HazardOutcome", math.round(durationSec or 0), { type = ht, outcome = outcome, shift = "S" .. tostring(shift or 0) }) end
	end)
end
function Analytics.teleport(p: Player?, direction: string, outcome: string, retries: number?, crewSize: number?)
	pcall(function()
		local d = ensureDeltaDay()
		d.tp[sanitizeStr(direction .. "_" .. outcome, 28)] = (d.tp[sanitizeStr(direction .. "_" .. outcome, 28)] or 0) + 1
		if outcome == "ok" then addCnt(d, "tp_ok", 1) else addCnt(d, "tp_fail", 1) pushLive("tp", ("Teleport %s %s (retry %d)"):format(direction, outcome, retries or 0), p) end
		d.dirty = true
		Analytics.event(p, "TeleportOutcome", retries or 0, { dir = direction, outcome = outcome, crewSize = "c" .. tostring(crewSize or 1) })
	end)
end
function Analytics.shopFailure(p: Player, itemSku: string, reason: string, price: number?)
	pcall(function()
		addCnt(ensureDeltaDay(), "shop_fails", 1)
		Analytics.event(p, "ShopFailure", price or 0, { itemSku = sanitizeStr(itemSku, 24), reason = sanitizeStr(reason, 12), currency = "Tickets" })
	end)
end
function Analytics.reviveUsed(p: Player, viaPass: boolean)
	pcall(function()
		addCnt(ensureDeltaDay(), "revives_used", 1)
		pushLive("revive", viaPass and "Revived (Infinite Lives pass)" or "Revived (token)", p)
	end)
end
function Analytics.loreNote(p: Player, noteIndex: number, shift: number, isQuiet: boolean)
	pcall(function() Analytics.event(p, "LoreNoteRead", noteIndex, { shift = "S" .. shift, quiet = isQuiet and "true" or "false" }) end)
end

-- Strictly allowlisted UI-enum remote (both places for platform detection; shop codes Lobby-only)
if IS_SERVER and ENABLE_UI_REMOTE then
	local shared = ReplicatedStorage:FindFirstChild("Shared") or ReplicatedStorage
	local existing = shared:FindFirstChild("AnalyticsUI")
	local uiEv = if existing and existing:IsA("RemoteEvent") then existing else Instance.new("RemoteEvent")
	uiEv.Name = "AnalyticsUI"
	uiEv.Parent = shared
	uiEv.OnServerEvent:Connect(function(p: Player, code: any)
		if type(code) ~= "string" or not ALLOWED_UI_CODES[code] then return end
		local now, r = os.clock(), uiRate[p]
		if not r then r = { last = now, win = now, n = 1 } uiRate[p] = r
		else
			if now - r.last < UI_MIN_INTERVAL_SEC then return end
			if now - r.win >= 60 then r.win, r.n = now, 0 end
			if r.n >= UI_MAX_PER_MIN then return end
			r.last, r.n = now, r.n + 1
		end
		if PLATFORM_LABELS[code] then
			if not platSent[p] then
				platSent[p] = true
				local d = ensureDeltaDay()
				addToSetMap(d.plat, PLATFORM_LABELS[code], userHash(p))
				d.dirty = true
			end
			return
		end
		if IS_HOTEL then return end
		if code == "shop_open" then
			if Analytics.funnelStart(p, "MagpieShop") then shopTabsSeen[p] = {} Analytics.funnelStep(p, "MagpieShop", 1, "Shop Opened") end
		else
			local tab, seen = code:sub(5), shopTabsSeen[p]
			if seen and not seen[tab] then seen[tab] = true Analytics.funnelStep(p, "MagpieShop", 2, "Tab Viewed", { tab = tab }) end
		end
	end)
end

-- Lifecycle: FPS sampling, script error report, periodic flush, session close, BindToClose
if IS_SERVER then
	local fpsAcc, fpsFrames = 0, 0
	RunService.Heartbeat:Connect(function(dt: number)
		fpsAcc += dt
		fpsFrames += 1
		if fpsAcc >= 5 then
			table.insert(fpsSamples, math.min(60, fpsFrames / fpsAcc))
			if #fpsSamples > 30 then table.remove(fpsSamples, 1) end
			fpsAcc, fpsFrames = 0, 0
		end
	end)
	local errWin, errN = os.clock(), 0
	pcall(function()
		ScriptContext.Error:Connect(function(message: string)
			local now = os.clock()
			if now - errWin >= 60 then errWin, errN = now, 0 end
			if errN >= 20 then return end
			errN += 1
			pcall(function()
				local clean = sanitizeStr(tostring(message):gsub("%d%d%d%d%d+", "<id>"), 110)
				if clean == "" then return end
				local sig = hash32Base36(PLACE_TAG .. ":" .. clean)
				local d = ensureDeltaDay()
				local e = d.errs[sig]
				if e then e.n += 1 e.t = os.time()
				else d.errs[sig] = { msg = clean, n = 1, t = os.time(), p = PLACE_TAG } end
				d.dirty = true
			end)
		end)
	end)
	Players.PlayerRemoving:Connect(function(p: Player)
		Analytics.playerLeave(p)
		onboardingDone[p], playerRate[p], uiRate[p], shopTabsSeen[p], platSent[p] = nil, nil, nil, nil, nil
		sessionStartTs[p], sessionEnded[p], teleportingOut[p], playerJoinedLogged[p] = nil, nil, nil, nil
		for _, b in pairs(funnelSessions) do b[p] = nil end
		for _, b in pairs(funnelStepDone) do b[p] = nil end
	end)
	task.spawn(function() while true do task.wait(FLUSH_INTERVAL_SEC) flushNow() end end)
	game:BindToClose(function()
		for _, p in ipairs(Players:GetPlayers()) do Analytics.playerLeave(p) end
		flushNow()
		local t = os.clock()
		while busyCount > 0 and os.clock() - t < 15 do task.wait(0.2) end
	end)
end

return Analytics
