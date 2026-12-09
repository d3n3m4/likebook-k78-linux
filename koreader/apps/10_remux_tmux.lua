--[[
REMUX E-INK (10_remux_tmux.lua) — Client tmux / Claude / Agy pour Likebook K78W (clavier virtuel uniquement).

Fonctionne en Wi-Fi local, USB RNDIS (192.168.7.1) ou à distance via Tailscale (k78-tailscale).
Utilise /usr/local/bin/k78-tmux-ssh (Dropbear dbclient + tmux capture-pane/load-buffer) et les
widgets natifs KOReader (ScrollTextWidget + InputDialog clavier virtuel) pour un rendu E-Ink
net sans clignotement de spinners ANSI.
]]--

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Size = require("ui/size")
local TextViewer = require("ui/widget/textviewer")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")

local Screen = Device.screen

local CFG_PATH = "/data/k78_tmux.cfg"
local SSH_HELPER = "/usr/local/bin/k78-tmux-ssh"
local TS_HELPER = "/usr/local/bin/k78-tailscale"
local TMP_IN = "/tmp/k78_tmux_in.txt"

local function sq(s)
    return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function loadCfg()
    local cfg = {
        HOST = "",
        USER = "",
        PORT = "22",
        PROXY = "auto",
        SESSION = "",
        FONT_SIZE = 16,
        POLL_SEC = 4,
    }
    local f = io.open(CFG_PATH, "r")
    if f then
        for line in f:lines() do
            local k, v = line:match("^([A-Z_]+)=(.*)$")
            if k and v then
                if k == "FONT_SIZE" or k == "POLL_SEC" then
                    cfg[k] = tonumber(v) or cfg[k]
                elseif cfg[k] ~= nil then
                    cfg[k] = v
                end
            end
        end
        f:close()
    end
    return cfg
end

local function saveCfg(cfg)
    local f = io.open(CFG_PATH, "w")
    if not f then return false end
    local keys = { "HOST", "USER", "PORT", "PROXY", "SESSION", "FONT_SIZE", "POLL_SEC" }
    for _, k in ipairs(keys) do
        f:write(k .. "=" .. tostring(cfg[k] or "") .. "\n")
    end
    f:close()
    return true
end

local function runCmd(cmd)
    local p = io.popen(cmd .. " 2>&1; printf '\\n__RC__%d' $?", "r")
    if not p then return false, "Impossible d'exécuter la commande" end
    local out = p:read("*a") or ""
    p:close()
    local body, rc = out:match("^(.*)\n__RC__(%d+)$")
    if not body then
        return false, trim(out)
    end
    return tonumber(rc) == 0, body
end

local function runHelper(args, stdin_text)
    local parts = { SSH_HELPER }
    for _, a in ipairs(args) do
        table.insert(parts, sq(a))
    end
    local cmd = table.concat(parts, " ")
    if stdin_text ~= nil then
        local f = io.open(TMP_IN, "wb")
        if not f then return false, "Échec écriture temporaire" end
        f:write(stdin_text)
        f:close()
        local ok, out = runCmd(cmd .. " < " .. TMP_IN)
        os.remove(TMP_IN)
        return ok, out
    end
    return runCmd(cmd)
end

local function cleanCapture(raw)
    local s = (raw or ""):gsub("\r\n", "\n"):gsub("\r", "")
    local lines = {}
    for line in (s .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, (line:gsub("%s+$", "")))
    end
    while #lines > 0 and lines[#lines] == "" do
        table.remove(lines)
    end
    while #lines > 0 and lines[1] == "" do
        table.remove(lines, 1)
    end
    if #lines == 0 then
        return "(Session vide)"
    end
    return table.concat(lines, "\n")
end

local function parseSessions(raw)
    local sessions = {}
    for line in (raw or ""):gmatch("[^\n]+") do
        local att, _act, name, title = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t?(.*)$")
        if name and name ~= "" then
            table.insert(sessions, {
                attached = (tonumber(att) or 0) > 0,
                name = name,
                title = trim(title or ""),
            })
        end
    end
    return sessions
end

local RemuxTmux = InputContainer:extend{
    name = "k78_remux_tmux",
    covers_fullscreen = true,
}

function RemuxTmux:init()
    self.cfg = loadCfg()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.last_text = ""
    self.closed = false
    self.input_open = false
    self.busy = false
    self.poll_cb = function()
        self:onPollTick()
    end

    self:buildUI()
    self:setDisplayText(self:welcomeText(), true)
    UIManager:nextTick(function()
        if self.closed then return end
        if self.cfg.HOST ~= "" and self.cfg.USER ~= "" then
            self:refresh(true)
            self:schedulePoll()
        end
    end)
