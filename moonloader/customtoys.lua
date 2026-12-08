-- customtoys.lua (v1.0.0) - custom toy (attachment) loader + in-game gizmo editor
-- MoonLoader script for SA-MP 0.3.7 (DL) / GTA SA 1.0 US. Needs customskins_core.dll (new build).
-- Put NAME.dff + NAME.txd pairs in <GTA folder>\custom_toys\ (sub-folders are fine).
--
--   /toys (/toymenu)      menu: worn toys, add, sets, options
--   /toy <name>           wear / remove a toy by (partial) name
--   /toyedit [name]       open the gizmo editor for a worn toy
--   /toyclear             remove all toys
--   /toyset <name>        wear a saved set      /toyset save <name>      /toyset del <name>
--
-- Editor: drag an axis (red X / green Y / blue Z) with the left mouse button.
--   Hold RIGHT mouse to turn the camera. Hold SHIFT while dragging to snap.
--   Buttons: MOVE / ROTATE / SCALE / BONE / VALUES / RESET / SAVE / CLOSE.
-- Toy positions are saved per outfit (per custom skin / per vanilla skin id), so the same
-- hat can sit right on every skin you own. Client-side only: other players don't see toys.

script_name("CustomToys")
script_author("draft")
script_version("1.0.0")

local ffi    = require("ffi")
local bit    = require("bit")
local lfs    = require("lfs")
local inicfg = require("inicfg")

local FOLDER   = getGameDirectory() .. "\\custom_toys"
local INI_FILE = "CustomToys.ini"
local DLL_PATH = getGameDirectory() .. "\\moonloader\\lib\\customskins_core.dll"

local TOY_BASE     = 380 -- must match TOY_BASE in the DLL
local MAX_TOYS     = 6   -- must be <= TOY_COUNT in the DLL
local HEADING_SIGN = 1   -- set to -1 if toys swing the wrong way when you turn around

local cfg = inicfg.load({
    settings = { autoWear = true },
    worn     = { list = "" },
    sets     = {},
}, INI_FILE)
cfg.settings = cfg.settings or { autoWear = true }
cfg.worn = cfg.worn or { list = "" }
cfg.sets = cfg.sets or {}
inicfg.save(cfg, INI_FILE)

ffi.cdef[[ int CS_AddToy(const char* dff, const char* txd, const char* name, int baseModel, int protectMask); ]]
local core
do
    local ok, lib = pcall(ffi.load, DLL_PATH)
    if not ok then
        print("[CustomToys] cannot load " .. DLL_PATH .. ": " .. tostring(lib))
    else
        local has = pcall(function() return lib.CS_AddToy end)
        if has then core = lib
        else print("[CustomToys] customskins_core.dll is the OLD build (no CS_AddToy) - rebuild it") end
    end
end

local ERR = {
    [-1] = "bad arguments", [-2] = "no free toy slots", [-3] = "txd slot",
    [-4] = "txd failed to load", [-5] = "AddPedModel failed",
    [-6] = "cannot open dff", [-7] = "dff has no clump", [-8] = "engine exception (caught)",
}

-- SA-MP style bone list -> game bone ids
local BONES = {
    { "Head", 5 }, { "Neck", 4 }, { "Jaw", 8 }, { "Spine", 3 }, { "Pelvis", 1 },
    { "L Clavicle", 31 }, { "R Clavicle", 21 }, { "L Upper arm", 32 }, { "R Upper arm", 22 },
    { "L Forearm", 33 }, { "R Forearm", 23 }, { "L Hand", 34 }, { "R Hand", 24 },
    { "L Thigh", 41 }, { "R Thigh", 51 }, { "L Calf", 42 }, { "R Calf", 52 },
    { "L Foot", 43 }, { "R Foot", 53 },
}
local function boneName(id)
    for _, b in ipairs(BONES) do if b[2] == id then return b[1] end end
    return "Root"
