-- customskins.lua (v1.4.0) - uses customskins_core.dll to add NEW ped ids
-- MoonLoader script for SA-MP 0.3.7 (DL) / GTA SA 1.0 US
-- Unlimited skins (the DLL recycles model ids), so no slot counters anywhere.
-- Quick outfit changing:
--   /skins (/skinmenu)  home menu: current, recent, favorites, browse, search
--   /skin <name>        wear by (partial) name        /skin off  (or /skinoff)
--   /skinback           swap to the last skin you wore (toggle between two outfits)
--   /skinnext /skinprev cycle through your favorites
--   /skinfav            favorite / unfavorite the current skin

script_name("CustomSkins")
script_author("draft")
script_version("1.4.0")

local ffi    = require("ffi")
local lfs    = require("lfs")
local inicfg = require("inicfg")

local FOLDER   = getGameDirectory() .. "\\custom_models"
local INI_FILE = "CustomSkins.ini"
local DLL_PATH = getGameDirectory() .. "\\moonloader\\lib\\customskins_core.dll"

local cfg = inicfg.load({
    settings  = { savedSkin = "", autoApply = true, browseRoot = "" },
    favorites = {},
    recent    = {}
}, INI_FILE)
cfg.favorites = cfg.favorites or {}
cfg.recent = cfg.recent or {}
inicfg.save(cfg, INI_FILE)

ffi.cdef[[
int CS_AddSkin(const char* dff, const char* txd, const char* name, int baseModel, int protectId);
int CS_SlotsLeft();
]]
local okLoad, core = pcall(ffi.load, DLL_PATH)
if not okLoad then
    print("[CustomSkins] cannot load " .. DLL_PATH .. ": " .. tostring(core))
    core = nil
end

local ERR = {
    [-1] = "bad arguments", [-2] = "no free skin slots", [-3] = "txd slot",
    [-4] = "txd failed to load", [-5] = "AddPedModel failed",
    [-6] = "cannot open dff", [-7] = "dff has no clump", [-8] = "engine exception (caught)",
}

local skins = {}    -- lowerName -> { dff, txd, name, id }
local dlgCache = {} -- dff path -> skin object (for dialog picks)
local catalogCache = nil -- every skin found in the browse root (+ custom_models), built lazily
local active, activeName, activeSkinObj, origSkin = nil, nil, nil, nil
local busy = false

local function log(s) print("[CustomSkins] " .. s) end
local function say(s) sampAddChatMessage("{FFCC00}[CustomSkins]{FFFFFF} " .. s, -1) end
local function trim(s) return (tostring(s or "")):match("^%s*(.-)%s*$") end
local function baseName(path) return tostring(path or ""):match("([^\\]+)$") or tostring(path or "") end

local function saveConfig()
    inicfg.save(cfg, INI_FILE)
end

local function saveSkinState(n)
    cfg.settings.savedSkin = n and tostring(n) or ""
    saveConfig()
end

-- favorites -----------------------------------------------------
local function isFavorite(name)
    if not name then return false end
    return cfg.favorites[tostring(name):lower()] == true
end

local function toggleFavorite(name)
    if not name or trim(name) == "" then return false end
    local k = tostring(name):lower()
    cfg.favorites[k] = not (cfg.favorites[k] == true) and true or nil
    saveConfig()
    return cfg.favorites[k] == true
end