end

function RemuxTmux:welcomeText()
    if self.cfg.HOST == "" or self.cfg.USER == "" then
        return table.concat({
            "=== Remux E-Ink (K78W) ===",
            "",
            "Client tmux tactile pour Claude Code / Agy.",
            "",
            "Configuration initiale (appuie sur ⚙ en bas) :",
            "  1. Renseigne Hôte (ex. 100.x.y.z ou 192.168.7.1) et Utilisateur.",
            "  2. Affiche la clé publique SSH de la liseuse et ajoute-la",
            "     dans ~/.ssh/authorized_keys sur ton PC.",
            "  3. Pour l'accès distant hors Wi-Fi maison : active Tailscale",
            "     dans ⚙ → Tailscale.",
            "",
            "Ensuite appuie sur « Sessions » pour choisir ton onglet.",
        }, "\n")
    end
    return string.format("Connexion à %s@%s…", self.cfg.USER, self.cfg.HOST)
end

function RemuxTmux:titleText()
    if self.cfg.SESSION ~= "" then
        local suffix = self.cfg.POLL_SEC > 0 and "" or " [pause]"
        return self.cfg.SESSION .. suffix
    end
    if self.cfg.HOST ~= "" then
        return "Remux — " .. self.cfg.HOST
    end
    return "Remux E-Ink"
end

function RemuxTmux:buildUI()
    local W = Screen:getWidth()
    local H = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }

    self.titlebar = TitleBar:new{
        width = W,
        align = "left",
        with_bottom_line = true,
        title = self:titleText(),
        title_shrink_font_to_fit = true,
        left_icon = "appbar.menu",
        left_icon_tap_callback = function() self:showSettingsDialog() end,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }

    local key_btn = function(label, key_name)
        return {
            text = label,
            callback = function() self:sendKey(key_name) end,
        }
    end

    local buttons = {
        {
            { text = "⌨ Taper",    callback = function() self:openPromptDialog() end },
            { text = "Sessions",   callback = function() self:showSessionsDialog() end },
            { text = "↻",          callback = function() self:refresh(true) end },
            { text = "⚙",          callback = function() self:showSettingsDialog() end },
        },
        {
            key_btn("↵", "Enter"),
            key_btn("Échap", "Escape"),
            key_btn("^C", "C-c"),
            key_btn("Tab", "Tab"),
            key_btn("⇧Tab", "BTab"),
            key_btn("↑", "Up"),
            key_btn("↓", "Down"),
            key_btn("y", "y"),
            key_btn("n", "n"),
        },
    }

    local btn_pad = Size.padding.default
    self.button_table = ButtonTable:new{
        width = W - 2 * btn_pad,
        buttons = buttons,
        zero_sep = true,
        show_parent = self,
    }

    local txt_pad = Size.padding.large
    local text_h = H - self.titlebar:getHeight() - self.button_table:getSize().h - 2 * txt_pad
    if text_h < 120 then text_h = 120 end

    self.scroll_widget = ScrollTextWidget:new{
        text = self.last_text ~= "" and self.last_text or " ",
        face = Font:getFace("infont", self.cfg.FONT_SIZE),
        fgcolor = Blitbuffer.COLOR_BLACK,
        width = W - 2 * txt_pad,
        height = text_h,
        dialog = self,
        scroll_by_pan = true,
        alignment = "left",
    }

    local text_frame = FrameContainer:new{
        padding = txt_pad,
        margin = 0,
        bordersize = 0,
        self.scroll_widget,
    }

    self[1] = FrameContainer:new{
        width = W,
        height = H,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            self.titlebar,
            CenterContainer:new{
                dimen = Geom:new{ w = W, h = text_frame:getSize().h },
                text_frame,
            },
            CenterContainer:new{
                dimen = Geom:new{ w = W, h = self.button_table:getSize().h },
                self.button_table,
            },
        },
    }
end

function RemuxTmux:rebuildUI()
    local txt = self.last_text
    self:buildUI()
    self:setDisplayText(txt, true)
    UIManager:setDirty(self, "ui")
end

