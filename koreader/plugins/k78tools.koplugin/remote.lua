--[[
remote.lua — Télécommande Web / PWA iOS & Bibliothèque fluide pour Likebook K78W (port 8780).

S'intègre directement dans la boucle d'événements de KOReader (UIManager:insertZMQ) avec un
socket TCP non-bloquant (timeout 0s = ~0 % CPU au repos), survit aux bascules
FileManager <-> ReaderUI, se coupe automatiquement en veille (onSuspend) et repart au réveil.
Accessible sur iPhone via Safari / WebApp écran d'accueil :
  - Wi-Fi local : http://<IP-WiFi>:8780
  - Tailscale   : http://<IP-Tailscale-K78W>:8780
  - USB RNDIS   : http://192.168.7.2:8780
]]--

local DataStorage = require("datastorage")
local Device = require("device")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local ReadCollection = require("readcollection")
local ReadHistory = require("readhistory")
local UIManager = require("ui/uimanager")
local ffiUtil = require("ffi/util")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socket = require("socket")

local Screen = Device.screen

local PORT = 8780
local BOOKS_ROOT = "/data/books"
local VALID_EXT = {
    epub = true, pdf = true, djvu = true, mobi = true, azw3 = true,
    fb2 = true, cbz = true, cbr = true, txt = true, md = true, html = true, rtf = true,
}

