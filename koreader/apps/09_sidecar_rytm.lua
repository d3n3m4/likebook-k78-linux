--[[
09_sidecar_rytm.lua — Cahier des pistes polyphoniques & Contrôleur Expressif 85 Hz pour Sidecar / Rytm
Pour Likebook Ares Note K78W (KOReader Linux Pur, Waterfall 85 Hz, Wacom EMR 4096 niveaux, USB-MIDI f_midi & /ws).

Deux modes complémentaires en 1 tap :
  1. CAHIER SEQ (/ws) : Piano roll polyphonique temps réel relié à Sidecar (ws://sidecar.local/ws ou USB-C 172.31.77.1).
     - Pression stylet Wacom (4096 niveaux) = vélocité de la note, glisser horizontal = durée, gomme Wacom = effacer.
     - Curseur de lecture 30 Hz fluide sans flash grâce au pipeline matériel A2-Waterfall 85 Hz (/dev/ebc 0x7008).
     - Appairage Rytm intégré en 1 tap (/pair/show affiche le code à 8 chiffres sur l'écran du Rytm -> /pair -> /pair/resume).
  2. GRILLE 4tes & PAD XY (USB-MIDI f_midi + /ws) :
     - Grille isomorphique en quartes (vélocité + Channel Aftertouch continu à la pression Wacom) sur /dev/snd/midiC*D0.
     - Pavé XY 3D (X = CC 1, Y = CC 74, Pression/Survol = CC 11) prêt pour le MIDI Learn de Sidecar 0.5+ (TORSION, CORPUS, Rytm).
]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local RenderText = require("ui/rendertext")
local UIManager = require("ui/uimanager")
local bit = require("bit")
local ffi = require("ffi")
local json = require("dkjson")
local lfs = require("libs/libkoreader-lfs")
local mime = require("mime")
local socket = require("socket")
local time = require("ui/time")

local C = ffi.C
local Screen = Device.screen
require("ffi/posix_h")

local PREFS_FILE = "/data/sidecar_prefs.json"
local O_RDWR_NONBLOCK = 2 + 2048 -- O_RDWR (2) | O_NONBLOCK (04000 = 2048 on AArch64/x86_64 Linux)

local BLACK      = Blitbuffer.COLOR_BLACK
local WHITE      = Blitbuffer.COLOR_WHITE
local GRAY_DARK  = Blitbuffer.Color8(0x38)
local GRAY_MID   = Blitbuffer.Color8(0x88)
local GRAY_LIGHT = Blitbuffer.Color8(0xD4)
local GRAY_BG    = Blitbuffer.Color8(0xF2)

local NOTE_NAMES = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }
local IS_BLACK   = { [1] = true, [3] = true, [6] = true, [8] = true, [10] = true }

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function inBox(x, y, b)
    return b and x >= b.x and x <= (b.x + b.w) and y >= b.y and y <= (b.y + b.h)
end

local function noteLabel(midi)
    local oct = math.floor(midi / 12) - 1
    return NOTE_NAMES[(midi % 12) + 1] .. tostring(oct)
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function writeFile(path, data)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(data)
    f:close()
    return true
end

local function drawCentered(bb, face, text, rx, ry, rw, rh, color)
    local m = RenderText:sizeUtf8Text(0, rw - 6, face, text, true, false)
    local tx = rx + math.max(3, math.floor((rw - m.x) / 2))
    local ty = ry + math.floor((rh + face.size * 0.72) / 2)
    RenderText:renderUtf8Text(bb, tx, ty, face, text, true, false, color or BLACK)
end

-- Minimal HTTP POST helper with Sidecar strict same-origin headers
local function httpPostForm(host, port, path, form_body)
    local s = socket.tcp()
    s:settimeout(1.5)
    local ok = s:connect(host, port or 80)
    if not ok then pcall(s.close, s); return nil, "unreachable" end
    local host_hdr = (port and port ~= 80) and (host .. ":" .. port) or host
    local req = table.concat({
        "POST " .. path .. " HTTP/1.1",
        "Host: " .. host_hdr,
        "Origin: http://" .. host_hdr,
        "Content-Type: application/x-www-form-urlencoded",
        "Content-Length: " .. tostring(#form_body),
        "Connection: close",
        "",
        form_body,
    }, "\r\n")
    local sent = s:send(req)
    if not sent then pcall(s.close, s); return nil, "send_failed" end
    local chunks = {}
    while true do
        local d, err, p = s:receive(4096)
        local got = d or p
        if got and #got > 0 then table.insert(chunks, got) end
        if err then break end
    end
    pcall(s.close, s)
    local raw = table.concat(chunks)
    local body = raw:match("\r\n\r\n(.*)$")
    if not body then return nil, "bad_http" end
    local jok, tbl = pcall(json.decode, body)
    if not jok or type(tbl) ~= "table" then return nil, "bad_json" end
    return tbl, nil
end

-- RFC 6455 masked client frame encoder (text=0x81, pong=0x8A, close=0x88)
local function wsEncodeClientFrame(opcode, payload)
    payload = payload or ""
    local len = #payload
    local hdr = { bit.bor(0x80, opcode) }
    if len < 126 then
        table.insert(hdr, bit.bor(0x80, len))
    elseif len < 65536 then
        table.insert(hdr, bit.bor(0x80, 126))
        table.insert(hdr, bit.band(bit.rshift(len, 8), 0xff))
        table.insert(hdr, bit.band(len, 0xff))
    else
        table.insert(hdr, bit.bor(0x80, 127))
        for sh = 56, 0, -8 do
            table.insert(hdr, sh >= 32 and 0 or bit.band(bit.rshift(len, sh), 0xff))
        end
    end
    local m1, m2, m3, m4 = math.random(1, 254), math.random(1, 254), math.random(1, 254), math.random(1, 254)
    local mask = { m1, m2, m3, m4 }
    for i = 1, 4 do table.insert(hdr, mask[i]) end
    local out = { string.char(unpack(hdr)) }
    local bytes = {}
    for i = 1, len do
        bytes[i] = string.char(bit.bxor(payload:byte(i), mask[((i - 1) % 4) + 1]))
    end
    out[2] = table.concat(bytes)
    return table.concat(out)
end

-- Try decoding one server WebSocket frame from rx buffer; returns opcode, payload, rest (or nil)
local function wsTryDecodeFrame(buf)
    local n = #buf
    if n < 2 then return nil end
    local b1, b2 = buf:byte(1, 2)
    local opcode = bit.band(b1, 0x0f)
    local masked = bit.band(b2, 0x80) ~= 0
    local len = bit.band(b2, 0x7f)
    local pos = 3
    if len == 126 then
        if n < 4 then return nil end
        local hi, lo = buf:byte(3, 4)
        len = hi * 256 + lo
        pos = 5
    elseif len == 127 then
        if n < 10 then return nil end
        local b7, b8, b9, b10 = buf:byte(7, 10)
        len = ((b7 * 256 + b8) * 256 + b9) * 256 + b10
        pos = 11
    end
    local mask
    if masked then
        if n < pos + 3 then return nil end
        mask = { buf:byte(pos, pos + 3) }
        pos = pos + 4
    end
    if n < pos + len - 1 then return nil end
    local payload = buf:sub(pos, pos + len - 1)
    if masked and mask then
        local out = {}
        for i = 1, #payload do
            out[i] = string.char(bit.bxor(payload:byte(i), mask[((i - 1) % 4) + 1]))
        end
        payload = table.concat(out)
    end
    return opcode, payload, buf:sub(pos + len)
end

local K78Sidecar = InputContainer:extend{
    name = "k78_sidecar",
    covers_fullscreen = true,
}

function K78Sidecar:loadPrefs()
    local raw = readFile(PREFS_FILE)
    if raw then
        local ok, t = pcall(json.decode, raw)
        if ok and type(t) == "table" then return t end
    end
    return { host = "sidecar.local", port = 80, midi_ch = 0, base_oct = 3 }
end

function K78Sidecar:savePrefs()
    pcall(function()
        writeFile(PREFS_FILE, json.encode({
            host = self.host,
            port = self.port,
            client = self.pair_client,
            secret = self.pair_secret,
            token  = self.pair_token,
            midi_ch = self.midi_ch,
            base_oct = self.base_oct,
        }))
    end)
end

function K78Sidecar:init()
    self._saved_rot = Screen:getRotationMode()
    -- Landscape CW gives a wide 1872x1404 piano roll & dual pad layout
    if self._saved_rot == 0 or self._saved_rot == 2 then
        pcall(function() Screen:setRotationMode(1) end)
    end

    local prefs = self:loadPrefs()
    self.host = prefs.host or "sidecar.local"
    self.port = tonumber(prefs.port) or 80
    self.pair_client = prefs.client
    self.pair_secret = prefs.secret
    self.pair_token  = prefs.token
    self.midi_ch  = clamp(tonumber(prefs.midi_ch) or 0, 0, 15)
    self.base_oct = clamp(tonumber(prefs.base_oct) or 3, 1, 6) -- C3 = MIDI 48

    self.font_btn = Font:getFace("smallinfofont", 16)
    self.font_sm  = Font:getFace("smallinfofont", 14)
    self.font_lbl = Font:getFace("smallinfofont", 12)
    self.font_big = Font:getFace("tfont", 22)

    self.closed = false
    self.tab = "seq"          -- "seq" (Piano Roll /ws) | "pad" (4ths Grid + 3D XY USB-MIDI)
    self.erase_mode = false
    self.hover_cc = false
    self.ws = nil
    self.ws_rx = ""
    self.ws_ok = false
    self.ws_authed = false
    self.ws_req_id = 1
    self.ws_status = "Hors ligne"
    self.last_rx_t = 0
    self.last_ping_t = 0

    -- Sidecar live state
    self.track = 0            -- 0..11 (T1..T12)
    self.page = 0             -- 0..3 (16 steps per page)
    self.seq_len = 16
    self.bpm10 = 1200
    self.pattern = 1
    self.transport = 0
    self.play_step = -1       -- float step 0..64, -1 stopped
    self.prev_ph_x = nil
    self.machine_name = "POLY"
    self.notes = {}           -- list of {step, micro, pitch, vel, len, flags}
    self.levels = {}

    -- Stylus / MIDI state
    self.midi_fd = -1
    self.midi_dev = nil
    self.midi_buf = ffi.new("uint8_t[3]")
    self.active_note = nil
    self.last_at = -1
    self.last_cc_t = nil
    self.drag_note = nil      -- { s0, s1, pitch, peak_p }
    self._btn_down = false
    self._last_btn_t = nil

    self:openUsbMidi()
    self:computeLayout()

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Pan = { GestureRange:new{ ges = "pan", range = self.dimen } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
    }
    self.key_events = {
        Close = { { "Back" }, doc = "Quitter Sidecar" },
    }

    self._prev_stylus_cb = Device.input.stylus_callback
    Device.input:registerStylusCallback(function(inp, slot)
        return self:onStylusSlot(slot)
    end)

    self._tick_fn = function()
        if self.closed then return end
        self:pollWs()
        UIManager:scheduleIn(self.ws_ok and 0.03 or 0.5, self._tick_fn)
    end
    UIManager:scheduleIn(0.15, self._tick_fn)
end

function K78Sidecar:openUsbMidi()
    if self.midi_fd >= 0 then
        C.close(self.midi_fd)
        self.midi_fd = -1
        self.midi_dev = nil
    end
    -- card0 is internal WM8904 I2S; f_midi gadget registers card1 (or card2)
    for _, dev in ipairs({ "/dev/snd/midiC1D0", "/dev/snd/midiC2D0", "/dev/snd/midiC0D0" }) do
        if lfs.attributes(dev, "mode") == "char device" then
            local fd = C.open(dev, O_RDWR_NONBLOCK)
            if fd >= 0 then
                self.midi_fd = fd
                self.midi_dev = dev
                return true
            end
        end
    end
    return false
end

function K78Sidecar:sendMidi3(status_hi, d1, d2)
    if self.midi_fd < 0 then return false end
    self.midi_buf[0] = bit.bor(status_hi, bit.band(self.midi_ch, 0x0f))
    self.midi_buf[1] = clamp(math.floor(d1 + 0.5), 0, 127)
    self.midi_buf[2] = clamp(math.floor(d2 + 0.5), 0, 127)
    C.write(self.midi_fd, self.midi_buf, 3)
    return true
end

function K78Sidecar:sendMidi2(status_hi, d1)
    if self.midi_fd < 0 then return false end
    self.midi_buf[0] = bit.bor(status_hi, bit.band(self.midi_ch, 0x0f))
    self.midi_buf[1] = clamp(math.floor(d1 + 0.5), 0, 127)
    C.write(self.midi_fd, self.midi_buf, 2)
    return true
end

function K78Sidecar:allNotesOff()
    if self.active_note then
        self:sendMidi3(0x80, self.active_note, 0)
        self.active_note = nil
    end
    if self.midi_fd >= 0 then
        self:sendMidi3(0xB0, 123, 0) -- All Notes Off
    end
    self.last_at = -1
end

function K78Sidecar:wsSendJson(tbl)
    if not self.ws then return false end
    local ok, s = pcall(json.encode, tbl)
    if not ok then return false end
    local frame = wsEncodeClientFrame(0x1, s)
    local sent = self.ws:send(frame)
    if not sent then
        self:disconnectWs("Connexion perdue")
        return false
    end
    return true
end

function K78Sidecar:wsCmd(cmd_line)
    if not self.ws_ok then return false end
    self.ws_req_id = self.ws_req_id + 1
    return self:wsSendJson({ type = "cmd", id = self.ws_req_id, payload = { c = cmd_line } })
end

function K78Sidecar:disconnectWs(reason)
    if self.ws then
        pcall(function() self.ws:send(wsEncodeClientFrame(0x8, "")) end)
        pcall(self.ws.close, self.ws)
        self.ws = nil
    end
    self.ws_ok = false
    self.ws_authed = false
    self.ws_rx = ""
    self.ws_status = reason or "Hors ligne"
    self.play_step = -1
    self.prev_ph_x = nil
end

function K78Sidecar:connectWs()
    self:disconnectWs("Connexion…")
    -- Resume saved session token first if paired
    if self.pair_client and self.pair_secret then
        local res = httpPostForm(self.host, self.port, "/pair/resume",
            "client=" .. self.pair_client .. "&secret=" .. self.pair_secret)
        if res and res.ok and type(res.token) == "string" then
            self.pair_token = res.token
            self:savePrefs()
        end
    end

    local s = socket.tcp()
    s:settimeout(1.0)
    local ok = s:connect(self.host, self.port)
    if not ok then
        pcall(s.close, s)
        self.ws_status = "Injoignable (" .. self.host .. ")"
        self:rebuildButtons()
        UIManager:setDirty(self, "ui")
        return false
    end

    local raw_key = {}
    for i = 1, 16 do raw_key[i] = string.char(math.random(0, 255)) end
    local ws_key = mime.b64(table.concat(raw_key))
    local host_hdr = (self.port ~= 80) and (self.host .. ":" .. self.port) or self.host
    local hs = table.concat({
        "GET /ws HTTP/1.1",
        "Host: " .. host_hdr,
        "Origin: http://" .. host_hdr,
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: " .. ws_key,
        "",
        "",
    }, "\r\n")
    if not s:send(hs) then
        pcall(s.close, s)
        self.ws_status = "Échec handshake"
        return false
    end

    local hdr_buf = ""
    while not hdr_buf:find("\r\n\r\n", 1, true) do
        local chunk, err, part = s:receive(1024)
        local got = chunk or part
        if got and #got > 0 then hdr_buf = hdr_buf .. got end
        if err or #hdr_buf > 8192 then break end
    end
    local status_line = hdr_buf:match("^([^\r\n]+)") or ""
    if not status_line:find("101", 1, true) then
        pcall(s.close, s)
        self.ws_status = status_line:find("503", 1, true) and "Active WEB UI sur Rytm !" or ("Refus " .. status_line)
        self:rebuildButtons()
        UIManager:setDirty(self, "ui")
        return false
    end

    local _, body_start = hdr_buf:find("\r\n\r\n", 1, true)
    self.ws_rx = body_start and hdr_buf:sub(body_start + 1) or ""
    s:settimeout(0)
    pcall(s.setoption, s, "tcp-nodelay", true)
    self.ws = s
    self.ws_ok = true
    self.last_rx_t = os.time()
    self.last_ping_t = os.time()
    self.ws_status = "Connecté (" .. self.host .. ")"
    self:rebuildButtons()
    UIManager:setDirty(self, "ui")
    return true
end

function K78Sidecar:handleWsJson(msg)
    local t = msg.type
    if t == "hello" then
        if self.pair_token and #self.pair_token > 0 then
            self.ws_req_id = self.ws_req_id + 1
            self:wsSendJson({ type = "auth", id = self.ws_req_id, payload = { token = self.pair_token } })
        end
        self.ws_req_id = self.ws_req_id + 1
        self:wsSendJson({
            type = "sub",
            id = self.ws_req_id,
            payload = { topics = { "seq", "seqpos", "voices", "levels" }, ms = 120 },
        })
    elseif t == "reply" then
        if msg.ok == false and msg.error and msg.error.code == 401 then
            self.ws_authed = false
            self.ws_status = "Non appairé (touche Appairer)"
            self:rebuildButtons()
            UIManager:setDirty(self, "ui")
        elseif msg.ok == true then
            self.ws_authed = true
        end
    elseif t == "pub" then
        -- Mandatory flow-control ack (Sidecar window = 4)
        if type(msg.seq) == "number" then
            self:wsSendJson({ type = "ack", seq = msg.seq })
        end
        local p = msg.payload
        if type(p) ~= "table" then return end

        if msg.topic == "seq" then
            if type(p.track) == "number" then self.track = p.track end
            if type(p.length) == "number" and p.length > 0 then self.seq_len = p.length end
            if type(p.bpm10) == "number" and p.bpm10 > 0 then self.bpm10 = p.bpm10 end
            if type(p.pattern) == "number" then self.pattern = p.pattern end
            if type(p.machine) == "string" and p.machine ~= "" then self.machine_name = p.machine end
            if type(p.notes) == "table" then self.notes = p.notes end
            if self.tab == "seq" then
                UIManager:setDirty(self, "ui")
            end
        elseif msg.topic == "seqpos" then
            local old_step = self.play_step
            self.play_step = (type(p.pos) == "number" and p.pos >= 0) and (p.pos / 1000.0) or -1
            if type(p.bpm10) == "number" and p.bpm10 > 0 then self.bpm10 = p.bpm10 end
            if type(p.pattern) == "number" then self.pattern = p.pattern end
            if type(p.transport) == "number" then self.transport = p.transport end
            if self.tab == "seq" and old_step ~= self.play_step then
                self:refreshPlayheadOnly()
            end
        elseif msg.topic == "voices" then
            if type(p.name) == "string" and p.name ~= "" then
                self.machine_name = p.name
            elseif type(p.machine) == "string" and p.machine ~= "" then
                self.machine_name = p.machine
            end
        elseif msg.topic == "levels" then
            if type(p.strips) == "table" then self.levels = p.strips end
        end
    end
end

function K78Sidecar:pollWs()
    if not self.ws then return end
    for _ = 1, 12 do
        local chunk, err, part = self.ws:receive(8192)
        local got = chunk or part
        if got and #got > 0 then
            self.ws_rx = self.ws_rx .. got
            self.last_rx_t = os.time()
        end
        if err == "closed" then
            self:disconnectWs("Déconnecté")
            self:rebuildButtons()
            UIManager:setDirty(self, "ui")
            return
        elseif err == "timeout" then
            break
        end
    end

    while #self.ws_rx >= 2 do
        local op, payload, rest = wsTryDecodeFrame(self.ws_rx)
        if not op then break end
        self.ws_rx = rest
        if op == 0x1 then
            local ok, msg = pcall(json.decode, payload)
            if ok and type(msg) == "table" then self:handleWsJson(msg) end
        elseif op == 0x9 then
            -- Server Ping -> reply masked Pong
            pcall(function() self.ws:send(wsEncodeClientFrame(0xA, payload)) end)
        elseif op == 0x8 then
            self:disconnectWs("Fermé par Sidecar")
            self:rebuildButtons()
            UIManager:setDirty(self, "ui")
            return
        end
    end

    local now_s = os.time()
    if now_s - self.last_ping_t >= 14 then
        self.last_ping_t = now_s
        self.ws_req_id = self.ws_req_id + 1
        self:wsSendJson({ type = "ping", id = self.ws_req_id, payload = {} })
    end
end

function K78Sidecar:promptHost()
    local dlg
    dlg = InputDialog:new{
        title = "Adresse Sidecar (sidecar.local, 172.31.77.1 USB-C, ou IP LAN)",
        input = self.host,
        buttons = { {
            { text = "USB-C (172.31.77.1)", callback = function()
                self.host = "172.31.77.1"
                UIManager:close(dlg)
                self:savePrefs()
                self:connectWs()
            end },
            { text = "sidecar.local", callback = function()
                self.host = "sidecar.local"
                UIManager:close(dlg)
                self:savePrefs()
                self:connectWs()
            end },
            { text = "Connecter", is_enter_default = true, callback = function()
                local v = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if v ~= "" then self.host = v end
                UIManager:close(dlg)
                self:savePrefs()
                self:connectWs()
            end },
        } },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function K78Sidecar:promptPair()
    -- Ask Sidecar to show the 8-digit pairing code on the Analog Rytm screen!
    httpPostForm(self.host, self.port, "/pair/show", "x=1")
    local dlg
    dlg = InputDialog:new{
        title = "Code à 8 chiffres affiché sur l'écran du Rytm / Sidecar",
        input = "",
        input_type = "number",
        buttons = { {
            { text = "Annuler", callback = function() UIManager:close(dlg) end },
            { text = "Appairer", is_enter_default = true, callback = function()
                local code = (dlg:getInputText() or ""):gsub("%D", "")
                UIManager:close(dlg)
                if #code == 0 then return end
                local res, err = httpPostForm(self.host, self.port, "/pair",
                    "code=" .. code .. "&name=Likebook-K78W&remember=1")
                if res and res.ok and res.token then
                    self.pair_token = res.token
                    self.pair_client = res.client
                    self.pair_secret = res.secret
                    self:savePrefs()
                    self:connectWs()
                    UIManager:show(InfoMessage:new{ text = "Appairé avec Sidecar !", timeout = 1.5 })
                else
                    UIManager:show(InfoMessage:new{
                        text = "Échec appairage : " .. tostring((res and res.error) or err or "?"),
                        timeout = 2.5,
                    })
                end
            end },
        } },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function K78Sidecar:computeLayout()
    local W, H = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    local pad = 10
    self.r1_y, self.r1_h = pad, 66
    self.r2_y, self.r2_h = pad + 72, 62
    self.status_y = self.r2_y + self.r2_h + 6
    local top_used = self.status_y + 34

    -- Piano Roll geometry (16 steps x 16 semitones)
    self.roll_box = {
        x = pad + 66,
        y = top_used,
        w = W - 2 * pad - 66,
        h = H - top_used - pad - 24,
    }

    -- Dual MIDI Pad geometry (Left: 6x4 4ths Grid, Right: 3D XY Morph Pad)
    local body_w = W - 2 * pad
    local grid_w = math.floor(body_w * 0.56)
    self.grid_box = { x = pad, y = top_used, w = grid_w, h = H - top_used - pad }
    self.xy_box   = { x = pad + grid_w + 12, y = top_used, w = body_w - grid_w - 12, h = H - top_used - pad }

    self:rebuildButtons()
end

function K78Sidecar:rebuildButtons()
    local W = self.dimen.w
    local pad, gap = 10, 6
    local r1 = {
        { id = "t_seq",  text = "CAHIER SEQ (/ws)", active = (self.tab == "seq") },
        { id = "t_pad",  text = "GRILLE 4tes & XY MIDI", active = (self.tab == "pad") },
        { id = "ws_con", text = self.ws_ok and "● WS ACTIF" or "○ CONNECTER WS", active = self.ws_ok },
        { id = "host",   text = "Hôte: " .. self.host },
        { id = "pair",   text = "Appairer Rytm" },
        { id = "usb_m",  text = self.midi_fd >= 0 and "● USB-MIDI OK" or "Activer USB-MIDI", active = (self.midi_fd >= 0) },
        { id = "quit",   text = "✕ QUITTER" },
    }

    local r2
    if self.tab == "seq" then
        r2 = {
            { id = "trk_p", text = "◀ Piste" },
            { id = "trk_n", text = string.format("T%d (%s) ▶", self.track + 1, self.machine_name) },
            { id = "pg",    text = string.format("Page %d/4", self.page + 1) },
            { id = "oct_d", text = "Oct -" },
            { id = "oct_u", text = string.format("Oct + (%s)", noteLabel(self.base_oct * 12)) },
            { id = "erase", text = self.erase_mode and "Gomme [ON]" or "Crayon / Gomme", active = self.erase_mode },
            { id = "undo",  text = "Undo" },
            { id = "human", text = "Human." },
        }
    else
        r2 = {
            { id = "ch_d",  text = "Canal -" },
            { id = "ch_u",  text = string.format("Canal %d +", self.midi_ch + 1) },
            { id = "oct_d", text = "Oct -" },
            { id = "oct_u", text = string.format("Base %s +", noteLabel(self.base_oct * 12)) },
            { id = "hover", text = self.hover_cc and "Survol CC11 [ON]" or "Survol CC11 [OFF]", active = self.hover_cc },
            { id = "panic", text = "Silence MIDI" },
            { id = "flash", text = "⚡ Nettoyer" },
        }
    end

    self.buttons = {}
    local function layoutRow(specs, y, h)
        local n = #specs
        local bw = math.floor((W - 2 * pad - (n - 1) * gap) / n)
        for i, s in ipairs(specs) do
            local bx = pad + (i - 1) * (bw + gap)
            local w = (i == n) and (W - pad - bx) or bw
            table.insert(self.buttons, { id = s.id, text = s.text, active = s.active, x = bx, y = y, w = w, h = h })
        end
    end
    layoutRow(r1, self.r1_y, self.r1_h)
    layoutRow(r2, self.r2_y, self.r2_h)
end

function K78Sidecar:hitButton(x, y)
    for _, b in ipairs(self.buttons) do
        if inBox(x, y, b) then return b.id end
    end
    return nil
end

function K78Sidecar:handleButton(id)
    local now = time.now()
    if self._last_btn_t and time.to_ms(now - self._last_btn_t) < 150 then return end
    self._last_btn_t = now

    if id == "t_seq" then
        self:allNotesOff(); self.tab = "seq"
    elseif id == "t_pad" then
        self.tab = "pad"; self:openUsbMidi()
    elseif id == "ws_con" then
        if self.ws_ok then self:disconnectWs("Déconnecté") else self:connectWs() end
    elseif id == "host" then
        self:promptHost(); return
    elseif id == "pair" then
        self:promptPair(); return
    elseif id == "usb_m" then
        os.execute("/usr/local/bin/k78-usb-reset midi >/tmp/k78-usb-reset.log 2>&1")
        self:openUsbMidi()
        UIManager:show(InfoMessage:new{
            text = self.midi_fd >= 0
                and ("USB-MIDI actif (" .. tostring(self.midi_dev) .. ") — branche sur un port USB-A de Sidecar !")
                or "Gadget USB-MIDI configuré (vérifie le câble USB vers Sidecar).",
            timeout = 2.2,
        })
    elseif id == "trk_p" then
        self.track = (self.track + 11) % 12
        self:wsCmd("seqed=show:" .. tostring(self.track))
    elseif id == "trk_n" then
        self.track = (self.track + 1) % 12
        self:wsCmd("seqed=show:" .. tostring(self.track))
    elseif id == "pg" then
        self.page = (self.page + 1) % 4
    elseif id == "oct_d" then
        self:allNotesOff(); self.base_oct = clamp(self.base_oct - 1, 1, 6); self:savePrefs()
    elseif id == "oct_u" then
        self:allNotesOff(); self.base_oct = clamp(self.base_oct + 1, 1, 6); self:savePrefs()
    elseif id == "erase" then
        self.erase_mode = not self.erase_mode
    elseif id == "undo" then
        self:wsCmd("seqed=undo:" .. tostring(self.track))
    elseif id == "human" then
        self:wsCmd("seqed=human:" .. tostring(self.track) .. ":12")
    elseif id == "ch_d" then
        self:allNotesOff(); self.midi_ch = (self.midi_ch + 15) % 16; self:savePrefs()
    elseif id == "ch_u" then
        self:allNotesOff(); self.midi_ch = (self.midi_ch + 1) % 16; self:savePrefs()
    elseif id == "hover" then
        self.hover_cc = not self.hover_cc
    elseif id == "panic" then
        self:allNotesOff()
    elseif id == "flash" then
        if Screen.cleanFlash then Screen:cleanFlash() end
        return
    elseif id == "quit" then
        self:onClose(); return
    end

    self:rebuildButtons()
    UIManager:setDirty(self, "ui")
end

-- Fast 85Hz partial refresh of ONLY the moving playhead strip
function K78Sidecar:refreshPlayheadOnly()
    local rb = self.roll_box
    local p_start = self.page * 16
    local new_x = nil
    if self.play_step >= p_start and self.play_step < p_start + 16 then
        new_x = rb.x + math.floor(((self.play_step - p_start) / 16.0) * rb.w)
    end
    local old_x = self.prev_ph_x
    if old_x == new_x then return end
    self.prev_ph_x = new_x
    self:paintTo(Screen.bb, 0, 0)
    if old_x then Screen:refreshA2(math.max(0, old_x - 4), rb.y, 10, rb.h) end
    if new_x then Screen:refreshA2(math.max(0, new_x - 4), rb.y, 10, rb.h) end
end

function K78Sidecar:xyToRollCell(x, y)
    local rb = self.roll_box
    local col = clamp(math.floor(((x - rb.x) * 16) / rb.w), 0, 15)
    local row = clamp(math.floor(((y - rb.y) * 16) / rb.h), 0, 15)
    local step = self.page * 16 + col
    local pitch = self.base_oct * 12 + (15 - row)
    return step, clamp(pitch, 0, 127)
end

function K78Sidecar:commitRollStroke()
    local d = self.drag_note
    if not d then return end
    self.drag_note = nil
    if Screen._setWaterfall then Screen:_setWaterfall(false) end

    local s0 = math.min(d.s0, d.s1)
    local s1 = math.max(d.s0, d.s1)
    if d.erase then
        for s = s0, s1 do
            self:wsCmd(string.format("seqed=del:%d:%d:%d", self.track, s, d.pitch))
        end
    else
        local vel = clamp(math.floor(24 + d.peak_p * 103 + 0.5), 1, 127)
        local len96 = (s1 - s0 + 1) * 96
        self:wsCmd(string.format("seqed=add:%d:%d:%d:0:%d:%d", self.track, s0, d.pitch, vel, len96))
        -- Local optimistic preview when offline or waiting for next seq push
        table.insert(self.notes, { s0, 0, d.pitch, vel, len96, 0 })
    end
    UIManager:setDirty(self, "ui", Geom:new{ x = self.roll_box.x, y = self.roll_box.y, w = self.roll_box.w, h = self.roll_box.h })
end

-- Isomorphic 4ths Grid (6 columns x 4 rows: +1 semitone right, +5 semitones up)
function K78Sidecar:padNoteAt(x, y)
    local gb = self.grid_box
    local col = clamp(math.floor(((x - gb.x) * 6) / gb.w), 0, 5)
    local row = clamp(math.floor(((y - gb.y) * 4) / gb.h), 0, 3)
    local up_row = 3 - row
    return clamp(self.base_oct * 12 + up_row * 5 + col, 0, 127)
end

function K78Sidecar:updateXY(x, y, press_val, is_lift)
    local xb = self.xy_box
    local u = clamp((x - xb.x) / math.max(1, xb.w - 1), 0, 1)
    local v = clamp(1.0 - (y - xb.y) / math.max(1, xb.h - 1), 0, 1)
    local cc_x = math.floor(u * 127 + 0.5)
    local cc_y = math.floor(v * 127 + 0.5)
    local cc_p = math.floor(clamp(press_val, 0, 1) * 127 + 0.5)

    local now = time.now()
    if is_lift or not self.last_cc_t or time.to_ms(now - self.last_cc_t) >= 35 then
        self.last_cc_t = now
        self:sendMidi3(0xB0, 1,  cc_x)
        self:sendMidi3(0xB0, 74, cc_y)
        self:sendMidi3(0xB0, 11, cc_p)
        if self.ws_ok then
            local suffix = is_lift and "" or ":0"
            self:wsCmd(string.format("vparam=%d:0:%d%s", self.track, cc_x, suffix))
            self:wsCmd(string.format("vparam=%d:1:%d%s", self.track, cc_y, suffix))
        end
    end
end

function K78Sidecar:onStylusSlot(slot)
    if self.closed or not slot then return false end
    local x, y = slot.x, slot.y
    if not x or not y then
        self._btn_down = false
        if self.drag_note then self:commitRollStroke() end
        if self.active_note then self:allNotesOff() end
        return true
    end
    if Device.translateStylusXY then x, y = Device:translateStylusXY(x, y) end

    -- Lift or hover
    if not slot.id or slot.id == -1 then
        self._btn_down = false
        if self.drag_note then
            self:commitRollStroke()
            return true
        end
        if self.active_note then
            self:sendMidi3(0x80, self.active_note, 0)
            self.active_note = nil
            self.last_at = -1
        end
        if self.tab == "pad" and self.hover_cc and slot.id == nil and Device.wacom_in_range and inBox(x, y, self.xy_box) then
            local prox = clamp(1.0 - ((Device.wacom_distance or 60) / 130.0), 0, 1)
            self:updateXY(x, y, prox, false)
            return true
        end
        return true
    end

    -- Stylus touching!
    local bid = self:hitButton(x, y)
    if bid and not self.drag_note then
        if not self._btn_down then
            self._btn_down = true
            self:handleButton(bid)
        end
        return true
    end

    local p = clamp(Device.wacom_pressure or 0.65, 0.08, 1.0)
    if self.tab == "seq" and inBox(x, y, self.roll_box) then
        local step, pitch = self:xyToRollCell(x, y)
        local is_erase = self.erase_mode or Device.wacom_eraser
        if not self.drag_note then
            self.drag_note = { s0 = step, s1 = step, pitch = pitch, peak_p = p, erase = is_erase }
        else
            self.drag_note.s1 = step
            if p > self.drag_note.peak_p then self.drag_note.peak_p = p end
        end
        self:paintTo(Screen.bb, 0, 0)
        Screen:refreshA2(self.roll_box.x, self.roll_box.y, self.roll_box.w, self.roll_box.h)
        return true
    elseif self.tab == "pad" then
        if inBox(x, y, self.grid_box) then
            local note = self:padNoteAt(x, y)
            if self.active_note ~= note then
                if self.active_note then self:sendMidi3(0x80, self.active_note, 0) end
                local vel = clamp(math.floor(22 + p * 105 + 0.5), 1, 127)
                self:sendMidi3(0x90, note, vel)
                self.active_note = note
            else
                local at = clamp(math.floor(p * 127 + 0.5), 0, 127)
                if math.abs(at - self.last_at) >= 3 then
                    self.last_at = at
                    self:sendMidi2(0xD0, at) -- Channel Aftertouch
                end
            end
            return true
        elseif inBox(x, y, self.xy_box) then
            self._xy_touching = true
            self:updateXY(x, y, p, false)
            return true
        end
    end
    return true
end

function K78Sidecar:onTap(_, ges)
    local x, y = ges.pos.x, ges.pos.y
    local bid = self:hitButton(x, y)
    if bid then self:handleButton(bid); return true end
    if self.tab == "seq" and inBox(x, y, self.roll_box) then
        local step, pitch = self:xyToRollCell(x, y)
        self.drag_note = { s0 = step, s1 = step, pitch = pitch, peak_p = 0.75, erase = self.erase_mode }
        self:commitRollStroke()
    elseif self.tab == "pad" and inBox(x, y, self.grid_box) then
        local note = self:padNoteAt(x, y)
        self:sendMidi3(0x90, note, 96)
        UIManager:scheduleIn(0.18, function() self:sendMidi3(0x80, note, 0) end)
    end
    return true
end

function K78Sidecar:onPan(_, ges)
    local x, y = ges.pos.x, ges.pos.y
    if self.tab == "seq" and inBox(x, y, self.roll_box) then
        local step, pitch = self:xyToRollCell(x, y)
        if not self.drag_note then
            self.drag_note = { s0 = step, s1 = step, pitch = pitch, peak_p = 0.75, erase = self.erase_mode }
        else
            self.drag_note.s1 = step
        end
        self:paintTo(Screen.bb, 0, 0)
        Screen:refreshA2(self.roll_box.x, self.roll_box.y, self.roll_box.w, self.roll_box.h)
    elseif self.tab == "pad" and inBox(x, y, self.xy_box) then
        self._xy_last = { x = x, y = y }
        self:updateXY(x, y, 0.75, false)
    end
    return true
end

function K78Sidecar:onPanRelease()
    if self.drag_note then self:commitRollStroke() end
    if self._xy_last then
        self:updateXY(self._xy_last.x, self._xy_last.y, 0, true)
        self._xy_last = nil
    end
    return true
end

function K78Sidecar:paintPianoRoll(bb, ox, oy)
    local rb = self.roll_box
    bb:paintRect(ox + rb.x, oy + rb.y, rb.w, rb.h, WHITE)
    bb:paintBorder(ox + rb.x, oy + rb.y, rb.w, rb.h, 2, BLACK, 0)

    local row_h = rb.h / 16.0
    local col_w = rb.w / 16.0
    local p_start = self.page * 16

    -- Semitone rows (black keys shaded)
    for r = 0, 15 do
        local pitch = self.base_oct * 12 + (15 - r)
        local ry = oy + rb.y + math.floor(r * row_h)
        local rh = math.ceil(row_h)
        if IS_BLACK[pitch % 12] then
            bb:paintRect(ox + rb.x + 2, ry, rb.w - 4, rh, GRAY_BG)
        end
        if r > 0 then
            bb:paintRect(ox + rb.x + 1, ry, rb.w - 2, (pitch % 12 == 11) and 2 or 1, GRAY_LIGHT)
        end
        if (pitch % 12 == 0) or (pitch % 12 == 5) or (pitch % 12 == 9) then
            RenderText:renderUtf8Text(bb, ox + 12, ry + math.floor(rh * 0.72), self.font_lbl,
                noteLabel(pitch), true, false, (pitch % 12 == 0) and BLACK or GRAY_DARK)
        end
    end

    -- 16 step columns (beat lines bold every 4 steps)
    for c = 0, 15 do
        local cx = ox + rb.x + math.floor(c * col_w)
        if c > 0 then
            bb:paintRect(cx, oy + rb.y + 1, (c % 4 == 0) and 2 or 1, rb.h - 2, (c % 4 == 0) and GRAY_MID or GRAY_LIGHT)
        end
        if c % 4 == 0 then
            RenderText:renderUtf8Text(bb, cx + 4, oy + rb.y + rb.h + 18, self.font_lbl,
                tostring(p_start + c + 1), true, false, GRAY_DARK)
        end
    end

    -- Existing Sidecar notes: [step, micro, pitch, vel, len, flags]
    local lo_p = self.base_oct * 12
    local hi_p = lo_p + 15
    for _, n in ipairs(self.notes) do
        local s, micro, pitch, vel, len96 = n[1] or 0, n[2] or 0, n[3] or 60, n[4] or 100, n[5] or 96
        local dur_steps = math.max(0.25, len96 / 96.0)
        local s_beg = s + (micro / 96.0)
        local s_end = s_beg + dur_steps
        if pitch >= lo_p and pitch <= hi_p and s_end > p_start and s_beg < (p_start + 16) then
            local r = 15 - (pitch - lo_p)
            local x1 = ox + rb.x + math.floor(clamp((s_beg - p_start) / 16.0, 0, 1) * rb.w) + 2
            local x2 = ox + rb.x + math.floor(clamp((s_end - p_start) / 16.0, 0, 1) * rb.w) - 2
            local ny = oy + rb.y + math.floor(r * row_h) + 3
            local nh = math.max(8, math.floor(row_h) - 6)
            local fill = (vel >= 95) and BLACK or ((vel >= 55) and GRAY_DARK or GRAY_MID)
            bb:paintRect(x1, ny, math.max(8, x2 - x1), nh, fill)
        end
    end

    -- Live stroke preview
    if self.drag_note then
        local d = self.drag_note
        local s0 = math.min(d.s0, d.s1) - p_start
        local s1 = math.max(d.s0, d.s1) - p_start + 1
        local r = 15 - (d.pitch - lo_p)
        if r >= 0 and r <= 15 then
            local x1 = ox + rb.x + math.floor((s0 / 16.0) * rb.w) + 2
            local x2 = ox + rb.x + math.floor((s1 / 16.0) * rb.w) - 2
            local ny = oy + rb.y + math.floor(r * row_h) + 2
            bb:paintBorder(x1, ny, math.max(10, x2 - x1), math.max(10, math.floor(row_h) - 4), 3, BLACK, 0)
        end
    end

    -- 30 Hz Playhead cursor
    if self.play_step >= p_start and self.play_step < p_start + 16 then
        local px = ox + rb.x + math.floor(((self.play_step - p_start) / 16.0) * rb.w)
        bb:paintRect(px - 2, oy + rb.y + 2, 4, rb.h - 4, BLACK)
    end
end

function K78Sidecar:paintMidiPads(bb, ox, oy)
    local gb = self.grid_box
    bb:paintRect(ox + gb.x, oy + gb.y, gb.w, gb.h, WHITE)
    bb:paintBorder(ox + gb.x, oy + gb.y, gb.w, gb.h, 2, BLACK, 0)

    local cw = gb.w / 6.0
    local rh = gb.h / 4.0
    for r = 0, 3 do
        for c = 0, 5 do
            local px = ox + gb.x + math.floor(c * cw)
            local py = oy + gb.y + math.floor(r * rh)
            local pw = math.floor(cw)
            local ph = math.floor(rh)
            local note = self.base_oct * 12 + (3 - r) * 5 + c
            local bg = IS_BLACK[note % 12] and GRAY_BG or WHITE
            bb:paintRect(px + 3, py + 3, pw - 6, ph - 6, bg)
            bb:paintBorder(px + 3, py + 3, pw - 6, ph - 6, (note % 12 == 0) and 3 or 1, BLACK, 6)
            drawCentered(bb, self.font_btn, noteLabel(note), px, py, pw, ph, BLACK)
        end
    end

    local xb = self.xy_box
    bb:paintRect(ox + xb.x, oy + xb.y, xb.w, xb.h, GRAY_BG)
    bb:paintBorder(ox + xb.x, oy + xb.y, xb.w, xb.h, 2, BLACK, 6)
    bb:paintRect(ox + xb.x + math.floor(xb.w / 2), oy + xb.y + 6, 1, xb.h - 12, GRAY_MID)
    bb:paintRect(ox + xb.x + 6, oy + xb.y + math.floor(xb.h / 2), xb.w - 12, 1, GRAY_MID)
    drawCentered(bb, self.font_big, "PAVÉ XY 3D + PRESSION", ox + xb.x, oy + xb.y + math.floor(xb.h / 2) - 44, xb.w, 40, BLACK)
    drawCentered(bb, self.font_sm, "X = CC 1  •  Y = CC 74  •  Pression/Survol = CC 11", ox + xb.x, oy + xb.y + math.floor(xb.h / 2) + 4, xb.w, 34, GRAY_DARK)
    drawCentered(bb, self.font_sm, "Assigne via SIDECAR MENU > MIDI LEARN (TORSION / CORPUS / Rytm)", ox + xb.x, oy + xb.y + math.floor(xb.h / 2) + 38, xb.w, 34, GRAY_DARK)
end

function K78Sidecar:paintTo(bb, ox, oy)
    local W, H = Screen:getWidth(), Screen:getHeight()
    if W ~= self.dimen.w or H ~= self.dimen.h then self:computeLayout() end
    bb:paintRect(ox, oy, W, H, WHITE)

    for _, b in ipairs(self.buttons) do
        local bg = b.active and BLACK or GRAY_BG
        local fg = b.active and WHITE or BLACK
        bb:paintBorder(ox + b.x, oy + b.y, b.w, b.h, 2, BLACK, 4)
        bb:paintRect(ox + b.x + 2, oy + b.y + 2, b.w - 4, b.h - 4, bg)
        drawCentered(bb, self.font_sm, b.text, ox + b.x, oy + b.y, b.w, b.h, fg)
    end

    local info = string.format(
        "WS: %s  |  BPM %.1f  |  Pat %02d  |  Notes: %d  |  MIDI: %s  |  Stylet Wacom 4096 = Vélocité & Aftertouch",
        self.ws_status, self.bpm10 / 10.0, self.pattern, #self.notes,
        self.midi_dev or "inactif (touche Activer USB-MIDI)"
    )
    RenderText:renderUtf8Text(bb, ox + 12, oy + self.status_y + 20, self.font_sm, info, true, false, GRAY_DARK)

    if self.tab == "seq" then
        self:paintPianoRoll(bb, ox, oy)
    else
        self:paintMidiPads(bb, ox, oy)
    end
end

function K78Sidecar:_cleanup()
    if self.closed then return end
    self.closed = true
    UIManager:unschedule(self._tick_fn)
    self:allNotesOff()
    if self.midi_fd >= 0 then
        C.close(self.midi_fd)
        self.midi_fd = -1
    end
    self:disconnectWs("Fermé")
    if Screen._setWaterfall then Screen:_setWaterfall(false) end
    Device.input:registerStylusCallback(self._prev_stylus_cb)
    if self._saved_rot ~= nil and Screen:getRotationMode() ~= self._saved_rot then
        pcall(function() Screen:setRotationMode(self._saved_rot) end)
    end
end

function K78Sidecar:onSuspend()
    self:allNotesOff()
    self:disconnectWs("Veille")
    if Screen._setWaterfall then Screen:_setWaterfall(false) end
end

function K78Sidecar:onCloseWidget()
    self:_cleanup()
end

function K78Sidecar:onClose()
    if self.closed then return true end
    self:_cleanup()
    UIManager:close(self)
    UIManager:setDirty("all", "full")
    return true
end

return function(ui)
    local app = K78Sidecar:new{}
    UIManager:show(app)
    UIManager:setDirty(app, "full")
end
