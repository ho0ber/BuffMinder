-- BuffMinder: shift-click one of your buffs to track it on this character. While a tracked buff is missing
-- and you are out of combat, its icon is shown prominently on screen.
--
-- Secret-value rules (Midnight/Forever): aura data can be secret (always in combat, sometimes outside it).
-- We never compare a secret. If the aura list can't be read, a buff's state is "unknown" and nothing is shown
-- for it -- except for buffs with an in-combat detector (see "In-combat detection"; currently Shadowform).

local ADDON = ...

local DEFAULTS = {
  size = 64,           -- icon size
  names = true,        -- buff name under each icon
  pulse = true,        -- pulsing icons
  grow = "center",     -- which part of the row stays put as it grows: "left", "center" or "right"
  hideResting = false, -- no reminders in inns and cities
  click = true,        -- click a reminder to cast the buff (out of combat)
  expirePct = 15,      -- also remind when this % of a buff's duration is left, rounded to minutes (0 = off)
  x = 0, y = 150,      -- offset of the reminder row from the screen centre
}
local GAP = 10
local PREFIX = "|cffff5555BuffMinder:|r "
local QUESTION_MARK = 134400

local db, cdb -- account settings / per-character { tracked = { {name, id, icon}, ... }, cal = {} }
local inCombat = false
local renderForce = true   -- redraw the row even if the list of missing buffs looks unchanged
local clicksPending = true -- the click layer is out of date (written at the next chance out of combat)

local function Secret(v) return issecretvalue and issecretvalue(v) end
local function Say(msg) print(PREFIX .. msg) end

local function SpellName(id)
  if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
  if GetSpellInfo then return (GetSpellInfo(id)) end
end

-- Buffs that count as each other: the group version satisfies a tracked single-target version and vice versa.
local EQUIVALENT = {}
for _, group in ipairs({
  { "Power Word: Fortitude", "Prayer of Fortitude" },
  { "Divine Spirit", "Prayer of Spirit" },
  { "Shadow Protection", "Prayer of Shadow Protection" },
  { "Mark of the Wild", "Gift of the Wild" },
  { "Arcane Intellect", "Arcane Brilliance" },
}) do
  for _, name in ipairs(group) do EQUIVALENT[name] = group end
end

------------------------------------------------------------------------------------------------
-- Reading the player's buffs
------------------------------------------------------------------------------------------------
-- Returns byName, byId (aura data keyed both ways), or nil when the aura list is secret / unreadable.
local scanByName, scanById = {}, {}
local function ScanAuras()
  local byName, byId = wipe(scanByName), wipe(scanById)
  for i = 1, 255 do
    local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, "player", i, "HELPFUL")
    if not ok or Secret(aura) then return nil end
    if not aura then break end
    local name, id = aura.name, aura.spellId
    if Secret(name) or Secret(id) then return nil end
    if name then byName[name] = aura end
    if id then byId[id] = aura end
  end
  return byName, byId
end

-- Tracking is by name, so every rank of a buff counts.
local function FindAura(entry, byName, byId)
  local aura = byName[entry.name] or (entry.id and byId[entry.id])
  if aura then return aura end
  local group = EQUIVALENT[entry.name]
  if group then
    for _, name in ipairs(group) do
      if byName[name] then return byName[name] end
    end
  end
end

local function HasBuff(entry, byName, byId)
  return FindAura(entry, byName, byId) ~= nil
end

-- Expiry warning. The threshold is a share of the buff's own full duration, rounded to whole minutes, so one
-- setting suits long and short buffs: at 15%, a 30 minute buff warns at 5 minutes and a 10 minute one at 2.
-- Buffs so short that the threshold rounds to zero, and buffs without a duration, never warn.
-- Returns the whole minutes left (at least 1) once the buff is inside its threshold, else nil.
local function ExpiringMinutes(aura)
  local pct = db.expirePct
  if not pct or pct <= 0 then return nil end
  local duration, expires = aura.duration, aura.expirationTime
  if Secret(duration) or Secret(expires) or not duration or not expires then return nil end
  if duration <= 0 or expires <= 0 then return nil end
  local threshold = math.floor(duration * pct / 100 / 60 + 0.5) * 60
  if threshold <= 0 then return nil end
  local left = expires - GetTime()
  if left > threshold then return nil end
  return math.max(1, math.ceil(left / 60))
end

-- [tracked entry] = minutes left, for entries listed as a reminder because they are about to expire.
local expiring = setmetatable({}, { __mode = "k" })

local function SetExpiring(entry, minutes)
  if expiring[entry] ~= minutes then
    expiring[entry] = minutes
    renderForce = true -- same entry, different look
  end
end

local function KnowsSpell(name)
  if C_Spell and C_Spell.GetSpellInfo then return C_Spell.GetSpellInfo(name) ~= nil end
  if GetSpellInfo then return GetSpellInfo(name) ~= nil end
  return false
end

-- The spell a click should cast to restore this buff (looked up by name, so the highest rank you have), or
-- nil when you can't cast it yourself. A tracked group buff falls back to the version you do know.
local function CastableSpell(entry)
  if entry.enchantKind then return nil end
  if KnowsSpell(entry.name) then return entry.name end
  local group = EQUIVALENT[entry.name]
  if group then
    for _, name in ipairs(group) do
      if KnowsSpell(name) then return name end
    end
  end