function RemuxTmux:setDisplayText(text, force_bottom)
    text = text or ""
    if text == "" then text = " " end
    local at_bottom = true
    if self.scroll_widget and self.scroll_widget.v_scroll_bar then
        local high = self.scroll_widget.v_scroll_bar.high or 1
        at_bottom = high >= 0.95
    end
    local changed = (text ~= self.last_text)
    self.last_text = text
    if not self.scroll_widget or not self.scroll_widget.text_widget then return end
    if changed or force_bottom then
        self.scroll_widget.text_widget:setText(text)
        if force_bottom or at_bottom then
            self.scroll_widget:scrollToBottom()
        else
            self.scroll_widget:updateScrollBar()
        end
        UIManager:setDirty(self, "ui")
    end
end

function RemuxTmux:updateTitle()
    if self.titlebar and self.titlebar.setTitle then
        self.titlebar:setTitle(self:titleText())
        UIManager:setDirty(self.titlebar, "ui")
    end
end

function RemuxTmux:schedulePoll(delay)
    UIManager:unschedule(self.poll_cb)
    if self.closed or self.input_open then return end
    local sec = delay or self.cfg.POLL_SEC
    if sec and sec > 0 then
        UIManager:scheduleIn(sec, self.poll_cb)
    end
end

function RemuxTmux:onPollTick()
    if self.closed or self.input_open then return end
    if self.cfg.HOST ~= "" and self.cfg.USER ~= "" and self.cfg.SESSION ~= "" then
        self:refresh(false)
    end
    self:schedulePoll()
end

function RemuxTmux:refresh(force_bottom)
    if self.closed or self.busy then return end
    if self.cfg.HOST == "" or self.cfg.USER == "" then
        self:setDisplayText(self:welcomeText(), true)
        return
    end
    self.busy = true
    local ok, out

    -- Si aucune session n'est choisie, prendre la première disponible
    if self.cfg.SESSION == "" then
        ok, out = runHelper({ "list" })
        if not ok then
            self.busy = false
            self:setDisplayText("Erreur SSH :\n" .. trim(out), true)
            return
        end
        local sessions = parseSessions(out)
        if #sessions == 0 then
            self.busy = false
            self:setDisplayText("Aucune session tmux active sur " .. self.cfg.HOST .. ".\n\nAppuie sur « Sessions » pour créer un onglet claude ou agy.", true)
            return
        end
        self.cfg.SESSION = sessions[1].name
        saveCfg(self.cfg)
        self:updateTitle()
    end

    ok, out = runHelper({ "capture", self.cfg.SESSION, "180" })
    self.busy = false
    if not ok then
        self:setDisplayText("Erreur capture (« " .. self.cfg.SESSION .. " ») :\n" .. trim(out) .. "\n\nAppuie sur « Sessions » si cette session a été fermée.", true)
        return
    end
    self:setDisplayText(cleanCapture(out), force_bottom)
end

