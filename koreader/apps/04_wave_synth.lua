--[[
K78-WAVE — Sculpteur d'Onde & Synthétiseur Expressif (Wavetable A<->B + Theremin Survol + Drones)
pour Likebook Ares Note K78W (WM8904 48kHz, Stylet Wacom EMR 4096 niveaux + Survol sans contact).

  - Moitié HAUTE : Grand oscilloscope interactif pour dessiner/sculpter Onde A et Onde B en direct
    (+ outils DSP : Lisser, Plier/Wavefolder, +Harmoniques, Symétrie, GENDYN, Export WAV)
  - Moitié BASSE : Grand ruban expressif (X = hauteur, Y = Morph Onde A <-> Onde B & Filtre,
    Pression 4096 niveaux OU Survol sans toucher = Volume/Intensité, + Drones polyphoniques figés !)
]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local RenderText = require("ui/rendertext")
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local time = require("ui/time")

local C = ffi.C
local Screen = Device.screen
require("ffi/posix_h")

pcall(ffi.cdef, [[
struct upic_arc {
    int32_t active;
    int32_t wave_bank;
    int32_t t_start;
    int32_t t_end;
    float   pan;
    float   gain;
    float   pitch[256];
    float   amp[256];
};
struct upic_shm {
    uint32_t magic;
    int32_t  quit;
    int32_t  playing;
    int32_t  loop;
    float    duration_sec;
    float    playhead;
    float    seek_req;
    int32_t  volume;
    float    reverb_mix;
    int32_t  gendyn_chaos;
    int32_t  live_on;
    int32_t  live_wave;
    float    live_pitch;
    float    live_amp;
    float    live_morph;
    float    live_filter;
    float    live_pan;
    int32_t  export_req;
    char     export_path[128];
    float    custom_wt[256];
    float    custom_wt_b[256];
    struct upic_arc arcs[48];
};
]])

local UPIC_MAGIC   = 0x43495055
local UPIC_WT_SIZE = 256
local MAX_DRONES   = 6
local SHM_SIZE     = 102400
local SHM_PATH     = "/tmp/k78_upic.shm"
local MUSIC_DIR    = "/data/music"

local BLACK      = Blitbuffer.COLOR_BLACK
local WHITE      = Blitbuffer.COLOR_WHITE
local GRAY_DARK  = Blitbuffer.Color8(0x40)
local GRAY_MID   = Blitbuffer.Color8(0x90)
local GRAY_LIGHT = Blitbuffer.Color8(0xD8)
local GRAY_BG    = Blitbuffer.Color8(0xF0)

local ECHO_LEVELS = { 0.0, 0.35, 0.65 }
local SCALES = {
    { id = "libre",  label = "LIBRE",  semis = nil },
    { id = "penta",  label = "PENTA",  semis = { 0, 2, 4, 7, 9 } },
    { id = "chrom",  label = "CHROM",  semis = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 } },
    { id = "crible", label = "CRIBLE", semis = { 0, 1, 3, 5, 6, 9 } },
}

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function drawThickLine(bb, x0, y0, x1, y1, thick, color)
    local dx = x1 - x0
    local dy = y1 - y0
    local steps = math.max(1, math.ceil(math.max(math.abs(dx), math.abs(dy)) / math.max(1, thick * 0.45)))
    local half = math.floor(thick / 2)
    for s = 0, steps do
        local t = s / steps
        local x = math.floor(x0 + dx * t + 0.5) - half
        local y = math.floor(y0 + dy * t + 0.5) - half
        bb:paintRect(x, y, thick, thick, color)
    end
end

local function drawTextCentered(bb, face, text, rx, ry, rw, rh, color)
    local metrics = RenderText:sizeUtf8Text(0, rw - 6, face, text, true, false)
    local tx = rx + math.max(3, math.floor((rw - metrics.x) / 2))
    local ty = ry + math.floor((rh + face.size * 0.72) / 2)
    RenderText:renderUtf8Text(bb, tx, ty, face, text, true, false, color or BLACK)
end

local function inBox(x, y, b)
    return x >= b.x and x <= (b.x + b.w) and y >= b.y and y <= (b.y + b.h)
end

local K78Wave = InputContainer:extend{
    name = "k78_wave",
    covers_fullscreen = true,
}