end

------------------------------------------------------------------------------------------------
-- Weapon enchants (shaman imbues, rogue poisons, oils, stones)
------------------------------------------------------------------------------------------------
-- These sit in the buff bar but aren't auras. Forever has two kinds, and a weapon can carry one of each:
-- "imbue" and "temporary". The rule is per kind, not per enchant: "every equipped weapon has one".
-- cdb.enchants = { imbue = true, temporary = true } holds the kinds being tracked.
local HANDS = { { slot = 16, label = "Main hand" }, { slot = 17, label = "Off hand" } }
local KINDS = { "imbue", "temporary" }

local function KindLabel(kind)
  if kind == "imbue" then return "imbue" end
  local _, class = UnitClass("player")
  return class == "ROGUE" and "poison" or class == "SHAMAN" and "imbue" or "enchant"
end

-- { [16] = { imbue = bool, temporary = bool }, [17] = {...} }, or nil when unreadable. The tables are reused.
local enchantState = { [16] = {}, [17] = {} }
local function ReadEnchantsInner()
  local out = enchantState
  wipe(out[16]); wipe(out[17])
  local types = Enum and Enum.ItemEnchantType
  if C_Item and C_Item.GetWeaponEnchantInfo and types and Enum.WeaponSlot then
    for _, hand in ipairs(HANDS) do
      local list = C_Item.GetWeaponEnchantInfo(hand.slot == 16 and Enum.WeaponSlot.MainHand or Enum.WeaponSlot.OffHand)
      if Secret(list) then return nil end
      if list then
        for _, e in ipairs(list) do
          if Secret(e) or Secret(e.hasEnchant) or Secret(e.enchantType) then return nil end
          if e.hasEnchant then
            if e.enchantType == types.Imbue then
              out[hand.slot].imbue = true
            elseif e.enchantType == types.Temporary then
              out[hand.slot].temporary = true
            end
          end
        end
      end
    end
    return out
  end
  -- Older API: one enchant per hand, no kinds.
  local hasMain, _, _, _, hasOff = GetWeaponEnchantInfo()
  if Secret(hasMain) or Secret(hasOff) then return nil end
  out[16].temporary = hasMain and true or nil
  out[17].temporary = hasOff and true or nil
  return out
end

local function ReadEnchants()
  local ok, result = pcall(ReadEnchantsInner)
  return ok and result or nil
end

-- Shields and held items in the off hand don't need an enchant.
local function IsWeapon(slot)
  local id = GetInventoryItemID("player", slot)
  if not id or Secret(id) then return false end
  local get = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
  local _, _, _, _, _, classID = get(id)
  return classID == 2
end