function RemuxTmux:openPromptDialog()
    if self.cfg.SESSION == "" then
        UIManager:show(InfoMessage:new{ text = "Choisis d'abord une session dans « Sessions ».", timeout = 2 })
        return
    end
    self.input_open = true
    UIManager:unschedule(self.poll_cb)

    local dlg
    local function finish(do_send, mode)
        local txt = dlg:getInputText()
        UIManager:close(dlg)
        self.input_open = false
        if do_send and txt and txt ~= "" then
            UIManager:nextTick(function()
                if self.closed then return end
                local ok, out = runHelper({ mode, self.cfg.SESSION }, txt)
                if not ok then
                    UIManager:show(InfoMessage:new{ text = "Erreur d'envoi :\n" .. trim(out), timeout = 3 })
                else
                    self:refresh(true)
                    self:schedulePoll(1.5)
                end
            end)
        else
            self:schedulePoll()
        end
    end

    dlg = InputDialog:new{
        title = "Envoyer à " .. self.cfg.SESSION,
        input = "",
        input_hint = "Tape ton message ou ta commande…",
        allow_newline = true,
        buttons = {
            {
                {
                    text = "Annuler",
                    id = "close",
                    callback = function() finish(false) end,
                },
                {
                    text = "Coller",
                    callback = function() finish(true, "send-raw") end,
                },
                {
                    text = "Envoyer ↵",
                    is_enter_default = true,
                    callback = function() finish(true, "send-text") end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function RemuxTmux:sendKey(key_name)
    if self.cfg.SESSION == "" then
        UIManager:show(InfoMessage:new{ text = "Aucune session sélectionnée.", timeout = 1.5 })
        return
    end
    UIManager:nextTick(function()
        if self.closed then return end
        local ok, out = runHelper({ "send-key", self.cfg.SESSION, key_name })
        if not ok then
            UIManager:show(InfoMessage:new{ text = "Erreur touche :\n" .. trim(out), timeout = 2.5 })
            return
        end
        self:refresh(true)
        self:schedulePoll(1.5)
    end)
end

function RemuxTmux:showSessionsDialog()
    if self.cfg.HOST == "" or self.cfg.USER == "" then
        self:showSettingsDialog()
        return
    end
    local ok, out = runHelper({ "list" })
    if not ok then
        UIManager:show(InfoMessage:new{ text = "Impossible de lister les sessions :\n" .. trim(out), timeout = 4 })
        return
    end
    local sessions = parseSessions(out)
    local dlg
    local buttons = {}
    for _, s in ipairs(sessions) do
        local sess = s
        local mark = (sess.name == self.cfg.SESSION) and "● " or (sess.attached and "• " or "○ ")
        table.insert(buttons, { {
            text = mark .. sess.name,
            callback = function()
                UIManager:close(dlg)
                self.cfg.SESSION = sess.name
                saveCfg(self.cfg)
                self.last_text = ""
                self:updateTitle()
                self:refresh(true)
                self:schedulePoll()
            end,
        } })
    end
    table.insert(buttons, {
        {
            text = "+ Nouveau claude",
            callback = function()
                UIManager:close(dlg)
                local ok2, name = runHelper({ "new", "claude" })
                name = trim(name)
                if ok2 and name ~= "" then
                    self.cfg.SESSION = name
                    saveCfg(self.cfg)
                    self.last_text = ""
                    self:updateTitle()
                    self:refresh(true)
                    self:schedulePoll(2)
                else
                    UIManager:show(InfoMessage:new{ text = "Erreur création :\n" .. name, timeout = 3 })
                end
            end,
        },
        {
            text = "+ Nouvel agy",
            callback = function()
                UIManager:close(dlg)
                local ok2, name = runHelper({ "new", "agy" })
                name = trim(name)
                if ok2 and name ~= "" then
                    self.cfg.SESSION = name
                    saveCfg(self.cfg)
                    self.last_text = ""
                    self:updateTitle()
                    self:refresh(true)
                    self:schedulePoll(2)
                else
                    UIManager:show(InfoMessage:new{ text = "Erreur création :\n" .. name, timeout = 3 })
                end
            end,
        },
    })
    table.insert(buttons, { { text = "Fermer", callback = function() UIManager:close(dlg) end } })

    dlg = ButtonDialog:new{
        title = "Sessions tmux (" .. #sessions .. ")",
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dlg)
end

function RemuxTmux:editField(title, key, hint)
    self.input_open = true
    UIManager:unschedule(self.poll_cb)
    local dlg
    dlg = InputDialog:new{
        title = title,
        input = tostring(self.cfg[key] or ""),
        input_hint = hint,
        buttons = {
            {
                {
                    text = "Annuler",
                    id = "close",
                    callback = function()
                        UIManager:close(dlg)
                        self.input_open = false
                        self:schedulePoll()
                    end,
                },
                {
                    text = "Enregistrer",
                    is_enter_default = true,
                    callback = function()
                        self.cfg[key] = trim(dlg:getInputText())
                        saveCfg(self.cfg)
                        UIManager:close(dlg)
                        self.input_open = false
                        self:updateTitle()
                        self:refresh(true)
                        self:schedulePoll()
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function RemuxTmux:showTailscaleDialog()
    local ts_ok, ts_ip = runCmd(TS_HELPER .. " ip")
    ts_ip = ts_ok and trim(ts_ip) or ""
    local dlg
    dlg = ButtonDialog:new{
        title = ts_ip ~= "" and ("Tailscale : " .. ts_ip) or "Tailscale (arrêté)",
        title_align = "center",
        buttons = {
            {
                {
                    text = "Démarrer",
                    callback = function()
                        UIManager:close(dlg)
                        local _, out = runCmd(TS_HELPER .. " start")
                        UIManager:show(InfoMessage:new{ text = trim(out), timeout = 2.5 })
                    end,
                },
                {
                    text = "Arrêter",
                    callback = function()
                        UIManager:close(dlg)
                        local _, out = runCmd(TS_HELPER .. " stop")
                        UIManager:show(InfoMessage:new{ text = trim(out), timeout = 2 })
                    end,
                },
            },
            { {
                text = "Connecter (tailscale up — lien d'auth)",
                callback = function()
                    UIManager:close(dlg)
                    UIManager:show(InfoMessage:new{ text = "Demande du lien Tailscale…", timeout = 1.5 })
                    UIManager:nextTick(function()
                        local _, out = runCmd("timeout 8 " .. TS_HELPER .. " up 2>&1 || true")
                        UIManager:show(TextViewer:new{
                            title = "Tailscale Login",
                            text = trim(out) ~= "" and out or "Déjà connecté (vérifie État Tailscale).",
                        })
                    end)
                end,
            } },
            { {
                text = "État Tailscale",
                callback = function()
                    UIManager:close(dlg)
                    local _, out = runCmd(TS_HELPER .. " status")
                    UIManager:show(TextViewer:new{ title = "État Tailscale", text = trim(out) })
                end,
            } },
            { { text = "Fermer", callback = function() UIManager:close(dlg) end } },
        },
    }
    UIManager:show(dlg)
end

function RemuxTmux:showSettingsDialog()
    local dlg
    local poll_label = self.cfg.POLL_SEC == 0 and "Auto-refresh : Manuel"
        or ("Auto-refresh : " .. self.cfg.POLL_SEC .. " s")
    local function changeFont(delta)
        local n = math.max(12, math.min(24, (self.cfg.FONT_SIZE or 16) + delta))
        self.cfg.FONT_SIZE = n
        saveCfg(self.cfg)
        UIManager:close(dlg)
        self:rebuildUI()
    end

    dlg = ButtonDialog:new{
        title = "Paramètres Remux E-Ink",
        title_align = "center",
        buttons = {
            { {
                text = "Hôte : " .. (self.cfg.HOST ~= "" and self.cfg.HOST or "(non défini)"),
                callback = function()
                    UIManager:close(dlg)
                    self:editField("Hôte / IP (Tailscale ou LAN)", "HOST", "ex. 100.x.y.z")
                end,
            } },
            {
                {
                    text = "Utilisateur : " .. (self.cfg.USER ~= "" and self.cfg.USER or "(non défini)"),
                    callback = function()
                        UIManager:close(dlg)
                        self:editField("Utilisateur SSH", "USER", "ex. user")
                    end,
                },
                {
                    text = "Preset USB (192.168.7.1)",
                    callback = function()
                        UIManager:close(dlg)
                        self.cfg.HOST = "192.168.7.1"
                        saveCfg(self.cfg)
                        self:updateTitle()
                        self:refresh(true)
                    end,
                },
            },
            {
                {
                    text = "Tailscale…",
                    callback = function()
                        UIManager:close(dlg)
                        self:showTailscaleDialog()
                    end,
                },
                {
                    text = "Clé SSH publique K78W",
                    callback = function()
                        UIManager:close(dlg)
                        local ok, pk = runHelper({ "pubkey" })
                        UIManager:show(TextViewer:new{
                            title = "Clé SSH K78W (à ajouter dans authorized_keys)",
                            text = (ok and trim(pk) or ("Erreur : " .. trim(pk)))
                                .. "\n\nDepuis le PC (liseuse branchée en USB) :\n"
                                .. "ssh root@192.168.7.2 k78-tmux-ssh pubkey >> ~/.ssh/authorized_keys",
                        })
                    end,
                },
            },
            {
                { text = "Police − (" .. self.cfg.FONT_SIZE .. ")", callback = function() changeFont(-2) end },
                { text = "Police + (" .. self.cfg.FONT_SIZE .. ")", callback = function() changeFont(2) end },
                {
                    text = poll_label,
                    callback = function()
                        UIManager:close(dlg)
                        local cycle = { [0] = 4, [4] = 8, [8] = 0 }
                        self.cfg.POLL_SEC = cycle[self.cfg.POLL_SEC] or 4
                        saveCfg(self.cfg)
                        self:updateTitle()
                        self:schedulePoll()
                    end,
                },
            },
            { {
                text = "Nettoyer l'écran (Flash GC16)",
                callback = function()
                    UIManager:close(dlg)
                    UIManager:nextTick(function()
                        if Screen.cleanFlash then Screen:cleanFlash() else UIManager:setDirty("all", "full") end
                    end)
                end,
            } },
            { { text = "Fermer", callback = function() UIManager:close(dlg) end } },
        },
    }
    UIManager:show(dlg)
end

function RemuxTmux:_cleanup()
    UIManager:unschedule(self.poll_cb)
end

function RemuxTmux:onClose()
    self.closed = true
    self:_cleanup()
    UIManager:close(self)
    return true
end

function RemuxTmux:onCloseWidget()
    self.closed = true
    self:_cleanup()
end

function RemuxTmux:onSuspend()
    self:_cleanup()
end

function RemuxTmux:onResume()
    if not self.closed and not self.input_open then
        self:schedulePoll(2)
    end
end

return function()
    UIManager:show(RemuxTmux:new{})
end