function K78Wave:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.font_btn = Font:getFace("smallinfofont", 16)
    self.font_sm  = Font:getFace("smallinfofont", 15)
    self.font_lbl = Font:getFace("smallinfofont", 14)

    self.edit_bank = "A"       -- "A" | "B"
    self.use_gendyn = false
    self.hover_mode = true     -- Contactless Hover Theremin ON by default!
    self.echo_idx = 2          -- 35%
    self.scale_idx = 1         -- Libre
    self.drones = {}           -- list of { slot_idx, pitch_norm, morph }
    self.last_pad_pitch = 0.40 -- A3 (220 Hz)
    self.last_pad_morph = 0.0
    self.drawing = nil
    self._last_btn_t = nil
    self._hover_active = false
    self._hover_last_t = nil
    self.closed = false

    if not self:connectEngine() then
        UIManager:show(InfoMessage:new{ text = "Impossible de démarrer /usr/local/bin/k78_upic_engine." })
        return
    end

    self:computeLayout()

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Pan = { GestureRange:new{ ges = "pan", range = self.dimen } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
    }
    self.key_events = {
        Close = { { "Back" }, doc = "Quitter K78-WAVE" },
    }

    self._prev_stylus_cb = Device.input.stylus_callback
    Device.input:registerStylusCallback(function(inp, slot)
        return self:onStylusSlot(slot)
    end)

    self._hover_wd = function()
        if self.closed then return end
        if self._hover_active and not self.drawing then
            local now = time.now()
            if (not Device.wacom_in_range) or (self._hover_last_t and time.to_ms(now - self._hover_last_t) > 220) then
                self._hover_active = false
                if self.shm then self.shm.live_on = 0 end
                self._hover_wd_armed = false
                return
            end
            UIManager:scheduleIn(0.12, self._hover_wd)
        else
            self._hover_wd_armed = false
        end
    end

    -- Initialize Wave A = rich warm sine+2nd, Wave B = metallic folded saw
    self:fillWave(self.shm.custom_wt, "sine")
    self:fillWave(self.shm.custom_wt_b, "saw")
    self.shm.duration_sec = 4.0
    self.shm.loop = 1
    self.shm.playing = 1 -- keeps any latched drones running continuously!
    self.shm.live_filter = 0.85
    self.shm.live_morph = 0.0
end

function K78Wave:connectEngine()
    os.execute("killall k78_upic_engine 2>/dev/null || true")
    os.execute("rm -f " .. SHM_PATH)
    os.execute("/usr/local/bin/k78_upic_engine >/tmp/upic_engine.log 2>&1 &")
    for _ = 1, 30 do
        local fd = C.open(SHM_PATH, 2)
        if fd >= 0 then
            local addr = C.mmap(nil, SHM_SIZE, 3, 1, fd, 0)
            if addr ~= ffi.cast("void*", -1) then
                local shm = ffi.cast("struct upic_shm*", addr)
                if shm.magic == UPIC_MAGIC then
                    self.shm_fd = fd
                    self.shm_addr = addr
                    self.shm = shm
                    return true
                end
                C.munmap(addr, SHM_SIZE)
            end
            C.close(fd)
        end
        C.usleep(50000)
    end
    return false
end

function K78Wave:computeLayout()
    local W, H = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    local pad = 10

    self.row1_y = pad
    self.row1_h = 72
    self.wave_hdr_y = self.row1_y + self.row1_h + 10
    local wave_y = self.wave_hdr_y + 34
    local wave_h = math.floor(H * 0.34)
    self.wave_box = { x = pad, y = wave_y, w = W - 2 * pad, h = wave_h }

    self.dsp1_y = wave_y + wave_h + 10
    self.dsp1_h = 64
    self.dsp2_y = self.dsp1_y + self.dsp1_h + 6
    self.dsp2_h = 64

    self.pad_hdr_y = self.dsp2_y + self.dsp2_h + 14
    local pad_y = self.pad_hdr_y + 34
    self.play_box = { x = pad, y = pad_y, w = W - 2 * pad, h = H - pad_y - 38 }

    self:rebuildButtons()
end