-- Appends a reminder for each equipped weapon that lacks a tracked kind.
local enchantEntries = {}
local function AddMissingEnchants(list)
  if not next(cdb.enchants) then return end
  local enchants = ReadEnchants()
  if not enchants then return end
  for _, hand in ipairs(HANDS) do
    if IsWeapon(hand.slot) then
      for _, kind in ipairs(KINDS) do
        if cdb.enchants[kind] and not enchants[hand.slot][kind] then
          -- One lasting entry per hand and kind, so an unchanged row is recognised as unchanged.
          local key = hand.slot .. kind
          local entry = enchantEntries[key]
          if not entry then
            entry = { name = hand.label .. " " .. KindLabel(kind), enchantKind = kind }
            enchantEntries[key] = entry
          end
          local icon = GetInventoryItemTexture("player", hand.slot)
          if icon ~= entry.icon then entry.icon = icon; renderForce = true end
          list[#list + 1] = entry
        end
      end
    end
  end
end

------------------------------------------------------------------------------------------------
-- In-combat detection (Shadowform)
------------------------------------------------------------------------------------------------
-- Auras are secret in combat, so for these buffs we watch other things the buff changes: the stance bar, whether
-- holy spells are castable, mana costs. Nothing is assumed about which of those work on this client. Instead
-- each "probe" is calibrated out of combat, where the aura is readable: we remember what the probe reads with
-- the buff on and with it off. A probe is trusted once both are known and differ. In combat the first trusted
-- probe whose reading matches one of its two calibrated values decides; anything else stays "unknown".
-- Probes that are secret, error out, or read the same either way are simply never trusted.
local SPECIAL_DEFS = {
  { spell = 15473, fallback = "Shadowform",
    -- Smite, Holy Fire, Flash Heal, Renew, Mind Blast, Shadow Word: Pain, Mind Flay (rank 1 ids, used for names)
    probeSpells = { 585, 14914, 2061, 139, 8092, 589, 15407 } },
}
local special = {} -- [buff name] = { probe, ... }, probe = { key = string, read = function }
local specialSpell = {} -- [buff name] = spell id that grants it

-- Whether the character currently has the spell behind a special buff (it can be a talent that was respecced
-- away). If the client offers no way to ask, assume yes rather than hide the reminder for good.
local function Learned(buffName)
  local id = specialSpell[buffName]
  if not id then return true end
  local asked = false
  local fns = { IsPlayerSpell, IsSpellKnown, C_SpellBook and C_SpellBook.IsSpellKnown }
  for i = 1, 3 do -- not ipairs: any of these may be missing on this client
    local fn = fns[i]
    if fn then
      local ok, known = pcall(fn, id)
      if ok and not Secret(known) then
        if known then return true end
        asked = true
      end
    end
  end
  return not asked
end

local function ReadStance(buffName)
  for i = 1, GetNumShapeshiftForms() do
    local _, active, _, spellID = GetShapeshiftFormInfo(i)
    if spellID and SpellName(spellID) == buffName then return active and true or false end
  end
end

local function ReadUsable(spell)
  local usable, noMana
  if C_Spell and C_Spell.IsSpellUsable then
    usable, noMana = C_Spell.IsSpellUsable(spell)
  elseif IsUsableSpell then
    usable, noMana = IsUsableSpell(spell)
  end
  if Secret(usable) or Secret(noMana) or noMana then return nil end -- out of mana says nothing about the form
  return usable and "usable" or "blocked"
end

local function ReadCost(spell)
  local get = (C_Spell and C_Spell.GetSpellPowerCost) or GetSpellPowerCost
  local costs = get and get(spell)
  if not costs then return nil end
  for _, c in ipairs(costs) do
    if c.type == 0 then return c.cost end -- 0 = mana
  end
end

local function BuildSpecials()
  for _, def in ipairs(SPECIAL_DEFS) do
    local buff = SpellName(def.spell) or def.fallback
    local probes = {
      { key = "form", read = function() return GetShapeshiftForm() end },
      { key = "stance", read = function() return ReadStance(buff) end },
    }
    local names = {}
    for _, id in ipairs(def.probeSpells) do names[#names + 1] = SpellName(id) end
    for _, n in ipairs(names) do
      probes[#probes + 1] = { key = "usable:" .. n, read = function() return ReadUsable(n) end }
    end
    for _, n in ipairs(names) do
      probes[#probes + 1] = { key = "cost:" .. n, read = function() return ReadCost(n) end }
    end
    special[buff] = probes
    specialSpell[buff] = def.spell
  end
end

-- A probe's current reading as a plain string, or nil when it is secret, missing or errored.
local function Reading(probe)
  local ok, v = pcall(probe.read)
  if not ok or v == nil or Secret(v) then return nil end
  local t = type(v)
  if t ~= "number" and t ~= "boolean" and t ~= "string" then return nil end
  return tostring(v)
end

local function Calibrate(buff, probes, present)
  local cal = cdb.cal[buff]
  if not cal then cal = {}; cdb.cal[buff] = cal end
  local slot = present and "on" or "off"
  for _, probe in ipairs(probes) do
    local r = Reading(probe)
    if r then
      local c = cal[probe.key]
      if not c then c = {}; cal[probe.key] = c end
      c[slot] = r
    end
  end
end

local function Trusted(c) return c and c.on and c.off and c.on ~= c.off end

-- true / false / nil (unknown)
local function Infer(buff, probes)
  local cal = cdb.cal[buff]
  if not cal then return nil end
  for _, probe in ipairs(probes) do
    local c = cal[probe.key]
    if Trusted(c) then
      local r = Reading(probe)
      if r == c.on then return true end
      if r == c.off then return false end
    end
  end
  return nil
end

------------------------------------------------------------------------------------------------
-- Tracking list
------------------------------------------------------------------------------------------------
local Evaluate -- forward

local function FindTracked(name)
  for i, e in ipairs(cdb.tracked) do
    if e.name == name then return i end
  end
end

local function Track(name, id, icon)
  if FindTracked(name) then return end
  table.insert(cdb.tracked, { name = name, id = id, icon = icon or QUESTION_MARK })
  local note = ""
  if special[name] then
    note = " In-combat detection learns from seeing it both on and off out of combat (/buffminder debug)."
  end
  Say("now tracking |cffffd100" .. name .. "|r." .. note)
  Evaluate()
end

local function Untrack(name)
  local i = FindTracked(name)
  if not i then return false end
  table.remove(cdb.tracked, i)
  Say("stopped tracking |cffffd100" .. name .. "|r.")
  Evaluate()
  return true
end

local function UntrackEnchant(kind)
  if not cdb.enchants[kind] then return end
  cdb.enchants[kind] = nil
  Say("stopped tracking weapon " .. KindLabel(kind) .. "s.")
  Evaluate()
end

-- Toggle tracking for whichever enchant kinds are on this weapon right now.
local function ToggleEnchantsOn(slot)
  local enchants = ReadEnchants()
  local here = enchants and enchants[slot]
  if not here or not next(here) then return false end
  local allTracked = true
  for kind in pairs(here) do
    if not cdb.enchants[kind] then allTracked = false end
  end
  for kind in pairs(here) do
    if allTracked then
      UntrackEnchant(kind)
    elseif not cdb.enchants[kind] then
      cdb.enchants[kind] = true
      Say("now tracking weapon " .. KindLabel(kind) .. "s: a reminder shows for each weapon without one.")
    end
  end
  Evaluate()
  return true
end

------------------------------------------------------------------------------------------------
-- Shift-click on a buff
------------------------------------------------------------------------------------------------
-- We don't depend on how the buff frame is built: any frame that shows a player-buff tooltip counts. The
-- tooltip tells us which buff the mouse is on; GLOBAL_MOUSE_DOWN tells us about the click.
local tipIsPlayerAura = false
local tipWeaponSlot -- 16 / 17 while the tooltip shows one of our weapons (how weapon-enchant icons do it)

local function HookTooltip()
  local function Mark(_, unit)
    if not Secret(unit) and unit == "player" then tipIsPlayerAura = true end
  end
  for _, method in ipairs({ "SetUnitBuff", "SetUnitAura", "SetUnitBuffByAuraInstanceID" }) do
    if GameTooltip[method] then hooksecurefunc(GameTooltip, method, Mark) end
  end
  if GameTooltip.SetInventoryItem then
    hooksecurefunc(GameTooltip, "SetInventoryItem", function(_, unit, slot)
      if Secret(unit) or Secret(slot) or unit ~= "player" then return end
      if slot == 16 or slot == 17 then tipWeaponSlot = slot end
    end)
  end
  local function Clear() tipIsPlayerAura = false; tipWeaponSlot = nil end
  pcall(GameTooltip.HookScript, GameTooltip, "OnTooltipCleared", Clear)
  pcall(GameTooltip.HookScript, GameTooltip, "OnHide", Clear)
end

-- The player buff under the mouse: name, spellID, icon -- or nil.
local function HoveredPlayerBuff()
  if not GameTooltip:IsShown() then return end
  local owner = GameTooltip:GetOwner()
  if not owner then return end
  local ok, over = pcall(owner.IsMouseOver, owner)
  if not ok or not over then return end

  local isAura, id, name = tipIsPlayerAura, nil, nil
  if GameTooltip.GetTooltipData then
    local okData, data = pcall(GameTooltip.GetTooltipData, GameTooltip)
    if okData and data and not Secret(data.type) and Enum.TooltipDataType
        and data.type == Enum.TooltipDataType.UnitAura then
      isAura = true
      if not Secret(data.id) then id = data.id end
    end
  end
  if not isAura then return end

  if GameTooltip.GetSpell then
    local okSpell, n, i = pcall(GameTooltip.GetSpell, GameTooltip)
    if okSpell then
      if n and not Secret(n) then name = n end
      if i and not Secret(i) then id = id or i end
    end
  end
  if not name and GameTooltipTextLeft1 then
    local t = GameTooltipTextLeft1:GetText()
    if t and not Secret(t) then name = t end
  end

  -- Only accept it if it really is one of our own buffs right now.
  local byName, byId = ScanAuras()
  if not byName then return end
  local aura = (id and byId[id]) or (name and byName[name])
  if not aura or not aura.name then return end
  return aura.name, aura.spellId, aura.icon
end

-- The weapon slot of the enchant icon under the mouse, or nil. The character sheet's weapon slots show the
-- same tooltip, and shift-click there links the item, so those are left alone.
local function HoveredWeaponEnchant()
  if not tipWeaponSlot or not GameTooltip:IsShown() then return end
  local owner = GameTooltip:GetOwner()
  if not owner then return end
  local ok, over = pcall(owner.IsMouseOver, owner)
  if not ok or not over then return end
  local okName, name = pcall(owner.GetName, owner)
  if okName and type(name) == "string" and name:find("^Character") then return end
  return tipWeaponSlot
end

local function OnGlobalMouseDown(button)
  if button ~= "LeftButton" or not IsShiftKeyDown() or inCombat or not cdb then return end
  local slot = HoveredWeaponEnchant()
  if slot then ToggleEnchantsOn(slot) return end
  local name, id, icon = HoveredPlayerBuff()
  if not name then return end
  if not Untrack(name) then Track(name, id, icon) end
end

------------------------------------------------------------------------------------------------
-- Reminder display
------------------------------------------------------------------------------------------------
-- Plain (non-secure) frames, so they can be shown and hidden in combat. They only take the mouse while Shift
-- is held: shift-click an icon to stop tracking that buff, shift-drag to move the row.
local anchor
local icons = {}
local missing = {}
local dragging = false
local ApplyClicks -- forward

-- db.x / db.y place the row's fixed point: its left end, middle or right end, depending on db.grow. The row
-- extends away from that point as reminders are added, so the fixed point never moves.
local GROW_POINT = { left = "LEFT", center = "CENTER", right = "RIGHT" }

local function PlaceAnchor()
  anchor:ClearAllPoints()
  anchor:SetPoint(GROW_POINT[db.grow], UIParent, "CENTER", db.x, db.y)
end

-- Left edge of icon i (of n) relative to the fixed point. Growing from the right, the first icon is rightmost,
-- so existing icons stay put when another appears.
local function SlotLeft(i, n, size)
  local step = size + GAP
  if db.grow == "left" then return (i - 1) * step end
  if db.grow == "right" then return -size - (i - 1) * step end
  return (i - 1) * step - (n * size + (n - 1) * GAP) / 2
end

local function StopDrag()
  if not dragging then return end
  anchor:StopMovingOrSizing()
  local x, y = anchor:GetCenter()
  local ux, uy = UIParent:GetCenter()
  if db.grow == "left" then x = anchor:GetLeft() elseif db.grow == "right" then x = anchor:GetRight() end
  if x and y and ux then
    db.x, db.y = x - ux, y - uy
  end
  PlaceAnchor()
  renderForce, clicksPending = true, true
  ApplyClicks()
  C_Timer.After(0, function() dragging = false end) -- after this release's OnMouseUp
end

local function MakeIcon()
  local f = CreateFrame("Frame", nil, anchor)
  f.border = f:CreateTexture(nil, "BACKGROUND")
  f.border:SetColorTexture(1, 0.15, 0.15, 1)
  f.border:SetPoint("TOPLEFT", -3, 3)
  f.border:SetPoint("BOTTOMRIGHT", 3, -3)
  f.tex = f:CreateTexture(nil, "ARTWORK")
  f.tex:SetAllPoints()
  f.tex:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  f.label = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  f.label:SetTextColor(1, 0.3, 0.3)
  f.label:SetJustifyH("CENTER")
  f.label:SetWordWrap(true)
  if f.label.SetMaxLines then f.label:SetMaxLines(2) end

  f.pulse = f:CreateAnimationGroup()
  f.pulse:SetLooping("BOUNCE")
  local a = f.pulse:CreateAnimation("Alpha")
  a:SetFromAlpha(1)
  a:SetToAlpha(0.35)
  a:SetDuration(0.6)
  a:SetSmoothing("IN_OUT")

  f:EnableMouse(false)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function()
    dragging = true
    anchor:StartMoving()
  end)
  f:SetScript("OnDragStop", StopDrag)
  f:SetScript("OnMouseUp", function(self, button)
    local entry = self.entry
    if button == "LeftButton" and IsShiftKeyDown() and not dragging and entry then
      if entry.enchantKind then UntrackEnchant(entry.enchantKind) else Untrack(entry.name) end
    end
  end)
  f:SetScript("OnEnter", function(self)
    if not self.entry then return end
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
    local minutes = expiring[self.entry]
    if minutes then
      GameTooltip:SetText(self.entry.name .. " expires in " .. minutes .. " min", 1, 0.75, 0.2)
    else
      GameTooltip:SetText(self.entry.name .. " is missing", 1, 0.3, 0.3)
    end
    GameTooltip:AddLine("Shift-click to stop tracking", 1, 1, 1)
    GameTooltip:AddLine("Shift-drag to move", 1, 1, 1)
    GameTooltip:Show()
  end)
  f:SetScript("OnLeave", function() GameTooltip:Hide() end)
  return f
end

local function UpdateMouse()
  local on = IsShiftKeyDown() and true or false
  if not on then StopDrag() end
  for _, f in ipairs(icons) do f:EnableMouse(on) end
end

-- Called on every evaluation, so it does nothing when the row already shows exactly these reminders.
local shown = {}
local function Render()
  local n = #missing
  if not renderForce and n == #shown then
    local same = true
    for i = 1, n do
      if missing[i] ~= shown[i] then same = false break end
    end
    if same then ApplyClicks() return end
  end
  renderForce, clicksPending = false, true
  wipe(shown)
  for i = 1, n do shown[i] = missing[i] end
  if n == 0 then
    if not dragging then anchor:Hide() end
    ApplyClicks()
    return
  end
  local size = db.size
  anchor:SetSize(n * size + (n - 1) * GAP, size)
  if not dragging then PlaceAnchor() end -- picks up a changed "grow from" setting
  for i, entry in ipairs(missing) do
    local f = icons[i]
    if not f then f = MakeIcon(); icons[i] = f end
    f.entry = entry
    f:SetSize(size, size)
    f:ClearAllPoints()
    f:SetPoint("LEFT", anchor, GROW_POINT[db.grow], SlotLeft(i, n, size), 0)
    f.tex:SetTexture(entry.icon or QUESTION_MARK)
    -- Names alternate below / above so neighbours can't run into each other; each may be as wide as its own
    -- icon plus the two half-neighbours, and wraps beyond that.
    f.label:ClearAllPoints()
    if i % 2 == 1 then
      f.label:SetPoint("TOP", f, "BOTTOM", 0, -6)
    else
      f.label:SetPoint("BOTTOM", f, "TOP", 0, 6)
    end
    f.label:SetWidth(2 * size + GAP)
    local minutes = expiring[entry]
    if minutes then -- still up, but running out: amber instead of red
      f.border:SetColorTexture(1, 0.65, 0, 1)
      f.label:SetTextColor(1, 0.75, 0.2)
      f.label:SetText(entry.name .. " (" .. minutes .. "m)")
    else
      f.border:SetColorTexture(1, 0.15, 0.15, 1)
      f.label:SetTextColor(1, 0.3, 0.3)
      f.label:SetText(entry.name)
    end
    f.label:SetShown(db.names)
    if minutes then -- not gone yet: steady and dimmed, never pulsing
      f.pulse:Stop()
      f:SetAlpha(0.5)
    elseif db.pulse then
      f:SetAlpha(1)
      if not f.pulse:IsPlaying() then f.pulse:Play() end
    else
      f.pulse:Stop()
      f:SetAlpha(1)
    end
    f:Show()
  end
  for i = n + 1, #icons do
    icons[i].entry = nil
    icons[i]:Hide()
  end
  anchor:Show()
  UpdateMouse()
  ApplyClicks()
end

------------------------------------------------------------------------------------------------
-- Click to cast
------------------------------------------------------------------------------------------------
-- The icons above are plain frames, free to change at any time. Casting needs secure buttons, which addon
-- code may not show, hide, move or re-target in combat. So the click layer is kept strictly apart:
--   * A fixed pool of invisible secure buttons, created once, laid over the icons. They are positioned against
--     UIParent, never against the icons: anchoring a secure frame to a plain one would lock that one in combat.
--   * Their parent is hidden by the game itself ([combat]), so nothing of ours runs at the combat transition
--     and reminders shown in combat are display-only. It also hides while Shift is held, which hands
--     shift-click / shift-drag to the plain icons underneath.
--   * ApplyClicks is the only place that touches the buttons. It writes what Render last decided and does
--     nothing in combat. Whatever changes the row sets clicksPending, which is only cleared by a successful
--     write -- so an update skipped in combat is simply still pending and gets written by the first
--     evaluation after combat (PLAYER_REGEN_ENABLED runs one).
local MAX_CLICKS = 8
local clickHost
local clicks = {}

local function BuildClicks()
  clickHost = CreateFrame("Frame", "BuffMinderClickHost", UIParent, "SecureHandlerStateTemplate")
  RegisterStateDriver(clickHost, "visibility", "[combat][mod:shift] hide; show")
  for i = 1, MAX_CLICKS do
    local b = CreateFrame("Button", "BuffMinderClick" .. i, clickHost, "SecureActionButtonTemplate")
    b:SetFrameStrata("HIGH")
    b:SetFrameLevel(anchor:GetFrameLevel() + 10)
    b:RegisterForClicks("LeftButtonDown", "LeftButtonUp") -- the game acts on one of them (ActionButtonUseKeyDown)
    b:SetAttribute("type", "spell")
    b:SetAttribute("unit", "player")
    b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    b:SetScript("OnEnter", function(self)
      if not self.spell then return end
      GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
      GameTooltip:SetText("Click to cast " .. self.spell, 1, 1, 1)
      GameTooltip:AddLine("Shift-click to stop tracking", 0.7, 0.7, 0.7)
      GameTooltip:AddLine("Shift-drag to move", 0.7, 0.7, 0.7)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:Hide()
    clicks[i] = b
  end
end

function ApplyClicks()
  if not clicksPending or not clickHost or InCombatLockdown() then return end
  clicksPending = false
  local n = #missing
  local size = db.size
  for i, b in ipairs(clicks) do
    local entry = db.click and missing[i]
    local spell = entry and CastableSpell(entry)
    if spell then
      b.spell = spell
      b:SetAttribute("spell", spell)
      b:SetSize(size, size)
      b:ClearAllPoints()
      b:SetPoint("LEFT", UIParent, "CENTER", db.x + SlotLeft(i, n, size), db.y)
      b:Show()
    else
      b.spell = nil
      b:Hide()
    end
  end
end

local function Build()
  anchor = CreateFrame("Frame", "BuffMinderAnchor", UIParent)
  anchor:SetSize(db.size, db.size)
  PlaceAnchor()
  anchor:SetFrameStrata("HIGH")
  anchor:SetMovable(true)
  anchor:SetClampedToScreen(true)
  anchor:Hide()
  BuildClicks()
end

------------------------------------------------------------------------------------------------
-- Evaluation
------------------------------------------------------------------------------------------------
-- calibrate: also refresh the in-combat detectors' calibration (the slow part; not needed on every event).
local function Run(calibrate)
  if not cdb or not anchor then return end
  wipe(missing)
  local trackingBuffs, trackingEnchants = #cdb.tracked > 0, next(cdb.enchants) ~= nil
  if (trackingBuffs or trackingEnchants)
      and not (UnitIsDeadOrGhost("player") or UnitOnTaxi("player") or (db.hideResting and IsResting())) then
    if trackingEnchants and not inCombat then AddMissingEnchants(missing) end
    if trackingBuffs then
      local byName, byId = ScanAuras()
      for _, entry in ipairs(cdb.tracked) do
        local probes = special[entry.name]
        local present, aura
        if probes and not Learned(entry.name) then
          present = true -- not learned: nothing to remind about
          probes = nil
        elseif byName then
          aura = FindAura(entry, byName, byId)
          present = aura ~= nil
        end
        if probes then
          if present == nil then
            present = Infer(entry.name, probes)
          elseif calibrate and not inCombat then
            Calibrate(entry.name, probes, present)
          end
        end
        -- Ordinary buffs only out of combat; ones with an in-combat detector whenever we know they're off.
        local minutes = aura and not inCombat and ExpiringMinutes(aura) or nil
        SetExpiring(entry, minutes)
        if minutes or (present == false and (probes or not inCombat)) then
          missing[#missing + 1] = entry
        end
      end
    end
  end
  Render()
end

-- For anything that changed what should be shown or how (tracking, settings, entering or leaving combat).
function Evaluate()
  renderForce = true
  Run(true)
end

------------------------------------------------------------------------------------------------
-- Slash command
------------------------------------------------------------------------------------------------
local function Show(v)
  if v == nil then return "|cff888888-|r" end
  return tostring(v)
end

local function Debug()
  local byName, byId = ScanAuras()
  Say("combat " .. tostring(inCombat) .. ", auras " .. (byName and "readable" or "|cffff5555secret|r"))
  local any = false
  for _, entry in ipairs(cdb.tracked) do
    local probes = special[entry.name]
    if probes then
      any = true
      local aura = byName and tostring(HasBuff(entry, byName, byId)) or "?"
      print(("  %s: aura says %s, probes say %s"):format(entry.name, aura, Show(Infer(entry.name, probes))))
      local cal = cdb.cal[entry.name] or {}
      for _, probe in ipairs(probes) do
        local c = cal[probe.key] or {}
        print(("    %s%s|r  now %s  on %s  off %s"):format(Trusted(c) and "|cff55ff55" or "|cff888888",
          probe.key, Show(Reading(probe)), Show(c.on), Show(c.off)))
      end
    end
  end
  if not any then print("  No tracked buff has an in-combat detector (only Shadowform does).") end
end

local function FindBuffByName(text)
  local byName = ScanAuras()
  if not byName then return end
  local want = text:lower()
  for name, aura in pairs(byName) do
    if name:lower() == want then return name, aura.spellId, aura.icon end
  end
end

local function Slash(msg)
  local cmd, rest = (msg or ""):match("^%s*(%S*)%s*(.-)%s*$")
  cmd = cmd:lower()
  if cmd == "list" then
    if #cdb.tracked == 0 and not next(cdb.enchants) then
      Say("nothing tracked. Shift-click one of your buffs to track it.")
      return
    end
    Say("tracking:")
    for _, e in ipairs(cdb.tracked) do print("  " .. e.name) end
    for kind in pairs(cdb.enchants) do print("  a weapon " .. KindLabel(kind) .. " on each weapon") end
  elseif cmd == "weapons" then
    -- Fallback for the shift-click: toggles the enchant kinds currently on either weapon.
    if not (ToggleEnchantsOn(16) or ToggleEnchantsOn(17)) then
      Say("put the poison or imbue on a weapon first, then run this again.")
    end
  elseif cmd == "add" and rest ~= "" then
    local name, id, icon = FindBuffByName(rest)
    if not name then -- not on us right now: track by the name as typed
      name = rest
      local info = C_Spell and C_Spell.GetSpellInfo and C_Spell.GetSpellInfo(rest)
      if info then name, id, icon = info.name or rest, info.spellID, info.iconID end
    end
    if FindTracked(name) then Say("already tracking " .. name .. ".") else Track(name, id, icon) end
  elseif cmd == "remove" and rest ~= "" then
    local want = rest:lower()
    for _, e in ipairs(cdb.tracked) do
      if e.name:lower() == want then Untrack(e.name) return end
    end
    Say("not tracking " .. rest .. ".")
  elseif cmd == "clear" then
    wipe(cdb.tracked)
    wipe(cdb.enchants)
    Say("tracking list cleared.")
    Evaluate()
  elseif cmd == "reset" then
    db.x, db.y = DEFAULTS.x, DEFAULTS.y
    PlaceAnchor()
    renderForce, clicksPending = true, true
    ApplyClicks()
    Say("position reset.")
  elseif cmd == "debug" then
    Debug()
  else
    Say("shift-click one of your buffs to track or untrack it. Shift-click a reminder to untrack, shift-drag to move.")
    print("  /buffminder list | add <buff> | remove <buff> | weapons | clear | reset | debug")
  end
end

------------------------------------------------------------------------------------------------
-- Settings panel (Esc > Options > AddOns > BuffMinder)
------------------------------------------------------------------------------------------------
local function RegisterSettings()
  if not (Settings and Settings.RegisterVerticalLayoutCategory) then return end
  local category = Settings.RegisterVerticalLayoutCategory("BuffMinder")

  local function Add(key, name)
    local setting = Settings.RegisterAddOnSetting(category, "BuffMinder_" .. key, key, BuffMinderDB,
      type(DEFAULTS[key]), name, DEFAULTS[key])
    setting:SetValueChangedCallback(Evaluate)
    return setting
  end

  if Settings.CreateSlider and Settings.CreateSliderOptions then
    local options = Settings.CreateSliderOptions(24, 128, 4)
    if MinimalSliderWithSteppersMixin then
      options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right)
    end
    Settings.CreateSlider(category, Add("size", "Icon size"), options, "Size of the missing-buff icons.")

    local expiry = Settings.CreateSliderOptions(0, 50, 5)
    if MinimalSliderWithSteppersMixin then
      expiry:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right, function(value)
        return value > 0 and (value .. "%") or "Off"
      end)
    end
    Settings.CreateSlider(category, Add("expirePct", "Warn before expiry"), expiry,
      "Also remind you when a tracked buff has this share of its full duration left, rounded to whole minutes. "
      .. "At 15%, a 30 minute buff warns with 5 minutes left and a 10 minute buff with 2. Buffs too short to "
      .. "reach a whole minute never warn. Out of combat only.")
  end
  Settings.CreateDropdown(category, Add("grow", "Grow from"), function()
    local c = Settings.CreateControlTextContainer()
    c:Add("center", "Middle")
    c:Add("left", "Left")
    c:Add("right", "Right")
    return c:GetData()
  end, "Which end of the row stays where you put it. From the left, more reminders extend to the right; "
    .. "from the right, to the left; from the middle, both ways.")
  Settings.CreateCheckbox(category, Add("names", "Show buff names"), "Show the buff's name under its icon.")
  Settings.CreateCheckbox(category, Add("pulse", "Pulse"), "Make the icons pulse.")
  Settings.CreateCheckbox(category, Add("click", "Click to cast"),
    "Out of combat, click a reminder to cast that buff on yourself. Off: reminders never take plain clicks.")
  Settings.CreateCheckbox(category, Add("hideResting", "Hide while resting"),
    "Don't show reminders in inns and cities.")

  Settings.RegisterAddOnCategory(category)
end

------------------------------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------------------------------
-- Events only ask for an evaluation; however many arrive, one runs per THROTTLE seconds.
local THROTTLE = 0.2
local requested = false
local function RunRequested()
  requested = false
  Run(false)
end
local function Request()
  if requested then return end
  requested = true
  C_Timer.After(THROTTLE, RunRequested)
end

-- In combat nothing is shown for ordinary buffs, so nothing is evaluated either -- unless a buff with an
-- in-combat detector is tracked. Only then do we listen to the (very frequent) events its probes depend on.
local PROBE_EVENTS = { "SPELL_UPDATE_USABLE", "UPDATE_SHAPESHIFT_FORM", "UPDATE_SHAPESHIFT_FORMS" }
local combatWatch = false

local function SetCombat(frame, on)
  inCombat = on
  combatWatch = false
  if on then
    for _, entry in ipairs(cdb.tracked) do
      if special[entry.name] then combatWatch = true break end
    end
  end
  for _, e in ipairs(PROBE_EVENTS) do
    if combatWatch then pcall(frame.RegisterEvent, frame, e) else pcall(frame.UnregisterEvent, frame, e) end
  end
  Evaluate()
end

local function Idle()
  return (inCombat and not combatWatch) or (#cdb.tracked == 0 and not next(cdb.enchants))
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:SetScript("OnEvent", function(self, event, arg1)
  if event == "ADDON_LOADED" then
    if arg1 ~= ADDON then return end
    BuffMinderDB = BuffMinderDB or {}
    db = BuffMinderDB
    for k, v in pairs(DEFAULTS) do if db[k] == nil then db[k] = v end end
    if not GROW_POINT[db.grow] then db.grow = DEFAULTS.grow end
    BuffMinderCharDB = BuffMinderCharDB or {}
    cdb = BuffMinderCharDB
    cdb.tracked = cdb.tracked or {}
    cdb.cal = cdb.cal or {}
    cdb.enchants = cdb.enchants or {}

    Build()
    RegisterSettings()
    SLASH_BUFFMINDER1 = "/buffminder"
    SlashCmdList.BUFFMINDER = Slash
    self:RegisterEvent("PLAYER_LOGIN")
  elseif event == "PLAYER_LOGIN" then
    BuildSpecials()
    HookTooltip()
    self:RegisterUnitEvent("UNIT_AURA", "player")
    self:RegisterUnitEvent("UNIT_INVENTORY_CHANGED", "player")
    for _, e in ipairs({ "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "PLAYER_ENTERING_WORLD", "PLAYER_DEAD",
      "PLAYER_ALIVE", "PLAYER_UNGHOST", "PLAYER_UPDATE_RESTING", "MODIFIER_STATE_CHANGED",
      "PLAYER_EQUIPMENT_CHANGED", "WEAPON_ENCHANT_CHANGED" }) do
      pcall(self.RegisterEvent, self, e)
    end
    if not pcall(self.RegisterEvent, self, "GLOBAL_MOUSE_DOWN") then
      Say("this client can't report shift-clicks; use /buffminder add <buff> instead.")
    end
    -- Safety net (taxi, expiring weapon enchants, missed events); also keeps the calibration fresh.
    C_Timer.NewTicker(2, function()
      if not Idle() then Run(true) end
    end)
    SetCombat(self, InCombatLockdown() and true or false)
  elseif event == "GLOBAL_MOUSE_DOWN" then
    OnGlobalMouseDown(arg1)
  elseif event == "MODIFIER_STATE_CHANGED" then
    UpdateMouse()
  elseif event == "PLAYER_REGEN_DISABLED" then
    SetCombat(self, true)
  elseif event == "PLAYER_REGEN_ENABLED" then
    SetCombat(self, false)
  elseif not Idle() then
    Request()
  end
end)