-- recent outfits (most recent first, persisted) -----------------
local MAX_RECENT = 8
local function recentList()
    local t = {}
    for i = 1, MAX_RECENT do
        local n = cfg.recent["r" .. i]
        if n ~= nil and trim(n) ~= "" then t[#t + 1] = tostring(n) end
    end
    return t
end

local function pushRecent(name)
    name = tostring(name)
    local t = { name }
    for _, n in ipairs(recentList()) do
        if n:lower() ~= name:lower() and #t < MAX_RECENT then t[#t + 1] = n end
    end
    cfg.recent = {}
    for i, n in ipairs(t) do cfg.recent["r" .. i] = n end
    saveConfig()
end

-- file scan -----------------------------------------------------
local function txdFor(dffPath)
    local base = dffPath:sub(1, -5)
    for _, ext in ipairs({ ".txd", ".TXD", ".Txd" }) do
        if lfs.attributes(base .. ext) then return base .. ext end
    end
end

local function scan(dir)
    for f in lfs.dir(dir) do
        if f ~= "." and f ~= ".." then
            local p = dir .. "\\" .. f
            local a = lfs.attributes(p)
            if a and a.mode == "directory" then
                scan(p)
            else
                local n = f:match("^(.+)%.[dD][fF][fF]$")
                if n then
                    local txd = txdFor(p)
                    if txd then
                        local obj = { dff = p, txd = txd, name = n }
                        skins[n:lower()] = obj
                    end
                end
            end
        end
    end
end

local function rescan()
    skins = {}
    catalogCache = nil
    if not lfs.attributes(FOLDER) then lfs.mkdir(FOLDER) end
    scan(FOLDER)
end

local function sortedNames()
    local t = {}
    for _, s in pairs(skins) do t[#t + 1] = tostring(s.name) end
    table.sort(t, function(a, b) return a:lower() < b:lower() end)
    return t
end

local function findSkin(name)
    if name == nil then return nil, 0 end
    local q = tostring(name):lower()
    if q == "" then return nil, 0 end
    if skins[q] then return skins[q] end
    local hits = {}
    for k, s in pairs(skins) do
        if k:sub(1, #q) == q then hits[#hits + 1] = s end
    end
    if #hits == 0 then
        for k, s in pairs(skins) do
            if k:find(q, 1, true) then hits[#hits + 1] = s end
        end
    end
    if #hits == 1 then return hits[1] end
    return nil, #hits
end

-- loading -------------------------------------------------------
-- Model ids are recycled by the DLL (unlimited skins, LRU), so an id is never
-- cached across calls: ask every time. The DLL returns the existing id instantly if
-- the skin is still loaded, else loads it into a free / least-recently-used slot.
-- The worn skin (`active`) is protected from being recycled.
local function loadSkin(s)
    if not core then return nil, "customskins_core.dll not loaded" end
    local ok, id = pcall(core.CS_AddSkin, tostring(s.dff), tostring(s.txd), tostring(s.name), 0, active or -1)
    if not ok then return nil, tostring(id) end
    if id < 0 then return nil, ERR[id] or ("error " .. id) end
    return id
end

local CUSTOM_MIN = 312 -- ids >= this are ours (see BASE_ID in the DLL)

local function unfreezePlayer()
    if not doesCharExist(PLAYER_PED) then return end
    setPlayerControl(PLAYER_HANDLE, true)
    freezeCharPosition(PLAYER_PED, false)
    setCharCollision(PLAYER_PED, true)
    restoreCameraJumpcut()
    setCameraBehindPlayer()
end

local function wear(id, forceResetTasks)
    if not doesCharExist(PLAYER_PED) then return end
    requestModel(id)
    loadAllModelsNow()
    wait(0)
    setPlayerModel(PLAYER_HANDLE, id)
    wait(0)
    if forceResetTasks and doesCharExist(PLAYER_PED) then
        clearCharTasksImmediately(PLAYER_PED)
    end
    unfreezePlayer()
end

-- apply a skin object (must run inside a lua thread)
local function applySkin(s, silent)
    if busy then
        if not silent then say("busy, try again in a moment") end
        return false
    end
    busy = true
    local ok, res = pcall(function()
        if doesCharExist(PLAYER_PED) then
            local m = getCharModel(PLAYER_PED)
            if m < CUSTOM_MIN then origSkin = m end
        end
        local id, err = loadSkin(s)
        if not id then
            if not silent then say("failed: " .. tostring(err)) end
            return false
        end
        wear(id, true)
        active, activeName, activeSkinObj = id, s.name, s
        saveSkinState(s.name)
        pushRecent(s.name)
        if not silent then say("wearing " .. tostring(s.name) .. " {AAAAAA}(auto-saved)") end
        return true
    end)
    busy = false

    if not ok then
        log("error: " .. tostring(res))
        if not silent then say("error, see moonloader.log") end
        return false
    end
    return res
end

local function removeSkin()
    if busy then return end
    busy = true
    pcall(function()
        local was = active
        active, activeName, activeSkinObj = nil, nil, nil
        saveSkinState("")
        if origSkin and was then wear(origSkin, true) else unfreezePlayer() end
    end)
    busy = false
    say("back to normal skin {AAAAAA}(auto-save cleared)")
end

-- ---------------------------------------------------------------
-- Single dialog (info + favorites + DLL/slots + browser)
-- ---------------------------------------------------------------
local DLG, DLG_IN = 7391, 7392
local PAGE = 30
local menuOpen = false
local lastDir = nil

local function rootDir()
    local r = trim(cfg.settings.browseRoot)
    if r ~= "" and lfs.attributes(r, "mode") == "directory" then return r end
    return FOLDER
end

local function listDir(dir)
    local dirs, files = {}, {}
    pcall(function()
        for f in lfs.dir(dir) do
            if f ~= "." and f ~= ".." then
                local p = dir .. "\\" .. f
                local a = lfs.attributes(p)
                if a and a.mode == "directory" then
                    dirs[#dirs + 1] = { name = f, path = p }
                else
                    local n = f:match("^(.+)%.[dD][fF][fF]$")
                    if n then
                        local txd = txdFor(p)
                        if txd then files[#files + 1] = { name = n, dff = p, txd = txd } end
                    end
                end
            end
        end
    end)
    table.sort(dirs,  function(a, b) return a.name:lower() < b.name:lower() end)
    table.sort(files, function(a, b) return a.name:lower() < b.name:lower() end)
    return dirs, files
end

local function countSkins(dir)
    local n = 0
    local dirs, files = listDir(dir)
    n = #files
    for _, d in ipairs(dirs) do n = n + countSkins(d.path) end
    return n
end

local function collectSkins(dir, out)
    local dirs, files = listDir(dir)
    for _, f in ipairs(files) do out[#out + 1] = f end
    for _, d in ipairs(dirs) do collectSkins(d.path, out) end
    return out
end

local function objFor(f)
    local k = f.name:lower()
    if skins[k] and skins[k].dff == f.dff then return skins[k] end
    if not dlgCache[f.dff] then
        local obj = { dff = f.dff, txd = f.txd, name = f.name }
        dlgCache[f.dff] = obj
    end
    return dlgCache[f.dff]
end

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

local function relPath(dir, root)
    if dir == root then return "\\" end
    return dir:sub(#root + 1)
end

-- catalog: every skin in the browse root (and custom_models), cached -------
local function catalog()
    if catalogCache then return catalogCache end
    local out, seen = {}, {}
    local function addAll(r)
        if lfs.attributes(r, "mode") ~= "directory" then return end
        for _, f in ipairs(collectSkins(r, {})) do
            local k = f.dff:lower()
            if not seen[k] then seen[k] = true; out[#out + 1] = f end
        end
    end
    addAll(rootDir())
    if rootDir():lower() ~= FOLDER:lower() then addAll(FOLDER) end
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
    catalogCache = out
    return out
end

-- returns (skin, matches). skin is nil when nothing / more than one thing matches.
local function findInCatalog(q, exactOnly)
    q = trim(q):lower()
    if q == "" then return nil, {} end
    local exact, pre, sub = {}, {}, {}
    for _, f in ipairs(catalog()) do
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

local function searchCatalog(q)
    q = trim(q):lower()
    local hits = {}
    for _, f in ipairs(catalog()) do
        if f.name:lower():find(q, 1, true) then hits[#hits + 1] = f end
    end
    return hits
end

local function favoriteSkins()
    local out = {}
    for _, f in ipairs(catalog()) do
        if isFavorite(f.name) then out[#out + 1] = f end
    end
    return out
end

-- most recent skin that is not the one being worn right now
local function backTarget()
    for _, n in ipairs(recentList()) do
        if not activeName or n:lower() ~= tostring(activeName):lower() then return n end
    end
    return nil
end

local function currentSkinSummary(curModel)
    if active then
        return tostring(activeName) .. " (ID " .. tostring(active) .. ")"
    end
    return "None (Default Model " .. tostring(curModel) .. ")"
end

local openMenu -- forward declaration

-- quick actions (run inside a lua thread) -------------------------
local function wearByName(name)
    local f, hits = findInCatalog(name)
    if f then return applySkin(objFor(f), false) end
    if #hits == 0 then
        say("no skin matches '" .. tostring(name) .. "'")
    else
        say(#hits .. " skins match '" .. tostring(name) .. "' {AAAAAA}- opening the list")
        openMenu(name)
    end
    return false
end

local function wearBack()
    local n = backTarget()
    local f = n and findInCatalog(n, true)
    if not f then say("no previous skin yet") return end
    applySkin(objFor(f), false)
end

local function cycleFavorite(step)
    local favs = favoriteSkins()
    if #favs == 0 then say("no favorites yet {AAAAAA}- open /skins and favorite some") return end
    local cur = 0
    if activeName then
        for i, f in ipairs(favs) do
            if f.name:lower() == tostring(activeName):lower() then cur = i break end
        end
    end
    local nxt
    if cur == 0 then nxt = step > 0 and 1 or #favs
    else nxt = ((cur - 1 + step) % #favs) + 1 end
    if applySkin(objFor(favs[nxt]), true) then
        say("favorite " .. nxt .. "/" .. #favs .. ": " .. tostring(favs[nxt].name))
    end
end

local function toggleCurrentFavorite()
    if not activeName then say("wear a custom skin first") return end
    local on = toggleFavorite(activeName)
    say(tostring(activeName) .. (on and " {FFDD55}added to favorites" or " removed from favorites"))
end

-- the menu -----------------------------------------------------------
local function menuLoop(initQuery)
    local root = rootDir()
    local dir = root
    if lastDir and lastDir:sub(1, #root) == root and lfs.attributes(lastDir, "mode") == "directory" then
        dir = lastDir
    end
    local mode = "home" -- home | browse | favs
    local page, query, results = 1, nil, nil
    if initQuery and trim(initQuery) ~= "" then
        query, results = trim(initQuery), searchCatalog(initQuery)
    end

    local function skinText(f, withFolder)
        local on = activeName and tostring(activeName):lower() == f.name:lower()
        local star = isFavorite(f.name) and "{FFDD55}* " or ""
        local t = star .. (on and "{55FF55}" or "{FFFFFF}") .. f.name .. (on and " [active]" or "")
        if withFolder then
            t = t .. " {888888}" .. relPath(f.dff:match("^(.*)\\[^\\]+$") or "", root)
        end
        return t
    end

    while true do
        if not lfs.attributes(dir, "mode") then dir = root end
        lastDir = dir

        local rows, acts = {}, {}
        local function add(t, a) rows[#rows + 1] = t; acts[#acts + 1] = a end

        local curModel = doesCharExist(PLAYER_PED) and getCharModel(PLAYER_PED) or -1
        add("{CCCCCC}Wearing: {55FF55}" .. currentSkinSummary(curModel)
            .. (core and "" or " {FF5555}| DLL MISSING"), { k = "noop" })

        local content = {}
        local showHome = (mode == "home" and not query)

        if showHome then
            if activeName then
                add("{FFDD55}[" .. (isFavorite(activeName) and "Unfavorite" or "Favorite")
                    .. " current: " .. tostring(activeName) .. "]", { k = "favcur" })
            end
            local bt = backTarget()
            if bt then add("{55AAFF}[Switch back to: " .. bt .. "]", { k = "back" }) end
            if active then add("{FF5555}[Remove custom skin]", { k = "off" }) end

            add("{888888}------ Recent ------", { k = "noop" })
            local shown = 0
            for _, n in ipairs(recentList()) do
                local f = findInCatalog(n, true)
                if f then add(skinText(f, false), { k = "skin", f = f }); shown = shown + 1 end
            end
            if shown == 0 then add("{888888}(nothing yet - pick a skin below)", { k = "noop" }) end

            add("{888888}------ More ------", { k = "noop" })
            add("{FFDD55}[Favorites (" .. #favoriteSkins() .. ")]", { k = "mode", m = "favs" })
            add("{55AAFF}[Browse folders (" .. #catalog() .. " skins)]", { k = "mode", m = "browse" })
            add("{55AAFF}[Search by name]", { k = "search" })
            add("{AAAAAA}[Auto-apply on join: " .. (cfg.settings.autoApply and "ON" or "OFF") .. "]", { k = "auto" })
            add("{AAAAAA}[Rescan skins]", { k = "rescan" })
            add("{AAAAAA}[Change browse folder]", { k = "root" })
        else
            if query then
                add("{FFCC00}<< Clear search", { k = "clear" })
            else
                add("{FFCC00}<< Home", { k = "home" })
                if mode == "browse" and dir ~= root then add("{FFCC00}.. (go up)", { k = "up" }) end
            end
            add("{55AAFF}[Search by name]", { k = "search" })

            if query then
                for _, f in ipairs(results) do
                    content[#content + 1] = { t = skinText(f, true), a = { k = "skin", f = f } }
                end
            elseif mode == "favs" then
                for _, f in ipairs(favoriteSkins()) do
                    content[#content + 1] = { t = skinText(f, true), a = { k = "skin", f = f } }
                end
            else
                local dirs, files = listDir(dir)
                for _, d in ipairs(dirs) do
                    content[#content + 1] = { t = "{FFDD55}[+] " .. d.name .. " {888888}(" .. countSkins(d.path) .. " skins)",
                                              a = { k = "dir", path = d.path } }
                end
                for _, f in ipairs(files) do
                    content[#content + 1] = { t = skinText(f, false), a = { k = "skin", f = f } }
                end
            end

            local pages = math.max(1, math.ceil(#content / PAGE))
            if page > pages then page = pages end
            if page < 1 then page = 1 end
            if page > 1 then add("{AAAAAA}<< Previous page", { k = "prev" }) end
            if page < pages then add("{AAAAAA}>> Next page", { k = "next" }) end
            local from, to = (page - 1) * PAGE + 1, math.min(#content, page * PAGE)
            for i = from, to do add(content[i].t, content[i].a) end
            if #content == 0 then
                add(mode == "favs" and not query and "{888888}(no favorites yet - open a skin and favorite it)"
                    or "{888888}(nothing here)", { k = "noop" })
            end
        end

        local headerSkin = activeName and (" | " .. tostring(activeName)) or ""
        local title
        if query then
            title = "CustomSkins: search '" .. query .. "' (" .. #content .. ")" .. headerSkin
        elseif mode == "favs" then
            title = "CustomSkins: favorites" .. headerSkin
        elseif mode == "browse" then
            title = "CustomSkins: " .. relPath(dir, root) .. "  [" .. page .. "]" .. headerSkin
        else
            title = "CustomSkins" .. headerSkin
        end

        local btn, idx = showAndWait(DLG, title, table.concat(rows, "\n"), "Select", "Close", 2)
        if btn ~= 1 then return end
        local act = acts[(idx or -1) + 1]
        if not act then return end

        if act.k == "noop" then
            -- stay in dialog
        elseif act.k == "favcur" and activeName then
            toggleFavorite(activeName)
        elseif act.k == "back" then
            local n = backTarget()
            local f = n and findInCatalog(n, true)
            if f then applySkin(objFor(f), false) return end
            say("previous skin not found")
        elseif act.k == "home" then
            mode, query, results, page = "home", nil, nil, 1
        elseif act.k == "mode" then
            mode, page = act.m, 1
        elseif act.k == "auto" then
            cfg.settings.autoApply = not cfg.settings.autoApply
            saveConfig()
        elseif act.k == "rescan" then
            rescan()
            dlgCache = {}
            page = 1
        elseif act.k == "dir" then
            dir, page = act.path, 1
        elseif act.k == "up" then
            local parent = dir:match("^(.*)\\[^\\]+$")
            dir = (parent and #parent >= #root) and parent or root
            page = 1
        elseif act.k == "prev" then page = page - 1
        elseif act.k == "next" then page = page + 1
        elseif act.k == "clear" then query, results, page = nil, nil, 1
        elseif act.k == "search" then
            local q = askInput("CustomSkins: search", "Type part of the skin name:")
            if q and q ~= "" then
                query, results, page = q, searchCatalog(q), 1
            end
        elseif act.k == "root" then
            local p = askInput("CustomSkins: browse folder",
                "Full path of folder with skins (.dff + .txd).\nExample: C:\\Users\\Administrator\\Downloads\\sols_skins\nEmpty = default custom_models")
            if p then
                p = p:gsub("/", "\\"):gsub("\\+$", "")
                if p == "" then
                    cfg.settings.browseRoot = ""
                    saveConfig()
                    catalogCache = nil
                    root, dir, lastDir = rootDir(), rootDir(), nil
                elseif lfs.attributes(p, "mode") == "directory" then
                    cfg.settings.browseRoot = p
                    saveConfig()
                    catalogCache = nil
                    root, dir, lastDir, page = p, p, nil, 1
                else
                    say("{FF5555}folder not found: " .. p)
                end
            end
        elseif act.k == "off" then
            removeSkin()
            return
        elseif act.k == "skin" then
            applySkin(objFor(act.f), false)
            return
        end
    end
end

openMenu = function(initQuery)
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

-- Optional (needs SAMP.Lua): swallow the server's own skin change for our player
-- so the vanilla skin never flashes. Falls back to the per-frame check in main().
local okEv, sampev = pcall(require, "samp.events")
if okEv and sampev then
    function sampev.onSetPlayerSkin(playerId, skinId)
        if active then
            local ok, myId = sampGetPlayerIdByCharHandle(PLAYER_PED)
            if ok and myId == playerId then
                origSkin = skinId
                return false
            end
        end
    end
end

-- main ----------------------------------------------------------
function main()
    while not isSampAvailable() do wait(100) end
    rescan()
    log("v1.4.0 started, dll " .. (core and "loaded" or "MISSING") .. ", " .. #sortedNames() .. " skins")
    if not core then say("{FF5555}customskins_core.dll missing in moonloader\\lib") end

    sampRegisterChatCommand("skinmenu", function() openMenu() end)
    sampRegisterChatCommand("skins", function() openMenu() end)
    sampRegisterChatCommand("skin", function(arg)
        arg = trim(arg)
        if arg == "" then openMenu()
        elseif arg:lower() == "off" then lua_thread.create(removeSkin)
        else lua_thread.create(function() wearByName(arg) end) end
    end)
    sampRegisterChatCommand("skinoff",  function() lua_thread.create(removeSkin) end)
    sampRegisterChatCommand("skinback", function() lua_thread.create(wearBack) end)
    sampRegisterChatCommand("skinnext", function() lua_thread.create(function() cycleFavorite(1) end) end)
    sampRegisterChatCommand("skinprev", function() lua_thread.create(function() cycleFavorite(-1) end) end)
    sampRegisterChatCommand("skinfav",  toggleCurrentFavorite)

    -- Wait until spawned and settled before applying the saved skin so SA-MP finishes spawning first.
    local savedName = tostring(cfg.settings.savedSkin or "")
    if cfg.settings.autoApply and savedName ~= "" and core then
        while not doesCharExist(PLAYER_PED) or not sampIsLocalPlayerSpawned() do wait(100) end
        wait(500)
        local sf = findInCatalog(savedName, true)
        local s = sf and objFor(sf)
        if s then
            local id, err = loadSkin(s)
            if id then
                if doesCharExist(PLAYER_PED) then
                    local m = getCharModel(PLAYER_PED)
                    if m < CUSTOM_MIN then origSkin = m end
                end
                wear(id, true)
                active, activeName, activeSkinObj = id, s.name, s
                log("applied saved skin " .. tostring(s.name) .. " (id " .. id .. ")")
            else
                say("saved skin could not be loaded: " .. tostring(err))
            end
        end
    end

    -- Keep the custom skin on. Checked every frame, so after a spawn / server skin
    -- change it is corrected within ~2 frames instead of up to a second later.
    local lastApply, mismatch = 0, 0
    while true do
        wait(0)
        if active and not busy and sampIsLocalPlayerSpawned()
           and doesCharExist(PLAYER_PED) and not isCharDead(PLAYER_PED) then
            local m = getCharModel(PLAYER_PED)
            if m ~= active then
                mismatch = mismatch + 1
                if mismatch >= 2 and os.clock() - lastApply > 1.5 then
                    if m < CUSTOM_MIN then origSkin = m end
                    lastApply = os.clock()
                    busy = true
                    pcall(wear, active, false)
                    busy = false
                end
            else
                mismatch = 0
            end
        end
    end
end