function K78Wave:rebuildButtons()
    local W = self.dimen.w
    local pad = 10
    local gap = 6
    local vol = self.shm and self.shm.volume or 78

    local r1 = {
        { id = "bank_a", text = "ONDE A", active = (self.edit_bank == "A" and not self.use_gendyn) },
        { id = "bank_b", text = "ONDE B", active = (self.edit_bank == "B" and not self.use_gendyn) },
        { id = "gendyn", text = "GENDYN", active = self.use_gendyn },
        { id = "hover",  text = self.hover_mode and "SURVOL ON" or "SURVOL", active = self.hover_mode },
        { id = "scale",  text = SCALES[self.scale_idx].label },
        { id = "echo",   text = string.format("ÉCHO %d%%", math.floor(ECHO_LEVELS[self.echo_idx] * 100 + 0.5)) },
        { id = "vol_dn", text = "VOL -" },
        { id = "vol_up", text = string.format("VOL+%d", vol) },
        { id = "quit",   text = "✕" },
    }
    local d1 = {
        { id = "p_sine", text = "Sinus" },
        { id = "p_tri",  text = "Triangle" },
        { id = "p_saw",  text = "Scie" },
        { id = "p_sq",   text = "Carré" },
        { id = "p_rand", text = "Chaos" },
        { id = "add_dr", text = string.format("+ DRONE (%d)", #self.drones), active = (#self.drones > 0) },
        { id = "clr_dr", text = "STOP DRONES" },
    }
    local d2 = {
        { id = "dsp_smooth", text = "Lisser" },
        { id = "dsp_fold",   text = "Plier (Fold)" },
        { id = "dsp_harm",   text = "+ Harmoniques" },
        { id = "dsp_sym",    text = "Symétrie" },
        { id = "dsp_norm",   text = "Normaliser" },
        { id = "wav",        text = "EXPORT WAV" },
    }

    self.buttons = {}
    local function layoutRow(specs, y, h)
        local n = #specs
        local bw = math.floor((W - 2 * pad - (n - 1) * gap) / n)
        for i, s in ipairs(specs) do
            local bx = pad + (i - 1) * (bw + gap)
            local w = (i == n) and (W - pad - bx) or bw
            table.insert(self.buttons, {
                id = s.id, text = s.text, active = s.active,
                x = bx, y = y, w = w, h = h,
            })
        end
    end
    layoutRow(r1, self.row1_y, self.row1_h)
    layoutRow(d1, self.dsp1_y, self.dsp1_h)
    layoutRow(d2, self.dsp2_y, self.dsp2_h)
end

function K78Wave:activeWT()
    if not self.shm then return nil end
    return (self.edit_bank == "B") and self.shm.custom_wt_b or self.shm.custom_wt
end

function K78Wave:fillWave(wt, kind)
    local seed = math.floor(os.time() * 131 + math.random() * 65535)
    for i = 0, UPIC_WT_SIZE - 1 do
        local ph = i / UPIC_WT_SIZE
        local v = 0
        if kind == "sine" then
            v = math.sin(ph * 2 * math.pi) * 0.92
        elseif kind == "tri" then
            v = (ph < 0.25) and (ph * 4) or ((ph < 0.75) and (2 - ph * 4) or (ph * 4 - 4))
            v = v * 0.92
        elseif kind == "saw" then
            for h = 1, 10 do v = v + math.sin(ph * h * 2 * math.pi) / h end
            v = v * 0.56
        elseif kind == "square" then
            for h = 1, 11, 2 do v = v + math.sin(ph * h * 2 * math.pi) / h end
            v = v * 0.74
        else
            seed = (seed * 1664525 + 1013904223) % 4294967296
            local r = (seed / 2147483648.0) - 1.0
            v = 0.5 * math.sin(ph * 2 * math.pi + 1.8 * math.sin(ph * 5 * math.pi)) + 0.42 * r
        end
        wt[i] = clamp(v, -0.98, 0.98)
    end
end

function K78Wave:applyDSP(op)
    local wt = self:activeWT()
    if not wt then return end
    local tmp = {}
    for i = 0, UPIC_WT_SIZE - 1 do tmp[i] = wt[i] end

    if op == "smooth" then
        for i = 0, UPIC_WT_SIZE - 1 do
            local im = (i - 1 + UPIC_WT_SIZE) % UPIC_WT_SIZE
            local ip = (i + 1) % UPIC_WT_SIZE
            wt[i] = 0.25 * tmp[im] + 0.50 * tmp[i] + 0.25 * tmp[ip]
        end
    elseif op == "fold" then
        -- Buchla-style wavefolder!
        for i = 0, UPIC_WT_SIZE - 1 do
            local v = tmp[i] * 1.55
            if v > 0.95 then v = 1.90 - v elseif v < -0.95 then v = -1.90 - v end
            wt[i] = clamp(v, -0.98, 0.98)
        end
    elseif op == "harm" then
        for i = 0, UPIC_WT_SIZE - 1 do
            local ph = i / UPIC_WT_SIZE
            local v = tmp[i] * 0.85 + 0.16 * math.sin(ph * 6 * math.pi) + 0.10 * math.sin(ph * 10 * math.pi)
            wt[i] = clamp(v, -0.98, 0.98)
        end
    elseif op == "sym" then
        local half = UPIC_WT_SIZE / 2
        for i = 0, half - 1 do
            wt[i + half] = -tmp[i]
        end
    elseif op == "norm" then
        local pk = 0.01
        for i = 0, UPIC_WT_SIZE - 1 do
            local a = math.abs(tmp[i])
            if a > pk then pk = a end
        end
        local g = 0.94 / pk
        for i = 0, UPIC_WT_SIZE - 1 do wt[i] = clamp(tmp[i] * g, -0.98, 0.98) end
    end
end

function K78Wave:quantizePitch(p)
    local sc = SCALES[self.scale_idx]
    if not sc or not sc.semis then return clamp(p, 0, 1) end
    local semi = clamp(p, 0, 1) * 60.0
    local oct = math.floor(semi / 12.0)
    local rem = semi - oct * 12.0
    local best, best_d = sc.semis[1], 99
    for _, s in ipairs(sc.semis) do
        local d = math.abs(rem - s)
        if d < best_d then best, best_d = s, d end
    end
    return clamp((oct * 12.0 + best) / 60.0, 0, 1)
end

function K78Wave:addDrone(pitch_norm)
    if not self.shm then return end
    if #self.drones >= MAX_DRONES then
        local old = table.remove(self.drones, 1)
        self.shm.arcs[old.slot].active = 0
    end
    local slot = 0
    for i = 0, MAX_DRONES - 1 do
        if self.shm.arcs[i].active == 0 then slot = i; break end
    end
    local arc = self.shm.arcs[slot]
    arc.wave_bank = self.use_gendyn and 3 or 0
    arc.t_start = 0
    arc.t_end = 255
    arc.pan = (#self.drones % 2 == 0) and -0.45 or 0.45
    arc.gain = 0.65
    for c = 0, 255 do
        arc.pitch[c] = pitch_norm
        arc.amp[c] = 0.85
    end
    arc.active = 1
    self.shm.playing = 1
    table.insert(self.drones, { slot = slot, pitch = pitch_norm })
end

function K78Wave:clearDrones()
    if not self.shm then return end
    for i = 0, MAX_DRONES - 1 do self.shm.arcs[i].active = 0 end
    self.drones = {}
end

function K78Wave:doExportWav()
    if not self.shm then return end
    if lfs.attributes(MUSIC_DIR, "mode") ~= "directory" then pcall(lfs.mkdir, MUSIC_DIR) end
    -- If no drone is latched, temporarily place a 4s audition arc at last played pitch so WAV isn't silent!
    local temp_added = false
    if #self.drones == 0 then
        self:addDrone(self.last_pad_pitch)
        temp_added = true
    end
    local fname = MUSIC_DIR .. "/wave_" .. os.date("%Y%m%d_%H%M%S") .. ".wav"
    ffi.fill(self.shm.export_path, 128, 0)
    ffi.copy(self.shm.export_path, fname, math.min(127, #fname))
    self.shm.export_req = 1
    for _ = 1, 80 do
        if self.shm.export_req == 2 or self.shm.export_req < 0 then break end
        C.usleep(25000)
    end
    local ok = (self.shm.export_req == 2)
    self.shm.export_req = 0
    if temp_added then self:clearDrones() end
    if ok then
        local sz = lfs.attributes(fname, "size") or 0
        UIManager:show(InfoMessage:new{
            text = string.format("Export WAV réussi !\n%s\n(%.0f Ko, 48 kHz stéréo)", fname, sz / 1024),
            timeout = 3,
        })
    else
        UIManager:show(InfoMessage:new{ text = "Erreur export WAV.", timeout = 2 })
    end
end

function K78Wave:handleButton(id)
    local now = time.now()
    if self._last_btn_t and time.to_ms(now - self._last_btn_t) < 160 then return end
    self._last_btn_t = now
    local shm = self.shm
    if not shm then return end

    if id == "bank_a" then
        self.edit_bank = "A"; self.use_gendyn = false; shm.live_morph = 0.0
    elseif id == "bank_b" then
        self.edit_bank = "B"; self.use_gendyn = false; shm.live_morph = 1.0
    elseif id == "gendyn" then
        self.use_gendyn = not self.use_gendyn
        for _, dr in ipairs(self.drones) do
            shm.arcs[dr.slot].wave_bank = self.use_gendyn and 3 or 0
        end
    elseif id == "hover" then
        self.hover_mode = not self.hover_mode
        if not self.hover_mode then self._hover_active = false; shm.live_on = 0 end
    elseif id == "scale" then
        self.scale_idx = (self.scale_idx % #SCALES) + 1
    elseif id == "echo" then
        self.echo_idx = (self.echo_idx % #ECHO_LEVELS) + 1
        shm.reverb_mix = ECHO_LEVELS[self.echo_idx]
    elseif id == "vol_dn" then
        shm.volume = clamp(shm.volume - 10, 0, 100)
    elseif id == "vol_up" then
        shm.volume = clamp(shm.volume + 10, 0, 100)
    elseif id == "p_sine" then self:fillWave(self:activeWT(), "sine"); self.use_gendyn = false
    elseif id == "p_tri"  then self:fillWave(self:activeWT(), "tri");  self.use_gendyn = false
    elseif id == "p_saw"  then self:fillWave(self:activeWT(), "saw");  self.use_gendyn = false
    elseif id == "p_sq"   then self:fillWave(self:activeWT(), "square"); self.use_gendyn = false
    elseif id == "p_rand" then self:fillWave(self:activeWT(), "rand"); self.use_gendyn = false
    elseif id == "dsp_smooth" then self:applyDSP("smooth")
    elseif id == "dsp_fold"   then self:applyDSP("fold")
    elseif id == "dsp_harm"   then self:applyDSP("harm")
    elseif id == "dsp_sym"    then self:applyDSP("sym")
    elseif id == "dsp_norm"   then self:applyDSP("norm")
    elseif id == "add_dr"     then self:addDrone(self.last_pad_pitch)
    elseif id == "clr_dr"     then self:clearDrones()
    elseif id == "wav"        then self:doExportWav(); return
    elseif id == "quit"       then self:onClose(); return
    end

    self:rebuildButtons()
    UIManager:setDirty(self, "ui")
end

function K78Wave:hitButton(x, y)
    for _, b in ipairs(self.buttons) do
        if inBox(x, y, b) then return b.id end
    end
    return nil
end

function K78Wave:updateWaveSculpt(x, y, is_stylus)
    local wb = self.wave_box
    local wt = self:activeWT()
    if not wt then return end
    local u = clamp((x - wb.x) / wb.w, 0, 1)
    local idx = math.floor(u * (UPIC_WT_SIZE - 1) + 0.5)
    local v = clamp(1.0 - 2.0 * ((y - wb.y) / wb.h), -0.98, 0.98)

    local d = self.drawing
    if d and d.last_idx then
        local i0, i1 = d.last_idx, idx
        local v0, v1 = d.last_v, v
        if i0 > i1 then i0, i1, v0, v1 = i1, i0, v1, v0 end
        for k = i0, i1 do
            local f = (i1 > i0) and ((k - i0) / (i1 - i0)) or 0
            wt[k] = v0 + (v1 - v0) * f
        end
    else
        wt[idx] = v
    end
    if d then d.last_idx, d.last_v = idx, v end

    -- Audition sculpted wave LIVE if no drone is already sounding!
    self.shm.live_wave = 0
    self.shm.live_morph = (self.edit_bank == "B") and 1.0 or 0.0
    self.shm.live_filter = 1.0
    if #self.drones == 0 then
        self.shm.live_pitch = self.last_pad_pitch
        local p = is_stylus and (Device.wacom_pressure or 0.5) or 0.7
        self.shm.live_amp = clamp(0.25 + 0.75 * (p ^ 0.65), 0.25, 1.0)
        self.shm.live_on = 1
    end

    UIManager:setDirty(self, "fast", Geom:new{ x = wb.x, y = wb.y, w = wb.w, h = wb.h })
end

-- Play Pad: X = 4-octave pitch (0.0..0.80 = 55..880 Hz), Y = Wave A<->B Morph & Filter, Pressure/Hover = Intensity!
function K78Wave:updatePlayPad(x, y, amp)
    local pb = self.play_box
    local shm = self.shm
    if not shm then return end
    local u = clamp((x - pb.x) / pb.w, 0, 1)
    local v = clamp(1.0 - (y - pb.y) / pb.h, 0, 1) -- bottom=0 (Wave A), top=1 (Wave B)
    local pitch = self:quantizePitch(u * 0.80)    -- 4 full octaves: A1 (55 Hz) .. A5 (880 Hz)
    self.last_pad_pitch = pitch
    self.last_pad_morph = v

    shm.live_wave = self.use_gendyn and 3 or 0
    shm.live_pitch = pitch
    shm.live_morph = v
    shm.live_filter = clamp(0.18 + 0.82 * v, 0.18, 1.0)
    shm.live_amp = clamp(amp, 0.08, 1.0)
    shm.live_pan = (u * 2.0 - 1.0) * 0.75
    shm.live_on = 1
end

function K78Wave:onStylusSlot(slot)
    if self.closed or not slot then return false end
    local x, y = slot.x, slot.y
    if not x or not y then
        if not slot.id or slot.id == -1 then
            self._btn_down = false
            if self.drawing then
                self.drawing = nil
                if self.shm then self.shm.live_on = 0 end
                UIManager:setDirty(self, "ui", Geom:new{ x = self.wave_box.x, y = self.wave_box.y, w = self.wave_box.w, h = self.wave_box.h })
            end
            if self._hover_active and not Device.wacom_in_range then
                self._hover_active = false
                if self.shm then self.shm.live_on = 0 end
            end
            return true
        end
        return false
    end

    if Device.translateStylusXY then
        x, y = Device:translateStylusXY(x, y)
    else
        local rot = Screen:getTouchRotation()
        local W, H = Screen:getWidth(), Screen:getHeight()
        if rot == 1 then x, y = W - y, x
        elseif rot == 2 then x, y = W - x, H - y
        elseif rot == 3 then x, y = y, H - x end
    end

    -- Hover or lift
    if not slot.id or slot.id == -1 then
        self._btn_down = false
        if self.drawing then
            local kind = self.drawing.kind
            self.drawing = nil
            if self.shm then self.shm.live_on = 0 end
            if kind == "wave" then
                UIManager:setDirty(self, "ui", Geom:new{ x = self.wave_box.x, y = self.wave_box.y, w = self.wave_box.w, h = self.wave_box.h })
            end
            return true
        end
        -- Contactless Hover Theremin on Play Pad!
        if self.hover_mode and slot.id == nil and Device.wacom_in_range and inBox(x, y, self.play_box) then
            local dist = Device.wacom_distance or 50
            local prox = clamp(1.0 - (dist / 120.0), 0.12, 1.0)
            self:updatePlayPad(x, y, prox)
            self._hover_active = true
            self._hover_last_t = time.now()
            if not self._hover_wd_armed then
                self._hover_wd_armed = true
                UIManager:scheduleIn(0.15, self._hover_wd)
            end
            return true
        elseif self._hover_active then
            self._hover_active = false
            if self.shm then self.shm.live_on = 0 end
        end
        return false
    end

    -- Touching screen with Wacom stylus
    self._hover_active = false
    if self.drawing then
        if self.drawing.kind == "wave" then
            self:updateWaveSculpt(x, y, true)
        else
            local p = Device.wacom_pressure or 0.5
            self:updatePlayPad(x, y, clamp(0.16 + 0.84 * (p ^ 0.65), 0.16, 1.0))
        end
        return true
    end

    local bid = self:hitButton(x, y)
    if bid then
        if not self._btn_down then
            self._btn_down = true
            self:handleButton(bid)
        end
        return true
    end

    if inBox(x, y, self.wave_box) then
        self.drawing = { kind = "wave" }
        self:updateWaveSculpt(x, y, true)
        return true
    elseif inBox(x, y, self.play_box) then
        self.drawing = { kind = "pad" }
        local p = Device.wacom_pressure or 0.5
        self:updatePlayPad(x, y, clamp(0.16 + 0.84 * (p ^ 0.65), 0.16, 1.0))
        return true
    end
    return true
end

function K78Wave:onTap(_, ges)
    local x, y = ges.pos.x, ges.pos.y
    local bid = self:hitButton(x, y)
    if bid then self:handleButton(bid); return true end
    if inBox(x, y, self.wave_box) then
        self.drawing = { kind = "wave" }
        self:updateWaveSculpt(x, y, false)
        self.drawing = nil
        if self.shm then self.shm.live_on = 0 end
    elseif inBox(x, y, self.play_box) then
        self:updatePlayPad(x, y, 0.78)
        UIManager:scheduleIn(0.25, function()
            if not self.closed and not self.drawing and not self._hover_active and self.shm then
                self.shm.live_on = 0
            end
        end)
    end
    return true
end

function K78Wave:onPan(_, ges)
    local x, y = ges.pos.x, ges.pos.y
    if not self.drawing then
        local bid = self:hitButton(x, y)
        if bid then self:handleButton(bid); return true end
        if inBox(x, y, self.wave_box) then
            self.drawing = { kind = "wave" }
            self:updateWaveSculpt(x, y, false)
        elseif inBox(x, y, self.play_box) then
            self.drawing = { kind = "pad" }
            self:updatePlayPad(x, y, 0.80)
        end
    else
        if self.drawing.kind == "wave" then
            self:updateWaveSculpt(x, y, false)
        else
            self:updatePlayPad(x, y, 0.80)
        end
    end
    return true
end

function K78Wave:onPanRelease()
    if self.drawing then
        local kind = self.drawing.kind
        self.drawing = nil
        if self.shm then self.shm.live_on = 0 end
        if kind == "wave" then
            UIManager:setDirty(self, "ui", Geom:new{ x = self.wave_box.x, y = self.wave_box.y, w = self.wave_box.w, h = self.wave_box.h })
        end
    end
    return true
end

function K78Wave:paintTo(bb, ox, oy)
    local W, H = self.dimen.w, self.dimen.h
    bb:paintRect(ox, oy, W, H, WHITE)

    for _, b in ipairs(self.buttons) do
        local bg = b.active and BLACK or GRAY_BG
        local fg = b.active and WHITE or BLACK
        bb:paintBorder(ox + b.x, oy + b.y, b.w, b.h, 2, BLACK, 4)
        bb:paintRect(ox + b.x + 2, oy + b.y + 2, b.w - 4, b.h - 4, bg)
        drawTextCentered(bb, self.font_btn, b.text, ox + b.x, oy + b.y, b.w, b.h, fg)
    end

    -- Giant Waveform Oscilloscope
    RenderText:renderUtf8Text(bb, ox + 14, oy + self.wave_hdr_y + 22, self.font_sm,
        string.format("SCULPTEUR D'ONDE [%s] — Dessine directement la forme d'onde au stylet ou au doigt",
            self.use_gendyn and "GENDYN STOCHASTIQUE" or ("ONDE " .. self.edit_bank)),
        true, false, BLACK)
    local wb = self.wave_box
    bb:paintRect(ox + wb.x, oy + wb.y, wb.w, wb.h, WHITE)
    bb:paintBorder(ox + wb.x, oy + wb.y, wb.w, wb.h, 2, BLACK, 0)
    -- Gridlines
    local mid_y = oy + wb.y + math.floor(wb.h / 2)
    bb:paintRect(ox + wb.x + 2, mid_y, wb.w - 4, 2, GRAY_MID)
    bb:paintRect(ox + wb.x + 2, oy + wb.y + math.floor(wb.h * 0.25), wb.w - 4, 1, GRAY_LIGHT)
    bb:paintRect(ox + wb.x + 2, oy + wb.y + math.floor(wb.h * 0.75), wb.w - 4, 1, GRAY_LIGHT)
    for k = 1, 3 do
        bb:paintRect(ox + wb.x + math.floor(wb.w * k / 4), oy + wb.y + 2, 1, wb.h - 4, GRAY_LIGHT)
    end

    -- Draw inactive wave subtly in gray, active wave bold black!
    if self.shm then
        local other = (self.edit_bank == "B") and self.shm.custom_wt or self.shm.custom_wt_b
        local cur = self:activeWT()
        local px0, py0
        for i = 0, UPIC_WT_SIZE - 1, 2 do
            local sx = ox + wb.x + 2 + math.floor(i * (wb.w - 4) / (UPIC_WT_SIZE - 1))
            local sy = oy + wb.y + math.floor((1.0 - other[i]) * 0.5 * (wb.h - 14)) + 7
            if px0 then drawThickLine(bb, px0, py0, sx, sy, 2, GRAY_LIGHT) end
            px0, py0 = sx, sy
        end
        px0, py0 = nil, nil
        for i = 0, UPIC_WT_SIZE - 1 do
            local sx = ox + wb.x + 2 + math.floor(i * (wb.w - 4) / (UPIC_WT_SIZE - 1))
            local sy = oy + wb.y + math.floor((1.0 - cur[i]) * 0.5 * (wb.h - 14)) + 7
            if px0 then drawThickLine(bb, px0, py0, sx, sy, 5, BLACK) end
            px0, py0 = sx, sy
        end
    end

    -- Giant Expressive Play Pad (Ribbon / Hover Theremin)
    RenderText:renderUtf8Text(bb, ox + 14, oy + self.pad_hdr_y + 22, self.font_sm,
        self.hover_mode
            and "PAD EXPRESSIF (SURVOL ON : joue sans toucher !)  |  X = Hauteur  |  Y = Morph A↔B & Filtre"
            or "PAD EXPRESSIF (Tactile & Pression 4096)  |  X = Hauteur  |  Y = Morph A↔B & Filtre",
        true, false, BLACK)
    local pb = self.play_box
    bb:paintRect(ox + pb.x, oy + pb.y, pb.w, pb.h, WHITE)
    bb:paintBorder(ox + pb.x, oy + pb.y, pb.w, pb.h, 2, BLACK, 0)

    -- Horizontal Morph guides (Wave A bottom -> Wave B top)
    bb:paintRect(ox + pb.x + 2, oy + pb.y + math.floor(pb.h / 2), pb.w - 4, 1, GRAY_MID)
    RenderText:renderUtf8Text(bb, ox + pb.x + 12, oy + pb.y + 28, self.font_lbl, "↑ ONDE B (Brillant)", true, false, GRAY_DARK)
    RenderText:renderUtf8Text(bb, ox + pb.x + 12, oy + pb.y + pb.h - 12, self.font_lbl, "↓ ONDE A (Chaud)", true, false, GRAY_DARK)

    -- Vertical Octave lines across 4 octaves (A1 55Hz .. A5 880Hz)
    local octs = { "A1 55Hz", "A2 110Hz", "A3 220Hz", "A4 440Hz", "A5 880Hz" }
    for i = 0, 4 do
        local gx = ox + pb.x + math.floor(i * (pb.w - 1) / 4)
        if i > 0 and i < 4 then
            bb:paintRect(gx, oy + pb.y + 2, 2, pb.h - 4, GRAY_MID)
        end
        -- Semitone subtle ticks between octaves
        if i < 4 then
            for s = 1, 11 do
                local tx = ox + pb.x + math.floor((i + s / 12) * (pb.w - 1) / 4)
                bb:paintRect(tx, oy + pb.y + pb.h - 24, 1, 22, GRAY_LIGHT)
            end
        end
        local lx = (i == 4) and (gx - 90) or (gx + 4)
        RenderText:renderUtf8Text(bb, lx, oy + pb.y + pb.h + 24, self.font_lbl, octs[i + 1], true, false, GRAY_DARK)
    end

    -- Draw latched drone markers on the Play Pad!
    for _, dr in ipairs(self.drones) do
        local dx = ox + pb.x + math.floor(clamp(dr.pitch / 0.80, 0, 1) * (pb.w - 1))
        bb:paintRect(dx - 3, oy + pb.y + 4, 6, pb.h - 8, GRAY_DARK)
        bb:paintRect(dx - 12, oy + pb.y + math.floor(pb.h / 2) - 12, 24, 24, BLACK)
    end
end

function K78Wave:_cleanup()
    if self.closed then return end
    self.closed = true
    UIManager:unschedule(self._hover_wd)
    Device.input:registerStylusCallback(self._prev_stylus_cb)
    if Screen._setWaterfall then Screen:_setWaterfall(false) end
    if self.shm then
        self.shm.live_on = 0
        self.shm.playing = 0
        self.shm.quit = 1
        C.munmap(self.shm_addr, SHM_SIZE)
        C.close(self.shm_fd)
        self.shm = nil
    end
end

function K78Wave:onSuspend()
    if self.shm then
        self.shm.live_on = 0
        self.shm.playing = 0
    end
    if Screen._setWaterfall then Screen:_setWaterfall(false) end
end

function K78Wave:onCloseWidget()
    self:_cleanup()
end

function K78Wave:onClose()
    if self.closed then return true end
    self:_cleanup()
    UIManager:close(self)
    UIManager:setDirty("all", "full")
    return true
end

return function(ui)
    local app = K78Wave:new{}
    if app.shm then
        UIManager:show(app)
        UIManager:setDirty(app, "full")
    end
end