local HTML_PAGE = [=[<!DOCTYPE html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="K78">
<title>K78 Télécommande</title>
<style>
:root{--bg:#0f1115;--card:#1a1d24;--line:#2a2f3a;--txt:#f3f4f6;--mut:#9ca3af;--acc:#60a5fa;--ok:#34d399}
@media(prefers-color-scheme:light){:root{--bg:#f4f5f7;--card:#ffffff;--line:#e5e7eb;--txt:#111827;--mut:#6b7280;--acc:#2563eb;--ok:#059669}}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{margin:0;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:var(--bg);color:var(--txt);padding:env(safe-area-inset-top) 0 calc(68px + env(safe-area-inset-bottom))}
header{position:sticky;top:0;z-index:10;background:var(--card);border-bottom:1px solid var(--line);padding:10px 14px}
.st-top{display:flex;justify-content:space-between;align-items:center;font-size:12px;color:var(--mut);gap:8px}
.st-book{font-size:15px;font-weight:600;margin-top:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
main{padding:12px 14px;max-width:640px;margin:0 auto}
.panel{display:none}.panel.active{display:block}
input[type=search]{width:100%;padding:11px 14px;border-radius:12px;border:1px solid var(--line);background:var(--card);color:var(--txt);font-size:16px;outline:none}
.chips{display:flex;gap:7px;overflow-x:auto;padding:10px 0;scrollbar-width:none}
.chips::-webkit-scrollbar{display:none}
.chip{flex:0 0 auto;padding:6px 12px;border-radius:99px;border:1px solid var(--line);background:var(--card);color:var(--mut);font-size:13px;font-weight:500;cursor:pointer}
.chip.on{background:var(--acc);border-color:var(--acc);color:#fff}
.list{display:flex;flex-direction:column;gap:8px;margin-top:4px}
.book{display:flex;align-items:center;gap:10px;padding:12px;border-radius:12px;background:var(--card);border:1px solid var(--line)}
.book-main{flex:1;min-width:0;cursor:pointer}
.book-t{font-size:15px;font-weight:600;line-height:1.3;word-break:break-word}
.book-m{font-size:12px;color:var(--mut);margin-top:3px}
.fav-btn{border:none;background:none;font-size:21px;color:var(--mut);padding:4px 6px;cursor:pointer}
.fav-btn.on{color:#f59e0b}
.grid{display:grid;gap:10px;margin-bottom:14px}
.g2{grid-template-columns:1fr 1fr}.g3{grid-template-columns:1fr 1fr 1fr}.g4{grid-template-columns:repeat(4,1fr)}
button.btn{padding:14px 10px;border-radius:14px;border:1px solid var(--line);background:var(--card);color:var(--txt);font-size:15px;font-weight:600;cursor:pointer;active:scale(.98)}
button.btn:active{opacity:.7}
button.big{padding:28px 12px;font-size:20px;border-radius:18px}
button.pri{background:var(--acc);border-color:var(--acc);color:#fff}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:14px;margin-bottom:14px}
.card h3{margin:0 0 10px;font-size:14px;color:var(--mut);text-transform:uppercase;letter-spacing:.04em}
.row{display:flex;align-items:center;gap:12px;margin:10px 0}
.row label{width:72px;font-size:14px;color:var(--mut)}
.row input[type=range]{flex:1}
.row span{width:38px;text-align:right;font-size:13px;font-variant-numeric:tabular-nums}
.toc-item{padding:10px 8px;border-bottom:1px solid var(--line);font-size:14px;display:flex;justify-content:space-between;gap:8px;cursor:pointer}
.toc-item:last-child{border-bottom:none}
nav{position:fixed;bottom:0;left:0;right:0;background:var(--card);border-top:1px solid var(--line);display:grid;grid-template-columns:repeat(3,1fr);padding-bottom:env(safe-area-inset-bottom);z-index:20}
nav button{border:none;background:none;color:var(--mut);padding:10px 4px;font-size:12px;font-weight:600;display:flex;flex-direction:column;align-items:center;gap:3px;cursor:pointer}
nav button.on{color:var(--acc)}
nav button b{font-size:18px;font-weight:400}
.toast{position:fixed;bottom:calc(76px + env(safe-area-inset-bottom));left:50%;transform:translateX(-50%);background:#111827;color:#fff;padding:8px 16px;border-radius:99px;font-size:13px;opacity:0;transition:opacity .2s;pointer-events:none;z-index:30}
.toast.show{opacity:.95}
</style>
</head>
<body>
<header>
  <div class="st-top"><span id="st-meta">Connexion…</span><span id="st-bat"></span></div>
  <div class="st-book" id="st-book">Likebook K78W</div>
</header>
<main>
  <section id="p-lib" class="panel active">
    <input id="q" type="search" placeholder="Rechercher un livre, auteur, dossier…" autocomplete="off">
    <div class="chips" id="chips"></div>
    <div class="list" id="books"></div>
  </section>

  <section id="p-rem" class="panel">
    <div class="grid g2">
      <button class="btn big" onclick="act('page',{d:-1})">◀ Préc.</button>
      <button class="btn big pri" onclick="act('page',{d:1})">Suiv. ▶</button>
    </div>
    <div class="grid g4">
      <button class="btn" onclick="act('chap',{d:-1})">⏮ Chap.</button>
      <button class="btn" onclick="act('chap',{d:1})">Chap. ⏭</button>
      <button class="btn" onclick="askPage()">Aller p.…</button>
      <button class="btn" onclick="act('filemanager')">📚 Fermer</button>
    </div>
    <div class="card">
      <h3>Sommaire du livre ouvert</h3>
      <div id="toc">Aucun livre ouvert.</div>
    </div>
  </section>

  <section id="p-set" class="panel">
    <div class="card">
      <h3>Éclairage K78W</h3>
      <div class="row">
        <label>Intensité</label>
        <input id="fl-i" type="range" min="0" max="100" value="0" onchange="setLight()">
        <span id="fl-iv">0%</span>
      </div>
      <div class="row">
        <label>Chaleur</label>
        <input id="fl-w" type="range" min="0" max="100" value="30" onchange="setLight()">
        <span id="fl-wv">30%</span>
      </div>
      <div class="grid g2" style="margin-top:8px;margin-bottom:0">
        <button class="btn" onclick="act('light_toggle')">💡 Basculer ON/OFF</button>
        <button class="btn" onclick="act('night')">🌙 Mode Nuit</button>
      </div>
    </div>
    <div class="card">
      <h3>Écran E-Ink & Orientation</h3>
      <div class="grid g2">
        <button class="btn" onclick="act('eink',{m:'auto'})">Auto (GC16+85Hz)</button>
        <button class="btn" onclick="act('eink',{m:'waterfall'})">Waterfall 85 Hz</button>
        <button class="btn" onclick="act('eink',{m:'hq'})">Qualité GC16</button>
        <button class="btn" onclick="act('flash')">✨ Flash complet</button>
        <button class="btn" onclick="act('rot_swap')">Portrait ↔ Paysage</button>
        <button class="btn" onclick="act('rot_90')">Pivoter +90°</button>
      </div>
    </div>
    <div class="card">
      <h3>Apps K78W & Système</h3>
      <div id="apps" class="grid g2"></div>
      <div class="grid g2" style="margin-top:10px;margin-bottom:0">
        <button class="btn" onclick="loadBooks(true)">↻ Re-scanner livres</button>
        <button class="btn" onclick="if(confirm('Mettre la K78W en veille ?'))act('suspend')">💤 Veille</button>
      </div>
    </div>
  </section>
</main>
<nav>
  <button id="t-lib" class="on" onclick="tab('lib')"><b>📚</b>Bibliothèque</button>
  <button id="t-rem" onclick="tab('rem')"><b>🎮</b>Télécommande</button>
  <button id="t-set" onclick="tab('set')"><b>☀</b>Réglages</button>
</nav>
<div class="toast" id="toast"></div>
<script>
let BOOKS=[], APPS=[], CAT='recents', CUR='';
const norm=s=>(s||'').toLowerCase().normalize('NFD').replace(/[\u0300-\u036f]/g,'');
function toast(m){const e=document.getElementById('toast');e.textContent=m;e.classList.add('show');clearTimeout(window._tt);window._tt=setTimeout(()=>e.classList.remove('show'),1600);}
function tab(id){
  ['lib','rem','set'].forEach(k=>{
    document.getElementById('p-'+k).classList.toggle('active',k===id);
    document.getElementById('t-'+k).classList.toggle('on',k===id);
  });
  if(id==='rem')loadState(true);
}
async function api(p){const r=await fetch(p);return r.json();}
async function act(cmd,params={}){
  const q=new URLSearchParams({cmd,...params});
  try{
    const d=await api('/api/act?'+q);
    if(d.msg)toast(d.msg);
    setTimeout(()=>loadState(cmd==='open'||cmd==='chap'||cmd==='goto'),180);
  }catch(e){toast('Erreur réseau');}
}
function setLight(){
  const i=document.getElementById('fl-i').value, w=document.getElementById('fl-w').value;
  document.getElementById('fl-iv').textContent=i+'%';
  document.getElementById('fl-wv').textContent=w+'%';
  act('light',{i,w});
}
function askPage(){
  const p=prompt('Aller à la page :');
  if(p&&/^\d+$/.test(p.trim()))act('goto',{p:p.trim()});
}
async function loadState(withToc){
  try{
    const s=await api('/api/state'+(withToc?'?toc=1':''));
    CUR=s.file||'';
    document.getElementById('st-book').textContent=s.title||'Bibliothèque KOReader';
    document.getElementById('st-meta').textContent=s.page?(s.mode+' · p. '+s.page+'/'+s.pages+' ('+s.pct+'%)'):('Mode '+s.mode);
    document.getElementById('st-bat').textContent='🔋 '+s.bat+'%';
    document.getElementById('fl-i').value=s.fl_i;document.getElementById('fl-iv').textContent=s.fl_i+'%';
    document.getElementById('fl-w').value=s.fl_w;document.getElementById('fl-wv').textContent=s.fl_w+'%';
    if(s.apps&&!APPS.length){
      APPS=s.apps;
      const box=document.getElementById('apps');box.innerHTML='';
      APPS.forEach(a=>{
        const b=document.createElement('button');b.className='btn';b.textContent=a.title;
        b.onclick=()=>act('app',{name:a.name});box.appendChild(b);
      });
    }
    if(withToc){
      const tb=document.getElementById('toc');
      if(!s.toc||!s.toc.length){tb.textContent=s.file?'Pas de sommaire.':'Aucun livre ouvert.';}
      else{
        tb.innerHTML='';
        s.toc.forEach(t=>{
          const d=document.createElement('div');d.className='toc-item';
          d.style.paddingLeft=(8+(t.depth||0)*12)+'px';
          d.innerHTML='<span></span><small style="color:var(--mut)">p. '+t.page+'</small>';
          d.firstChild.textContent=t.title;
          d.onclick=()=>act('goto',{p:t.page});
          tb.appendChild(d);
        });
      }
    }
  }catch(e){}
}
async function loadBooks(force){
  const d=await api('/api/books'+(force?'?refresh=1':''));
  BOOKS=d.books||[];
  if(!BOOKS.some(b=>b.recent)&&CAT==='recents')CAT='all';
  renderChips();renderBooks();
}
function renderChips(){
  const cats=[['recents','En cours'],['fav','★ Favoris'],['all','Tous ('+BOOKS.length+')']];
  const seen=new Set();
  BOOKS.forEach(b=>{if(b.cat&&!seen.has(b.cat)){seen.add(b.cat);cats.push(['c:'+b.cat,b.cat]);}});
  const box=document.getElementById('chips');box.innerHTML='';
  cats.forEach(([id,lab])=>{
    const c=document.createElement('button');c.className='chip'+(CAT===id?' on':'');
    c.textContent=lab;c.onclick=()=>{CAT=id;renderChips();renderBooks();};
    box.appendChild(c);
  });
}
function renderBooks(){
  const q=norm(document.getElementById('q').value.trim());
  let list=BOOKS.filter(b=>{
    if(q)return norm(b.name+' '+b.cat).includes(q);
    if(CAT==='recents')return b.recent>0;
    if(CAT==='fav')return b.fav;
    if(CAT.startsWith('c:'))return b.cat===CAT.slice(2);
    return true;
  });
  if(CAT==='recents'&&!q)list.sort((a,b)=>b.recent-a.recent);
  const box=document.getElementById('books');box.innerHTML='';
  const shown=list.slice(0,150);
  if(!shown.length){box.innerHTML='<div style="color:var(--mut);padding:16px;text-align:center">Aucun livre trouvé.</div>';return;}
  shown.forEach(b=>{
    const row=document.createElement('div');row.className='book';
    const main=document.createElement('div');main.className='book-main';
    const t=document.createElement('div');t.className='book-t';t.textContent=b.title;
    const m=document.createElement('div');m.className='book-m';
    m.textContent=[b.cat||'Racine',b.ext.toUpperCase(),b.pct!=null?(b.pct+'% lu'):null].filter(Boolean).join(' · ');
    main.appendChild(t);main.appendChild(m);
    main.onclick=()=>{toast('Ouverture…');act('open',{path:b.path});setTimeout(()=>tab('rem'),350);};
    const fb=document.createElement('button');fb.className='fav-btn'+(b.fav?' on':'');fb.textContent=b.fav?'★':'☆';
    fb.onclick=async(ev)=>{ev.stopPropagation();await act('fav',{path:b.path});b.fav=!b.fav;renderBooks();};
    row.appendChild(main);row.appendChild(fb);box.appendChild(row);
  });
}
document.getElementById('q').addEventListener('input',renderBooks);
loadState(false);loadBooks(false);
setInterval(()=>{if(!document.hidden)loadState(false);},5000);
</script>
</body>
</html>]=]

local M = {
    server = nil,
    zmq = nil,
    plugin = nil,
    cache_books = nil,
    cache_time = 0,
}

local function urlDecode(s)
    return (s or ""):gsub("+", " "):gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
end

local function parseQuery(qs)
    local out = {}
    for pair in (qs or ""):gmatch("[^&]+") do
        local k, v = pair:match("^([^=]+)=?(.*)$")
        if k then out[urlDecode(k)] = urlDecode(v) end
    end
    return out
end

local function cleanTitle(filename)
    local t = filename:gsub("%.[^%.]+$", "")
    t = t:gsub("%s*%(z%-library[^%)]*%)", ""):gsub("_", " ")
    return t
end

local function categoryOf(path)
    local rel = path:gsub("^" .. BOOKS_ROOT .. "/?", "")
    local first, second = rel:match("^([^/]+)/([^/]+)/")
    if first == "microSD" and second then return second end
    local top = rel:match("^([^/]+)/")
    return top or "Racine"
end

local function scanDir(dir, out, seen_real, depth)
    if depth > 5 then return end
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return end
    for entry in iter, state do
        if entry:sub(1, 1) ~= "." and not entry:match("%.sdr$") then
            local full = dir .. "/" .. entry
            local mode = lfs.attributes(full, "mode")
            if mode == "directory" then
                local key = ffiUtil.realpath(full) or full
                if not seen_real[key] then
                    seen_real[key] = true
                    scanDir(full, out, seen_real, depth + 1)
                end
            elseif mode == "file" then
                local fkey = ffiUtil.realpath(full) or full
                if not seen_real[fkey] then
                    seen_real[fkey] = true
                    local ext = entry:lower():match("%.([a-z0-9]+)$")
                    if ext and VALID_EXT[ext] then
                        table.insert(out, {
                            path = full,
                            name = entry,
                            title = cleanTitle(entry),
                            ext = ext,
                            cat = categoryOf(full),
                        })
                    end
                end
            end
        end
    end
end

function M.listBooks(force)
    local now = os.time()
    if not force and M.cache_books and (now - M.cache_time) < 20 then
        return M.cache_books
    end
    pcall(function() ReadCollection:_read() end)
    local fav_name = ReadCollection.default_collection_name
    local recent_map = {}
    local pct_map = {}
    for idx, item in ipairs(ReadHistory.hist or {}) do
        if item.file and idx <= 40 then
            recent_map[item.file] = item.time or (1000 - idx)
            pcall(function()
                if DocSettings:hasSidecarFile(item.file) then
                    local ds = DocSettings:open(item.file)
                    local pf = ds and ds:readSetting("percent_finished")
                    if pf then pct_map[item.file] = math.floor(pf * 100 + 0.5) end
                end
            end)
        end
    end

    local raw = {}
    scanDir(BOOKS_ROOT, raw, {}, 0)
    for _, b in ipairs(raw) do
        b.recent = recent_map[b.path] or 0
        b.pct = pct_map[b.path]
        b.fav = ReadCollection:isFileInCollection(b.path, fav_name) and true or false
    end
    table.sort(raw, function(a, b) return a.title:lower() < b.title:lower() end)
    M.cache_books = raw
    M.cache_time = now
    return raw
end

function M.buildState(include_toc)
    local p = M.plugin
    local ui = p and p.ui
    local powerd = Device:getPowerDevice()
    local st = {
        bat = powerd and powerd:getCapacity() or 0,
        fl_i = powerd and powerd:frontlightIntensity() or 0,
        fl_w = powerd and powerd:frontlightWarmth() or 30,
        fl_on = powerd and powerd:isFrontlightOn() or false,
        mode = Screen.getK78Mode and Screen:getK78Mode() or "auto",
        apps = p and p.listCustomAppsForRemote and p:listCustomAppsForRemote() or {},
    }
    if ui and ui.document and ui.document.file then
        st.file = ui.document.file
        st.title = (ui.doc_props and ui.doc_props.display_title)
            or st.file:match("([^/]+)$") or st.file
        local pages = ui.document:getPageCount() or 1
        local page = (ui.view and ui.view.state and ui.view.state.page)
            or (ui.paging and ui.paging.current_page)
            or (ui.rolling and ui.rolling.current_page) or 1
        st.page = page
        st.pages = pages
        st.pct = math.floor((page / math.max(1, pages)) * 100 + 0.5)
        if include_toc and ui.toc then
            pcall(function() ui.toc:fillToc() end)
            local toc_out = {}
            for i, item in ipairs(ui.toc.toc or {}) do
                if i > 200 then break end
                table.insert(toc_out, {
                    title = item.title or ("Chapitre " .. i),
                    page = item.page or 1,
                    depth = item.depth or 0,
                })
            end
            st.toc = toc_out
        end
    end
    return st
end

function M.handleAction(q)
    local p = M.plugin
    local ui = p and p.ui
    local cmd = q.cmd
    local powerd = Device:getPowerDevice()

    if cmd == "open" and q.path then
        if not q.path:find("^/data/books/") and not q.path:find("^/mnt/sd/") then
            return { ok = false, msg = "Chemin refusé" }
        end
        if lfs.attributes(q.path, "mode") ~= "file" then
            return { ok = false, msg = "Fichier introuvable" }
        end
        UIManager:nextTick(function()
            require("apps/reader/readerui"):showReader(q.path)
        end)
        return { ok = true, msg = "Ouverture sur la K78W…" }

    elseif cmd == "filemanager" then
        UIManager:nextTick(function()
            if ui and ui.onClose then ui:onClose() end
            local fm = require("apps/filemanager/filemanager")
            if fm.instance then
                fm:reinit(BOOKS_ROOT)
            else
                fm:showFiles(BOOKS_ROOT)
            end
        end)
        return { ok = true, msg = "Retour bibliothèque" }

    elseif cmd == "page" then
        local d = tonumber(q.d) or 1
        UIManager:broadcastEvent(Event:new("GotoViewRel", d))
        return { ok = true }

    elseif cmd == "chap" then
        local d = tonumber(q.d) or 1
        UIManager:broadcastEvent(Event:new(d > 0 and "GotoNextChapter" or "GotoPrevChapter"))
        return { ok = true }

    elseif cmd == "goto" then
        local pg = tonumber(q.p)
        if pg and pg >= 1 then
            UIManager:broadcastEvent(Event:new("GotoPage", pg))
        end
        return { ok = true, msg = pg and ("Page " .. pg) or nil }

    elseif cmd == "fav" and q.path then
        local fav = ReadCollection.default_collection_name
        local is_fav = ReadCollection:isFileInCollection(q.path, fav)
        if is_fav then
            ReadCollection:removeItem(q.path, fav)
        else
            ReadCollection:addItem(q.path, fav)
        end
        ReadCollection:write({ [fav] = true })
        M.cache_time = 0
        return { ok = true, msg = is_fav and "Retiré des favoris" or "★ Ajouté aux favoris" }

    elseif cmd == "light" then
        local inten = tonumber(q.i)
        local warm = tonumber(q.w)
        if powerd then
            if warm then powerd:setWarmth(warm) end
            if inten then powerd:setIntensity(inten) end
        end
        return { ok = true }

    elseif cmd == "light_toggle" then
        if powerd then powerd:toggleFrontlight() end
        return { ok = true, msg = "Éclairage basculé" }

    elseif cmd == "night" then
        UIManager:broadcastEvent(Event:new("ToggleNightMode"))
        return { ok = true, msg = "Mode nuit basculé" }

    elseif cmd == "eink" and q.m then
        if Screen.setK78Mode then Screen:setK78Mode(q.m) end
        UIManager:setDirty("all", "full")
        return { ok = true, msg = "Mode E-Ink : " .. q.m }

    elseif cmd == "flash" then
        UIManager:nextTick(function()
            if Screen.cleanFlash then Screen:cleanFlash() else UIManager:setDirty("all", "full") end
        end)
        return { ok = true, msg = "Flash GC16" }

    elseif cmd == "rot_swap" then
        UIManager:broadcastEvent(Event:new("SwapRotation"))
        return { ok = true }

    elseif cmd == "rot_90" then
        UIManager:broadcastEvent(Event:new("IterateRotation"))
        return { ok = true }

    elseif cmd == "app" and q.name and p and p.launchRemoteApp then
        UIManager:nextTick(function() p:launchRemoteApp(q.name) end)
        return { ok = true, msg = "Lancement " .. q.name }

    elseif cmd == "suspend" then
        UIManager:nextTick(function() UIManager:suspend() end)
        return { ok = true, msg = "Mise en veille…" }
    end

    return { ok = false, msg = "Action inconnue" }
end

local function sendHttp(client, status, ctype, body)
    local hdr = string.format(
        "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        status, ctype, #body
    )
    client:send(hdr .. body)
    client:close()
end

local function processClient(client)
    client:settimeout(0.15)
    local req_line = client:receive("*l")
    if not req_line then client:close(); return end
    while true do
        local h = client:receive("*l")
        if not h or h == "" then break end
    end
    local path_qs = req_line:match("^%u+%s+([^%s]+)") or "/"
    local path, qs = path_qs:match("^([^%?]+)%??(.*)$")
    local q = parseQuery(qs)

    if path == "/" or path == "/index.html" then
        sendHttp(client, "200 OK", "text/html; charset=utf-8", HTML_PAGE)
    elseif path == "/api/state" then
        local ok, res = pcall(M.buildState, q.toc == "1")
        sendHttp(client, "200 OK", "application/json; charset=utf-8",
            json.encode(ok and res or { error = tostring(res) }))
    elseif path == "/api/books" then
        local ok, books = pcall(M.listBooks, q.refresh == "1")
        sendHttp(client, "200 OK", "application/json; charset=utf-8",
            json.encode(ok and { books = books } or { books = {}, error = tostring(books) }))
    elseif path == "/api/act" then
        local ok, res = pcall(M.handleAction, q)
        sendHttp(client, "200 OK", "application/json; charset=utf-8",
            json.encode(ok and res or { ok = false, msg = tostring(res) }))
    else
        sendHttp(client, "404 Not Found", "text/plain; charset=utf-8", "Not found")
    end
end

function M.isEnabled()
    local v = G_reader_settings:readSetting("k78_ios_remote")
    return v == nil or v == true
end

function M.setEnabled(en)
    G_reader_settings:saveSetting("k78_ios_remote", en and true or false)
    if en then M.start() else M.stop() end
end

function M.isRunning()
    return M.server ~= nil
end

function M.port()
    return PORT
end

function M.start()
    if M.server then return true end
    local srv, err = socket.bind("*", PORT)
    if not srv then
        logger.warn("K78Remote: bind failed on port", PORT, err)
        return false, err
    end
    srv:settimeout(0)
    M.server = srv
    M.zmq = {
        stop = function() M.stop() end,
        waitEvent = function()
            if not M.server then return nil end
            local client = M.server:accept()
            if client then
                pcall(processClient, client)
            end
            return nil
        end,
    }
    UIManager:insertZMQ(M.zmq)
    logger.info("K78Remote: listening on port", PORT)
    return true
end

function M.stop()
    if M.zmq then
        UIManager:removeZMQ(M.zmq)
        M.zmq = nil
    end
    if M.server then
        pcall(function() M.server:close() end)
        M.server = nil
    end
end

function M.attach(plugin)
    M.plugin = plugin
    if M.isEnabled() and not M.isRunning() then
        M.start()
    end
end

function M.detach(plugin)
    if M.plugin == plugin then
        M.plugin = nil
    end
end

return M