end
local function nextBone(id, step)
    local idx = 1
    for i, b in ipairs(BONES) do if b[2] == id then idx = i break end end
    idx = ((idx - 1 + step) % #BONES) + 1
    return BONES[idx][2]
end

local function log(s) print("[CustomToys] " .. s) end
local function say(s) sampAddChatMessage("{66CCFF}[CustomToys]{FFFFFF} " .. s, -1) end
local function trim(s) return (tostring(s or ""):match("^%s*(.-)%s*$")) end
local function round4(v) return math.floor(v * 10000 + 0.5) / 10000 end

local toys = {}                 -- worn toys (see wearToy)
local ed = { open = false, toy = nil, mode = "move", drag = nil, lmbPrev = false, cursorOn = false }
local font
local menuOpen = false

-- ---------------------------------------------------------------
-- bone position (CPed::GetBonePosition, 1.0 US). Orientation follows the ped's heading.
-- ---------------------------------------------------------------
local getBoneFn = ffi.cast("void(__thiscall*)(void*, float*, int, bool)", 0x5E4280)
local vec = ffi.new("float[3]")
local boneOk = true

local function bonePos(bone)
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    if boneOk and bone and bone > 0 then
        local ok = pcall(function()
            getBoneFn(ffi.cast("void*", getCharPointer(PLAYER_PED)), vec, bone, true)
        end)
        if ok then
            local x, y, z = vec[0], vec[1], vec[2]
            if x == x and y == y and z == z then
                local dx, dy, dz = x - px, y - py, z - pz
                if dx * dx + dy * dy + dz * dz < 9 then return x, y, z end -- sane: within 3m
            end
        else
            boneOk = false
            log("bone call failed, falling back to the ped origin")
        end
    end
    return px, py, pz
end

-- ---------------------------------------------------------------
-- toy catalog
-- ---------------------------------------------------------------
local catalog = nil

local function txdFor(dffPath)
    local base = dffPath:sub(1, -5)
    for _, ext in ipairs({ ".txd", ".TXD", ".Txd" }) do
        if lfs.attributes(base .. ext) then return base .. ext end
    end
end

local function scanDir(dir, out)
    for f in lfs.dir(dir) do
        if f ~= "." and f ~= ".." then
            local p = dir .. "\\" .. f
            local a = lfs.attributes(p)
            if a and a.mode == "directory" then
                scanDir(p, out)
            else
                local n = f:match("^(.+)%.[dD][fF][fF]$")
                if n then
                    local txd = txdFor(p)
                    if txd then out[#out + 1] = { name = n, dff = p, txd = txd } end
                end
            end
        end
    end
end

local function getCatalog(force)
    if catalog and not force then return catalog end
    catalog = {}
    if not lfs.attributes(FOLDER) then lfs.mkdir(FOLDER) end
    pcall(scanDir, FOLDER, catalog)
    table.sort(catalog, function(a, b) return a.name:lower() < b.name:lower() end)
    return catalog
end

-- returns (toy, matches); toy is nil when nothing / more than one thing matches
local function findToy(q, exactOnly)
    q = trim(q):lower()
    if q == "" then return nil, {} end
    local exact, pre, sub = {}, {}, {}
    for _, f in ipairs(getCatalog()) do
        local n = f.name:lower()
        if n == q then exact[#exact + 1] = f
        elseif not exactOnly then
            if n:sub(1, #q) == q then pre[#pre + 1] = f
            elseif n:find(q, 1, true) then sub[#sub + 1] = f end
        end
    end
    if #exact >= 1 then return exact[1], exact end
    if #pre == 1 then return pre[1], pre end
    if #pre == 0 and #sub == 1 then return sub[1], sub end
    local all = {}
    for _, l in ipairs({ pre, sub }) do for _, f in ipairs(l) do all[#all + 1] = f end end
    return nil, all
end

-- ---------------------------------------------------------------
-- per-outfit settings
-- ---------------------------------------------------------------
-- outfit context: the custom skin being worn (from CustomSkins.ini) or the vanilla skin id
local function skinContext()
    local m = doesCharExist(PLAYER_PED) and getCharModel(PLAYER_PED) or -1
    if m >= 312 and m <= 319 then
        local ok, c = pcall(inicfg.load, nil, "CustomSkins.ini")
        local nm = ok and c and c.settings and c.settings.savedSkin
        if nm and tostring(nm) ~= "" then return "c_" .. tostring(nm):lower() end
    end
    return "s_" .. tostring(m)
end

local function sec(name, ctx)
    return "T_" .. (tostring(name):lower():gsub("[^%w]", "_")) .. "__" .. (tostring(ctx):gsub("[^%w]", "_"))
end

local function loadSettings(t, ctx)
    local s = cfg[sec(t.name, ctx)] or cfg[sec(t.name, "default")]
    if not s then return false end
    t.bone  = tonumber(s.bone) or 5
    t.x, t.y, t.z = tonumber(s.x) or 0, tonumber(s.y) or 0, tonumber(s.z) or 0
    t.rx, t.ry, t.rz = tonumber(s.rx) or 0, tonumber(s.ry) or 0, tonumber(s.rz) or 0
    t.scale = tonumber(s.scale) or 1
    return true
end

local function snapshot(t)
    return { bone = t.bone, x = round4(t.x), y = round4(t.y), z = round4(t.z),
             rx = round4(t.rx), ry = round4(t.ry), rz = round4(t.rz), scale = round4(t.scale) }
end

local function saveSettings(t, ctx)
    cfg[sec(t.name, ctx)] = snapshot(t)
    if not cfg[sec(t.name, "default")] then cfg[sec(t.name, "default")] = snapshot(t) end
    inicfg.save(cfg, INI_FILE)
end

local function saveWorn()
    local names = {}
    for _, t in ipairs(toys) do names[#names + 1] = t.name end
    cfg.worn.list = table.concat(names, ";")
    inicfg.save(cfg, INI_FILE)
end

-- ---------------------------------------------------------------
-- wearing toys (run inside a lua thread: uses wait via loadAllModelsNow)
-- ---------------------------------------------------------------
local function protectMask()
    local m = 0
    for _, t in ipairs(toys) do
        local b = (t.modelId or 0) - TOY_BASE
        if b >= 0 and b < 31 then m = bit.bor(m, bit.lshift(1, b)) end
    end
    return m
end

local function applyScale(t)
    if t.obj and t.appliedScale ~= t.scale then
        pcall(setObjectScale, t.obj, t.scale)
        t.appliedScale = t.scale
    end
end

local function findWorn(name)
    for _, t in ipairs(toys) do
        if t.name:lower() == tostring(name):lower() then return t end
    end
end

local function wearToy(f, silent)
    local have = findWorn(f.name)
    if have then
        if not silent then say(f.name .. " is already worn") end
        return have
    end
    if #toys >= MAX_TOYS then say("max " .. MAX_TOYS .. " toys at once - remove one first") return nil end
    if not core then say("{FF5555}customskins_core.dll missing or old - rebuild it") return nil end
    if not doesCharExist(PLAYER_PED) then return nil end

    local ok, id = pcall(core.CS_AddToy, f.dff, f.txd, f.name, 0, protectMask())
    if not ok then say("error: " .. tostring(id)) return nil end
    if id < 0 then say("failed: " .. (ERR[id] or ("error " .. id))) return nil end

    requestModel(id)
    loadAllModelsNow()
    local x, y, z = getCharCoordinates(PLAYER_PED)
    local obj = createObject(id, x, y, z)
    pcall(setObjectCollision, obj, false)

    local t = { name = f.name, dff = f.dff, txd = f.txd, modelId = id, obj = obj,
                bone = 5, x = 0, y = 0, z = 0, rx = 0, ry = 0, rz = 0, scale = 1,
                visible = true, wpos = { x, y, z } }
    loadSettings(t, skinContext())
    applyScale(t)
    toys[#toys + 1] = t
    saveWorn()
    if not silent then say("wearing " .. f.name .. " {AAAAAA}(" .. boneName(t.bone) .. ") - /toyedit to adjust") end
    return t
end

local closeEditor -- forward declaration

local function removeToy(t, silent)
    if ed.toy == t then closeEditor() end
    if t.obj and doesObjectExist(t.obj) then deleteObject(t.obj) end
    for i, v in ipairs(toys) do
        if v == t then table.remove(toys, i) break end
    end
    saveWorn()
    if not silent then say("removed " .. t.name) end
end

local function clearToys()
    while #toys > 0 do removeToy(toys[#toys], true) end
end

local function updateToy(t)
    if not t.obj or not doesObjectExist(t.obj) then return end
    local px, py, pz = bonePos(t.bone)
    local hd = getCharHeading(PLAYER_PED) * HEADING_SIGN
    local h = math.rad(hd)
    local c, s = math.cos(h), math.sin(h)
    local wx = px + c * t.x - s * t.y
    local wy = py + s * t.x + c * t.y
    local wz = pz + t.z
    t.wpos[1], t.wpos[2], t.wpos[3] = wx, wy, wz
    t.heading = h
    setObjectCoordinates(t.obj, wx, wy, wz)
    setObjectRotation(t.obj, t.rx, t.ry, t.rz + hd)
    pcall(setObjectVisible, t.obj, t.visible)
    applyScale(t)
end

-- ---------------------------------------------------------------
-- dialog helpers
-- ---------------------------------------------------------------
local DLG, DLG_IN = 7401, 7402

local function showAndWait(id, title, text, b1, b2, style)
    sampShowDialog(id, title, text, b1, b2, style)
    local t0 = os.clock()
    while true do
        wait(0)
        local got, btn, idx, input = sampHasDialogRespond(id)
        if got then return btn, idx, input end
        if not sampIsDialogActive() and os.clock() - t0 > 0.5 then return nil end
    end
end

local function askInput(title, text)
    local btn, _, input = showAndWait(DLG_IN, title, text, "OK", "Cancel", 1)
    if btn == 1 then return trim(input) end
    return nil
end

-- ---------------------------------------------------------------
-- gizmo editor
-- ---------------------------------------------------------------
local AXES = {
    { key = "x", color = 0xFFFF4444, label = "X" },
    { key = "y", color = 0xFF44DD44, label = "Y" },
    { key = "z", color = 0xFF4488FF, label = "Z" },
}
local BUTTONS = {
    { id = "move", label = "MOVE" }, { id = "rot", label = "ROTATE" }, { id = "scale", label = "SCALE" },
    { id = "bone", label = "BONE" }, { id = "vals", label = "VALUES" }, { id = "reset", label = "RESET" },
    { id = "save", label = "SAVE" }, { id = "close", label = "CLOSE" },
}
local BTN_W, BTN_H, BTN_GAP, AXIS_LEN = 62, 26, 4, 0.5

local function w2s(x, y, z)
    if not isPointOnScreen(x, y, z, 0.0) then return nil end
    return convert3DCoordsToScreen(x, y, z)
end

local function distSeg(px, py, ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    local l2 = dx * dx + dy * dy
    local u = l2 > 0 and ((px - ax) * dx + (py - ay) * dy) / l2 or 0
    if u < 0 then u = 0 elseif u > 1 then u = 1 end
    local cx, cy = ax + dx * u, ay + dy * u
    return math.sqrt((px - cx) ^ 2 + (py - cy) ^ 2)
end

local function openEditor(t)
    if not t then say("no toy to edit - wear one first (/toys)") return end
    ed.open, ed.toy, ed.drag, ed.mode, ed.lmbPrev = true, t, nil, "move", true
    say("editor: drag the axes. Hold {FFFFFF}right mouse{66CCFF} to turn the camera.")
end

closeEditor = function()
    if not ed.open then return end
    local t = ed.toy
    ed.open, ed.toy, ed.drag = false, nil, nil
    if ed.cursorOn then pcall(sampToggleCursor, false); ed.cursorOn = false end
    if t then
        saveSettings(t, skinContext())
        say("saved " .. t.name .. " for this outfit")
    end
end

local function editValues(t)
    local txt = string.format("Current:\nx %.3f  y %.3f  z %.3f\nrx %.1f  ry %.1f  rz %.1f\nscale %.2f\n\n"
        .. "Type 7 numbers: x y z rx ry rz scale", t.x, t.y, t.z, t.rx, t.ry, t.rz, t.scale)
    local inp = askInput("Toy values: " .. t.name, txt)
    if not inp then return end
    local n = {}
    for v in inp:gmatch("[%-%d%.]+") do n[#n + 1] = tonumber(v) end
    if #n < 7 or not n[1] then say("need 7 numbers: x y z rx ry rz scale") return end
    t.x, t.y, t.z, t.rx, t.ry, t.rz = n[1], n[2], n[3], n[4], n[5], n[6]
    t.scale = math.max(0.05, n[7])
end

local function pressButton(id, t)
    if id == "move" or id == "rot" or id == "scale" then
        ed.mode = id
    elseif id == "bone" then
        t.bone = nextBone(t.bone, isKeyDown(0x10) and -1 or 1)
    elseif id == "vals" then
        lua_thread.create(function() editValues(t) end)
    elseif id == "reset" then
        t.x, t.y, t.z, t.rx, t.ry, t.rz, t.scale = 0, 0, 0, 0, 0, 0, 1
    elseif id == "save" then
        saveSettings(t, skinContext())
        say("saved " .. t.name .. " for this outfit")
    elseif id == "close" then
        closeEditor()
    end
end

local function editorFrame()
    if not ed.open then return end
    local t = ed.toy
    if not t or not t.obj or not doesObjectExist(t.obj) then closeEditor() return end

    -- mouse cursor on; holding the right button hides it so the camera can be turned
    local rmb = isKeyDown(0x02)
    if rmb and ed.cursorOn then ed.cursorOn = false; pcall(sampToggleCursor, false)
    elseif not rmb and not ed.cursorOn then ed.cursorOn = true; pcall(sampToggleCursor, true) end

    local sw, sh = getScreenResolution()
    local W = t.wpos
    local h = t.heading or 0
    local c, s = math.cos(h), math.sin(h)
    local dirs = { x = { c, s, 0 }, y = { -s, c, 0 }, z = { 0, 0, 1 } }

    -- gizmo
    local ox, oy = w2s(W[1], W[2], W[3])
    local tips = {}
    if ox then
        for _, ax in ipairs(AXES) do
            local d = dirs[ax.key]
            local tx, ty = w2s(W[1] + d[1] * AXIS_LEN, W[2] + d[2] * AXIS_LEN, W[3] + d[3] * AXIS_LEN)
            if tx then
                renderDrawLine(ox, oy, tx, ty, 3, ax.color)
                if ed.mode == "move" then renderDrawBox(tx - 5, ty - 5, 10, 10, ax.color)
                elseif ed.mode == "rot" then
                    renderDrawLine(tx - 7, ty, tx + 7, ty, 3, ax.color)
                    renderDrawLine(tx, ty - 7, tx, ty + 7, 3, ax.color)
                else renderDrawBox(tx - 6, ty - 6, 12, 12, 0xFFFFFFFF); renderDrawBox(tx - 4, ty - 4, 8, 8, ax.color) end
                renderFontDrawText(font, ax.label, tx + 8, ty - 8, ax.color)
                tips[ax.key] = { tx, ty }
            end
        end
        renderDrawBox(ox - 4, oy - 4, 8, 8, 0xFFFFFFFF)
    end

    -- toolbar (to the right of the gizmo, kept on screen)
    local totalW = #BUTTONS * (BTN_W + BTN_GAP)
    local bx = math.max(8, math.min(sw - totalW - 8, (ox or sw / 2) + 50))
    local by = math.max(30, math.min(sh - BTN_H - 8, (oy or sh / 2) - BTN_H / 2))
    local info = string.format("%s | %s | x%.2f y%.2f z%.2f | r%.0f %.0f %.0f | s%.2f",
        t.name, boneName(t.bone), t.x, t.y, t.z, t.rx, t.ry, t.rz, t.scale)
    renderFontDrawText(font, info, bx, by - 20, 0xFFFFFFFF)

    local mx, my = getCursorPos()
    local rects = {}
    for i, b in ipairs(BUTTONS) do
        local x = bx + (i - 1) * (BTN_W + BTN_GAP)
        local on = (b.id == ed.mode)
        local hover = ed.cursorOn and mx >= x and mx <= x + BTN_W and my >= by and my <= by + BTN_H
        renderDrawBox(x, by, BTN_W, BTN_H, on and 0xCC2E8B57 or (hover and 0xCC555555 or 0xCC222222))
        renderFontDrawText(font, b.label, x + 6, by + 5, 0xFFFFFFFF)
        rects[i] = { x, by, b.id }
    end
    renderFontDrawText(font, "LMB: drag axis | RMB: camera | SHIFT: snap", 12, sh - 28, 0xFFCCCCCC)

    if not ed.cursorOn or sampIsDialogActive() then ed.lmbPrev = true return end

    -- input
    local lmb = isKeyDown(0x01)
    local pressed = lmb and not ed.lmbPrev
    ed.lmbPrev = lmb

    if pressed then
        local hit
        for _, r in ipairs(rects) do
            if mx >= r[1] and mx <= r[1] + BTN_W and my >= r[2] and my <= r[2] + BTN_H then hit = r[3] break end
        end
        if hit then
            pressButton(hit, t)
        elseif ox then
            local best, bestD
            for key, tip in pairs(tips) do
                local len = math.sqrt((tip[1] - ox) ^ 2 + (tip[2] - oy) ^ 2)
                local d = distSeg(mx, my, ox, oy, tip[1], tip[2])
                if len > 10 and d < 14 and (not bestD or d < bestD) then best, bestD = key, d end
            end
            if best then
                local tip = tips[best]
                local vx, vy = tip[1] - ox, tip[2] - oy
                local len = math.sqrt(vx * vx + vy * vy)
                ed.drag = { key = best, mx0 = mx, my0 = my, ux = vx / len, uy = vy / len, pxPerM = len / AXIS_LEN,
                            start = { x = t.x, y = t.y, z = t.z, rx = t.rx, ry = t.ry, rz = t.rz, scale = t.scale } }
            end
        end
    end

    if ed.drag then
        if not lmb then
            ed.drag = nil
        else
            local d = ed.drag
            local proj = (mx - d.mx0) * d.ux + (my - d.my0) * d.uy
            local snap = isKeyDown(0x10)
            if ed.mode == "move" then
                local v = d.start[d.key] + proj / d.pxPerM
                if snap then v = math.floor(v / 0.05 + 0.5) * 0.05 end
                t[d.key] = v
            elseif ed.mode == "rot" then
                local k = "r" .. d.key
                local v = d.start[k] + proj * 0.6
                if snap then v = math.floor(v / 5 + 0.5) * 5 end
                t[k] = v
            else
                local v = math.max(0.05, d.start.scale * (1 + proj / 150))
                if snap then v = math.floor(v / 0.05 + 0.5) * 0.05 end
                t.scale = math.max(0.05, v)
            end
        end
    end
end

-- ---------------------------------------------------------------
-- sets (saved outfits of toys)
-- ---------------------------------------------------------------
local function setKey(name) return (trim(name):lower():gsub("[^%w]", "_")) end

local function saveSet(name)
    local k = setKey(name)
    if k == "" then say("give the set a name") return end
    local names = {}
    for _, t in ipairs(toys) do names[#names + 1] = t.name end
    cfg.sets[k] = table.concat(names, ";")
    inicfg.save(cfg, INI_FILE)
    say("saved set '" .. k .. "' (" .. #names .. " toys)")
end

local function wearSet(name)
    local k = setKey(name)
    local list = cfg.sets[k]
    if list == nil then say("no set called '" .. k .. "'") return end
    clearToys()
    local n = 0
    for nm in tostring(list):gmatch("[^;]+") do
        local f = findToy(nm, true)
        if f and wearToy(f, true) then n = n + 1 end
    end
    say("set '" .. k .. "': " .. n .. " toy(s)")
end

local function deleteSet(name)
    local k = setKey(name)
    if cfg.sets[k] == nil then say("no set called '" .. k .. "'") return end
    cfg.sets[k] = nil
    inicfg.save(cfg, INI_FILE)
    say("deleted set '" .. k .. "'")
end

-- ---------------------------------------------------------------
-- menu
-- ---------------------------------------------------------------
local PAGE = 30

-- pick a toy from the catalog; returns a catalog entry or nil
local function pickToy(initQuery)
    local query = initQuery and trim(initQuery) ~= "" and trim(initQuery) or nil
    local page = 1
    while true do
        local list = {}
        for _, f in ipairs(getCatalog()) do
            if not query or f.name:lower():find(query:lower(), 1, true) then list[#list + 1] = f end
        end
        local pages = math.max(1, math.ceil(#list / PAGE))
        if page > pages then page = pages end
        local rows, acts = {}, {}
        local function add(t, a) rows[#rows + 1] = t; acts[#acts + 1] = a end
        add("{55AAFF}[Search by name]", { k = "search" })
        if query then add("{FFCC00}<< Clear search", { k = "clear" }) end
        if page > 1 then add("{AAAAAA}<< Previous page", { k = "prev" }) end
        if page < pages then add("{AAAAAA}>> Next page", { k = "next" }) end
        for i = (page - 1) * PAGE + 1, math.min(#list, page * PAGE) do
            local f = list[i]
            local on = findWorn(f.name) ~= nil
            add((on and "{55FF55}" or "{FFFFFF}") .. f.name .. (on and " [worn]" or ""), { k = "pick", f = f })
        end
        if #list == 0 then add("{888888}(no toys found in " .. FOLDER .. ")", { k = "noop" }) end
        local title = "Add toy" .. (query and (": '" .. query .. "'") or "") .. "  [" .. page .. "/" .. pages .. "]"
        local btn, idx = showAndWait(DLG, title, table.concat(rows, "\n"), "Select", "Back", 2)
        if btn ~= 1 then return nil end
        local a = acts[(idx or -1) + 1]
        if not a then return nil end
        if a.k == "pick" then return a.f
        elseif a.k == "prev" then page = page - 1
        elseif a.k == "next" then page = page + 1
        elseif a.k == "clear" then query, page = nil, 1
        elseif a.k == "search" then
            local q = askInput("Add toy: search", "Type part of the toy name:")
            if q and q ~= "" then query, page = q, 1 end
        end
    end
end

-- actions for one worn toy; returns true if the menu should close
local function toyActions(t)
    local rows = {
        "{55FF55}Edit with gizmo",
        "Bone: {FFDD55}" .. boneName(t.bone) .. " {888888}(next)",
        (t.visible and "Hide" or "Show") .. " toy",
        "{FF5555}Remove",
    }
    local btn, idx = showAndWait(DLG, "Toy: " .. t.name, table.concat(rows, "\n"), "Select", "Back", 2)
    if btn ~= 1 then return false end
    if idx == 0 then openEditor(t) return true
    elseif idx == 1 then t.bone = nextBone(t.bone, 1); saveSettings(t, skinContext())
    elseif idx == 2 then t.visible = not t.visible
    elseif idx == 3 then removeToy(t) end
    return false
end

local function setsMenu()
    while true do
        local rows, acts = { "{55AAFF}[Save current toys as a set]" }, { { k = "save" } }
        local keys = {}
        for k in pairs(cfg.sets) do keys[#keys + 1] = k end
        table.sort(keys)
        for _, k in ipairs(keys) do
            rows[#rows + 1] = "{FFFFFF}" .. k .. " {888888}(" .. tostring(cfg.sets[k]):gsub(";", ", ") .. ")"
            acts[#acts + 1] = { k = "wear", name = k }
        end
        local btn, idx = showAndWait(DLG, "Toy sets (select = wear)", table.concat(rows, "\n"), "Select", "Back", 2)
        if btn ~= 1 then return false end
        local a = acts[(idx or -1) + 1]
        if not a then return false end
        if a.k == "save" then
            local n = askInput("Save toy set", "Set name:")
            if n and n ~= "" then saveSet(n) end
        else
            wearSet(a.name)
            return true
        end
    end
end

local function menuLoop(initQuery)
    if initQuery then
        local f = pickToy(initQuery)
        if f then wearToy(f, false) end
        return
    end
    while true do
        local rows, acts = {}, {}
        local function add(t, a) rows[#rows + 1] = t; acts[#acts + 1] = a end
        add("{CCCCCC}Outfit: {AAAAAA}" .. skinContext() .. "  {888888}| Worn: " .. #toys .. "/" .. MAX_TOYS
            .. (core and "" or " {FF5555}| DLL MISSING/OLD"), { k = "noop" })
        for _, t in ipairs(toys) do
            add((t.visible and "{55FF55}" or "{888888}") .. t.name .. " {888888}[" .. boneName(t.bone) .. "]", { k = "toy", t = t })
        end
        if #toys == 0 then add("{888888}(no toys worn)", { k = "noop" }) end
        add("{55AAFF}[Add toy (" .. #getCatalog() .. " available)]", { k = "add" })
        add("{FFDD55}[Sets]", { k = "sets" })
        if #toys > 0 then add("{FF5555}[Remove all toys]", { k = "clear" }) end
        add("{AAAAAA}[Auto-wear on join: " .. (cfg.settings.autoWear and "ON" or "OFF") .. "]", { k = "auto" })
        add("{AAAAAA}[Rescan toys]", { k = "rescan" })

        local btn, idx = showAndWait(DLG, "CustomToys", table.concat(rows, "\n"), "Select", "Close", 2)
        if btn ~= 1 then return end
        local a = acts[(idx or -1) + 1]
        if not a then return end
        if a.k == "toy" then
            if toyActions(a.t) then return end
        elseif a.k == "add" then
            local f = pickToy()
            if f then wearToy(f, false) end
        elseif a.k == "sets" then
            if setsMenu() then return end
        elseif a.k == "clear" then
            clearToys()
        elseif a.k == "auto" then
            cfg.settings.autoWear = not cfg.settings.autoWear
            inicfg.save(cfg, INI_FILE)
        elseif a.k == "rescan" then
            getCatalog(true)
        end
    end
end

local function openMenu(initQuery)
    if menuOpen then return end
    menuOpen = true
    lua_thread.create(function()
        local ok, err = pcall(menuLoop, initQuery)
        menuOpen = false
        if not ok then
            log("menu error: " .. tostring(err))
            say("menu error, see moonloader.log")
        end
    end)
end

-- ---------------------------------------------------------------
-- main
-- ---------------------------------------------------------------
local function cmdToy(arg)
    arg = trim(arg)
    if arg == "" then openMenu() return end
    local f, hits = findToy(arg)
    if not f then
        if #hits == 0 then say("no toy matches '" .. arg .. "'")
        else say(#hits .. " toys match '" .. arg .. "' {AAAAAA}- opening the list"); openMenu(arg) end
        return
    end
    local worn = findWorn(f.name)
    if worn then removeToy(worn) else wearToy(f, false) end
end

local function cmdEdit(arg)
    arg = trim(arg)
    local t
    if arg == "" then t = toys[#toys]
    else
        local f = findToy(arg)
        t = f and findWorn(f.name)
        if not t then
            for _, w in ipairs(toys) do
                if w.name:lower():find(arg:lower(), 1, true) then t = w break end
            end
        end
    end
    if not t then say("that toy isn't worn - use /toy <name> first") return end
    openEditor(t)
end

local function cmdSet(arg)
    arg = trim(arg)
    local sub, rest = arg:match("^(%S+)%s*(.*)$")
    if not sub then
        local keys = {}
        for k in pairs(cfg.sets) do keys[#keys + 1] = k end
        table.sort(keys)
        say(#keys > 0 and ("sets: " .. table.concat(keys, ", ")) or "no sets yet: /toyset save <name>")
    elseif sub:lower() == "save" then saveSet(rest)
    elseif sub:lower() == "del" then deleteSet(rest)
    else wearSet(arg) end
end

function main()
    while not isSampAvailable() do wait(100) end
    font = renderCreateFont("Arial", 9, 5)
    getCatalog(true)
    log("v1.0.0 started, dll " .. (core and "ok" or "MISSING/OLD") .. ", " .. #getCatalog() .. " toys")
    if not core then say("{FF5555}customskins_core.dll missing or old in moonloader\\lib") end

    sampRegisterChatCommand("toys",     function() openMenu() end)
    sampRegisterChatCommand("toymenu",  function() openMenu() end)
    sampRegisterChatCommand("toy",      function(a) lua_thread.create(function() cmdToy(a) end) end)
    sampRegisterChatCommand("toyedit",  function(a) cmdEdit(a) end)
    sampRegisterChatCommand("toyclear", function() lua_thread.create(function() clearToys(); say("all toys removed") end) end)
    sampRegisterChatCommand("toyset",   function(a) lua_thread.create(function() cmdSet(a) end) end)

    -- wear the toys from last session once spawned
    if cfg.settings.autoWear and core and trim(cfg.worn.list) ~= "" then
        while not doesCharExist(PLAYER_PED) or not sampIsLocalPlayerSpawned() do wait(100) end
        wait(800)
        local names = tostring(cfg.worn.list)
        for nm in names:gmatch("[^;]+") do
            local f = findToy(nm, true)
            if f then wearToy(f, true) end
        end
    end

    local lastCtx, nextCheck = skinContext(), 0
    while true do
        wait(0)
        if doesCharExist(PLAYER_PED) then
            for _, t in ipairs(toys) do updateToy(t) end
            if os.clock() > nextCheck then
                nextCheck = os.clock() + 0.5
                local ctx = skinContext()
                if ctx ~= lastCtx then
                    lastCtx = ctx
                    for _, t in ipairs(toys) do loadSettings(t, ctx) end -- outfit changed: use its saved fit
                end
            end
        end
        editorFrame()
    end
end

function onScriptTerminate(scr, quitGame)
    if scr == script.this then
        for _, t in ipairs(toys) do
            if t.obj and doesObjectExist(t.obj) then pcall(deleteObject, t.obj) end
        end
        if ed.cursorOn then pcall(sampToggleCursor, false) end
    end
end
