-- spotifyCar.lua - plays what the Spotify Car bridge sends and controls Spotify.
--
-- The bridge is a small program on your PC (spotify_bridge.py). It records the
-- output device Spotify plays to and serves it as live MP3 on 127.0.0.1:8499.
-- BeamNG's Lua is only allowed to talk to loopback, which is why this goes
-- through a local program at all.
--
--   bridge --TCP 127.0.0.1--> Lua --base64--> queueJS --> MediaSource --> <audio>
--
-- Nothing is written to disk and nothing leaves the PC.

local M = {}

local HOST = "127.0.0.1"
local AUDIO_PORT = 8499
local CTRL_PORT = 8498
-- connect() blocks the game thread for as long as this timeout when nothing is
-- listening, so it is kept tiny and failed attempts are spaced out.
local CONNECT_TIMEOUT = 0.02
local RETRY_EVERY = 3
local RETRY_SLOW = 10
local READ_SIZE = 8192
local READS_PER_FRAME = 6

local wanted = false      -- sound is switched on
local audio, ctrl = nil, nil
local sinceTry = math.huge
local ctrlBuf = ""
local state = {online = false, streaming = false, title = nil, playing = false}
local volume = 0.8
local radio = "stock"
local speaker = "coax65_dd"
local function validId(id) return type(id) == "string" and #id < 40 and id:match("^[%w_]+$") ~= nil end
local SAVE = "/settings/spotifyCar.json"
local bridgeSent = false
local camTimer = 0
local lastO, lastG, lastP, lastSv, lastDd = -1, -1, 99, -1, -1
local winLevel = 0
local roomOn = true
local bassLevel, lastKick = 2, 0
local carOn, pausedByUs, autoPause, engTimer = nil, false, true, 0
local lastDims = nil
local lastCtrlAt = 0   -- last time the bridge said anything; it talks every second

-- The page side: one hidden <audio> element fed by a MediaSource. Sent once and
-- again if the page lost it (UI reload).
local BRIDGE_JS = [==[
(function(){
if(window._spc&&window._spc.ok)return;
var S=window._spc={ok:true,q:[],vol:0.8};
var a=new Audio();a.autoplay=true;a.volume=S.vol;S.a=a;
function err(e){if(window.bngApi)bngApi.engineLua("extensions.spotifyCar.onJsError('"+String(e&&e.name||e).replace(/[^A-Za-z0-9 _.-]/g,'')+"')");}
function trim(){try{var b=S.a.buffered;if(b.length&&S.a.currentTime-b.start(0)>8&&!S.sb.updating)S.sb.remove(b.start(0),S.a.currentTime-4);}catch(e){}}
function pump(){
 if(!S.sb||S.sb.updating||!S.q.length)return;
 try{S.sb.appendBuffer(S.q.shift());}
 catch(e){if(e.name==='QuotaExceededError'){trim();}else{err(e);}return;}
}
S.P={
 stock:{hp:65,lf:110,lg:5,mf:2800,mg:2.5,mq:0.9,lp:10000,cr:3,mono:0,dr:0,ns:0},
 premium:{hp:32,lf:90,lg:3,mf:3500,mg:1,mq:0.7,lp:17000,cr:2,mono:0,dr:0,ns:0},
 budget:{hp:150,lf:220,lg:2,mf:1800,mg:4,mq:1.2,lp:6500,cr:4,mono:1,dr:0.1,ns:0},
 bass:{hp:38,lf:70,lg:12,mf:2500,mg:-2,mq:0.8,lp:7500,cr:5,mono:0,dr:0.05,ns:0},
 tape:{hp:100,lf:150,lg:3,mf:3000,mg:2,mq:1,lp:5500,cr:3,mono:0,dr:0.15,ns:0.004},
 am:{hp:320,lf:300,lg:0,mf:1500,mg:5,mq:1.5,lp:3500,cr:5,mono:1,dr:0.3,ns:0.012}
};
S.cur='stock';S.curSp='coax65_dd';S.o=0;S.gn=1;S.mat=0;S.dim=[1.5,1.15,2.4];
S.SPD={hp:70,lp:13000,pf:3000,pg:1,pq:0.8,gain:1,lay:0,mat:0};
S.Z=[-0.6,0.1,1,0];
S.LAY={
 0:[[-0.55,-0.1,-0.8,0.45],[0.55,-0.1,-0.8,0.45],[-0.75,-0.35,-0.1,0.3],[0.75,-0.35,-0.1,0.3],S.Z,S.Z],
 2:[S.Z,S.Z,[-0.75,-0.35,-0.1,0.55],[0.75,-0.35,-0.1,0.55],S.Z,S.Z],
 3:[S.Z,S.Z,S.Z,S.Z,[-0.6,0.1,1,0.55],[0.6,0.1,1,0.55]],
 4:[[-0.55,-0.1,-0.8,0.35],[0.55,-0.1,-0.8,0.35],[-0.75,-0.35,-0.1,0.25],[0.75,-0.35,-0.1,0.25],[-0.6,0.1,1,0.3],[0.6,0.1,1,0.3]],
 6:[[-0.3,0.2,0.15,0.5],[0.3,0.2,0.15,0.5],S.Z,S.Z,S.Z,S.Z]
};
S.MAT={
 0:{left:'glass-thin',right:'glass-thin',front:'glass-thin',back:'glass-thin',down:'curtain-heavy',up:'acoustic-ceiling-tiles'},
 1:{left:'glass-thin',right:'glass-thin',front:'glass-thin',back:'curtain-heavy',down:'curtain-heavy',up:'curtain-heavy'},
 2:{left:'metal',right:'metal',front:'glass-thin',back:'metal',down:'linoleum-on-concrete',up:'metal'},
 3:{left:'fiber-glass-insulation',right:'fiber-glass-insulation',front:'glass-thin',back:'fiber-glass-insulation',down:'curtain-heavy',up:'curtain-heavy'}
};
S.fx=function(){
 // The game page may not start an AudioContext until the user has clicked
 // something. Until it is running the plain <audio> element plays the music
 // directly (flat, no cabin); the full chain is built the moment it can run.
 if(S.built)return;
 var C=window.AudioContext||window.webkitAudioContext;
 if(!C)return;
 try{if(!S.ctx)S.ctx=new C();}catch(e){err(e);return;}
 if(S.ctx.state==='running'){S.build();return;}
 try{S.ctx.resume();}catch(e){}
 S.arm();
};
S.arm=function(){
 if(S.armed)return;S.armed=true;
 var check=function(){
  if(S.built){clearInterval(S.tm);return;}
  try{if(S.ctx.state!=='running')S.ctx.resume();}catch(e){}
  if(S.ctx.state==='running'){clearInterval(S.tm);S.build();}
 };
 S.tm=setInterval(check,1500);
 var g=function(){setTimeout(check,50);};
 document.addEventListener('pointerdown',g,true);
 document.addEventListener('keydown',g,true);
};
S.bassOn=false;
S.bass=function(){
 if(!S.bassOn||!S.an||!window.bngApi)return;
 S.an.getFloatTimeDomainData(S.bb);
 var s=0,n=S.bb.length;for(var i=0;i<n;i++)s+=S.bb[i]*S.bb[i];
 var r=Math.sqrt(s/n),t=Date.now(),beat=0;
 if(r>0.05&&r>S.bavg*1.35&&t-S.bl>140){beat=Math.min(1,(r-S.bavg)*5);S.bl=t;}
 S.bavg=S.bavg*0.92+r*0.08;
 var lv=Math.min(1,r*2.5);
 if(lv>0.05||beat>0)bngApi.engineLua("extensions.spotifyCar.onBass("+lv.toFixed(2)+","+beat.toFixed(2)+")");
};
S.build=function(){
 if(S.built)return;
 try{
  var c=S.ctx;
  var src=c.createMediaElementSource(S.a);
  var hp=c.createBiquadFilter();hp.type='highpass';hp.Q.value=0.8;
  var ls=c.createBiquadFilter();ls.type='lowshelf';
  var md=c.createBiquadFilter();md.type='peaking';
  var lp=c.createBiquadFilter();lp.type='lowpass';lp.Q.value=0.7;
  var ws=c.createWaveShaper();
  var cm=c.createDynamicsCompressor();cm.threshold.value=-20;
  var sh=c.createBiquadFilter();sh.type='highpass';sh.Q.value=0.7;
  var sl=c.createBiquadFilter();sl.type='lowpass';sl.Q.value=0.7;
  var sq=c.createBiquadFilter();sq.type='peaking';
  var sr=c.createBiquadFilter();sr.type='peaking';
  var ws2=c.createWaveShaper();
  var dly=c.createDelay(0.6);
  var hs=c.createBiquadFilter();hs.type='highshelf';hs.frequency.value=4000;
  var mo=c.createGain();mo.channelCountMode='explicit';mo.channelInterpretation='speakers';mo.channelCount=2;
  var pan=c.createStereoPanner();
  var g=c.createGain();
  src.connect(hp);hp.connect(ls);ls.connect(md);md.connect(lp);lp.connect(ws);ws.connect(cm);cm.connect(sh);sh.connect(sl);sl.connect(sq);sq.connect(sr);sr.connect(ws2);ws2.connect(mo);
  var nb=c.createBuffer(1,c.sampleRate*2,c.sampleRate),d=nb.getChannelData(0);
  for(var i=0;i<d.length;i++)d[i]=Math.random()*2-1;
  var ns=c.createBufferSource();ns.buffer=nb;ns.loop=true;
  var ng=c.createGain();ng.gain.value=0;ns.connect(ng);ng.connect(mo);ns.start();
  S.sim=false;
  if(window.ResonanceAudio){
   try{
    var sc=new ResonanceAudio(c,{ambisonicOrder:1});
    var sp=c.createChannelSplitter(2);mo.connect(sp);S.sp=sp;
    S.spk=[];
    for(var k=0;k<6;k++){
     var so=sc.createSource({position:[0,0,0],gain:0,rolloff:'none'});
     sp.connect(so.input,k%2,0);S.spk.push(so);
    }
    sc.output.connect(pan);S.sc=sc;S.sim=true;
    S.room(1.5,1.15,2.4);
   }catch(e){err(e);S.sim=false;}
  }
  if(!S.sim){mo.connect(pan);}
  var lim=c.createDynamicsCompressor();lim.threshold.value=-11;lim.knee.value=0;lim.ratio.value=20;lim.attack.value=0.003;lim.release.value=0.15;
  pan.connect(dly);dly.connect(hs);hs.connect(g);g.connect(lim);lim.connect(c.destination);
  S.lim=lim;S.sr=sr;S.ws2=ws2;S.dly=dly;S.hs=hs;S.sh=sh;S.sl=sl;S.sq=sq;S.hp=hp;S.ls=ls;S.md=md;S.lp=lp;S.ws=ws;S.cm=cm;S.mo=mo;S.g=g;S.ng=ng;S.pan=pan;
  try{
   var bl=c.createBiquadFilter();bl.type='lowpass';bl.frequency.value=120;
   var an=c.createAnalyser();an.fftSize=1024;src.connect(bl);bl.connect(an);
   S.an=an;S.bb=new Float32Array(an.fftSize);S.bavg=0;S.bl=0;
   if(!S.btm)S.btm=setInterval(S.bass,50);
  }catch(e){err(e);}
  S.built=true;
  if(!S.roomOn)S.useRoom(false);
  S.speaker(S.curSp);S.radio(S.cur);
 }catch(e){err(e);}
};
S.wl=0;S.layId=0;S.layGain=1;S.roomOn=true;
S.useRoom=function(on){
 S.roomOn=!!on;
 if(!S.built||!S.sc||!S.mo||!S.pan||!S.sp)return;
 try{
  if(S.roomOn){try{S.mo.disconnect(S.pan);}catch(e){}try{S.mo.connect(S.sp);}catch(e){}}
  else{try{S.mo.disconnect(S.sp);}catch(e){}try{S.mo.connect(S.pan);}catch(e){}}
 }catch(e){err(e);}
};
S.mats=function(){
 var m=S.MAT[S.mat]||S.MAT[0],o={};for(var k in m)o[k]=m[k];
 if(S.wl>=1)o.left='transparent';
 if(S.wl>=2)o.right='transparent';
 return o;
};
S.place=function(){
 if(!S.sc||!S.spk)return;
 var L=S.LAY[S.layId]||S.LAY[0],f=[S.dim[0]/1.5,S.dim[1]/1.15,S.dim[2]/2.4];
 for(var k=0;k<6;k++){var e=L[k];S.spk[k].setPosition(e[0]*f[0],e[1]*f[1],e[2]*f[2]);S.spk[k].setGain(e[3]*S.layGain);}
};
S.room=function(w,h,d){
 S.dim=[w,h,d];
 if(!S.sc)return;
 try{S.sc.setRoomProperties({width:w,height:h,depth:d},S.mats());S.place();}catch(e){err(e);}
};
S.win=function(l){
 S.wl=l;
 if(S.sc){try{S.sc.setRoomProperties({width:S.dim[0],height:S.dim[1],depth:S.dim[2]},S.mats());}catch(e){err(e);}}
 S.cabApply();
};
S.curve=function(dr){
 var n=1024,cv=new Float32Array(n),k=dr*60;
 for(var i=0;i<n;i++){var x=i*2/(n-1)-1;cv[i]=k?((1+k)*x)/(1+k*Math.abs(x)):x;}
 return cv;
};
S.speaker=function(id){
 var D=window._spcData;var p=(D&&D.smap&&D.smap[id])||S.SPD;S.curSp=id;
 if(!S.ctx||!S.sh)return;
 S.sh.frequency.value=p.hp;S.sl.frequency.value=p.lp;
 S.sq.frequency.value=p.pf;S.sq.gain.value=p.pg;S.sq.Q.value=p.pq;
 S.sr.frequency.value=Math.max(40,p.hp*1.15);S.sr.Q.value=4;S.sr.gain.value=p.rs||0;
 S.ws2.curve=S.curve(p.bk||0);
 S.layId=p.lay;S.layGain=p.gain;S.mat=p.mat||0;
 S.room(S.dim[0],S.dim[1],S.dim[2]);
};
S.radio=function(id){
 var D=window._spcData;var p=(D&&D.rmap&&D.rmap[id])||S.P[id];if(!p)return;S.cur=id;
 if(!S.ctx||!S.hp)return;
 var t=S.ctx.currentTime;
 S.hp.frequency.value=p.hp;S.ls.frequency.value=p.lf;
 S.md.frequency.value=p.mf;S.md.Q.value=p.mq;S.md.gain.value=p.mg;
 S.cm.ratio.value=p.cr;
 S.mo.channelCount=p.mono?1:2;
 var n=1024,cv=new Float32Array(n),k=p.dr*60;
 for(var i=0;i<n;i++){var x=i*2/(n-1)-1;cv[i]=k?((1+k)*x)/(1+k*Math.abs(x)):x;}
 S.ws.curve=cv;
 S.ng.gain.setTargetAtTime(p.ns,t,0.1);
 S.cabApply();
};
S.o=0;S.gn=1;S.pn=0;S.dd=0;S.sv=0;
S.cab=function(o,gn,pn,dd,sv){
 S.o=o;S.gn=gn;S.pn=pn;S.dd=dd;S.sv=sv;S.cabApply();
};
S.cabApply=function(){
 if(!S.ctx||!S.lp)return;
 var D=window._spcData;var p=(D&&D.rmap&&D.rmap[S.cur])||S.P[S.cur]||S.P.stock,t=S.ctx.currentTime;
 var lv=S.wl,oe=S.o*(1-0.3*lv),sv=S.sv;
 S.lp.frequency.setTargetAtTime(Math.max(250,p.lp*Math.pow(0.09,oe)),t,0.12);
 S.ls.gain.setTargetAtTime(p.lg*(1-0.8*oe)+4*sv-1.5*lv,t,0.12);
 S.hs.gain.setTargetAtTime(3*sv,t,0.2);
 S.g.gain.setTargetAtTime(S.gn*(1+0.35*sv),t,0.12);
 S.dly.delayTime.setTargetAtTime(Math.min(0.5,S.dd),t,0.15);
 if(S.pan)S.pan.pan.setTargetAtTime(Math.max(-1,Math.min(1,S.pn*S.o)),t,0.12);
};
S.load=function(cb){
 var n=2,done=function(){if(--n===0)cb();};
 if(window.ResonanceAudio)done();else{
  var el=document.createElement('script');el.src='/ui/modules/spotifyCar/resonance-audio.min.js';
  el.onload=done;el.onerror=done;document.head.appendChild(el);
 }
 if(window._spcData)done();else{
  var x=new XMLHttpRequest();x.open('GET','/ui/modules/spotifyCar/audio_data.json');
  x.onload=function(){
   try{var d=JSON.parse(x.responseText);d.rmap={};d.smap={};
    d.radios.forEach(function(r){d.rmap[r.id]=r;});
    d.speakers.forEach(function(r){d.smap[r.id]=r;});window._spcData=d;}catch(e){}
   done();
  };
  x.onerror=done;x.send();
 }
};
S.start=function(){S.load(S.start0);};
S.start0=function(){
 S.fx();try{if(S.ctx&&S.ctx.state!=='running')S.ctx.resume();}catch(e){}
 S.stop();
 S.ms=new MediaSource();S.a.src=URL.createObjectURL(S.ms);
 S.ms.addEventListener('sourceopen',function(){
  if(S.sb)return;
  S.sb=S.ms.addSourceBuffer('audio/mpeg');
  S.sb.addEventListener('updateend',function(){
   trim();pump();
   var b=S.a.buffered;
   if(b.length){var end=b.end(b.length-1);
    if(end-S.a.currentTime>2.5)S.a.currentTime=end-0.8;}
   if(S.a.paused)S.a.play().catch(function(){});
  });
  pump();
 });
 S.a.play().catch(function(){});
};
S.stop=function(){
 try{S.a.pause();}catch(e){}
 S.q=[];S.sb=null;
 try{if(S.a.src)URL.revokeObjectURL(S.a.src);}catch(e){}
 S.a.removeAttribute('src');
 try{S.a.load();}catch(e){}
 S.ms=null;
};
S.push=function(b64){
 var s=atob(b64),u=new Uint8Array(s.length);
 for(var i=0;i<s.length;i++)u[i]=s.charCodeAt(i);
 S.q.push(u);pump();
};
S.setVol=function(v){S.vol=v;S.a.volume=v;};
})();
]==]

local lists = {
  radios = {{id = "stock", name = "Stock head unit"}},
  speakers = {{id = "coax65_dd", name = "6.5-inch coaxials - dash + doors"}},
}
local perCar = {}          -- vehicle model name -> {radio=, speaker=}
local curCar = nil
local enabled = true
local fails = 0

local function js(code)
  if not bridgeSent then
    be:queueJS(BRIDGE_JS)
    bridgeSent = true
  end
  be:queueJS(code)
end

-- Everything is shown as a game message, there is no panel of its own.
local function toast(msg)
  if ui_message then
    ui_message(msg, 4, "spotifycar", "music_note")
  else
    guihooks.trigger('Message', {ttl = 4, msg = msg, category = "spotifycar", icon = "music_note"})
  end
end

local function save()
  pcall(jsonWriteFile, SAVE, {
    enabled = enabled, volume = volume, radio = radio, speaker = speaker, perCar = perCar, windows = winLevel, room = roomOn, bass = bassLevel, autoPause = autoPause,
  }, true)
end

local function indexOf(list, id)
  for i, e in ipairs(list) do if e.id == id then return i end end
  return 1
end

local function nameOf(list, id)
  return list[indexOf(list, id)].name
end

local function closeAll()
  if audio then pcall(function() audio:close() end) end
  if ctrl then pcall(function() ctrl:close() end) end
  audio, ctrl, ctrlBuf = nil, nil, ""
  if state.streaming then js("window._spc&&window._spc.stop();") end
  state.online, state.streaming, state.title, state.playing = false, false, nil, false
end

local function open(port)
  local c = socket.tcp()
  c:settimeout(CONNECT_TIMEOUT)
  local ok = c:connect(HOST, port)
  if not ok then
    pcall(function() c:close() end)
    return nil
  end
  c:settimeout(0)
  return c
end

-- The sound belongs to the car, not to whoever is controlling something. It stays
-- with the last real car you drove, so getting out and walking away leaves the
-- music playing from that car (and fading and panning as you move away from it).
local musicId = nil

local function musicVehicle()
  local pv = be:getPlayerVehicle(0)
  if pv then
    local ok, name = pcall(function() return pv:getJBeamFilename() end)
    if ok and name and name ~= "unicycle" then
      local okid, id = pcall(function() return pv:getID() end)
      if okid then musicId = id end
    end
  end
  if musicId then
    local ok, v = pcall(function() return be:getObjectByID(musicId) end)
    if ok and v then return v end
    musicId = nil
  end
  return pv
end

local function playerCar()
  local ok, key = pcall(function()
    local v = musicVehicle()
    return v and v:getJBeamFilename() or nil
  end)
  return ok and key or nil
end

-- Each car remembers its own radio and speakers; a car that has none yet keeps
-- whatever was last chosen.
local function applySetup()
  js("window._spc.curSp='" .. speaker .. "';window._spc.cur='" .. radio .. "';"
     .. "window._spc.speaker('" .. speaker .. "');window._spc.radio('" .. radio .. "');")
end

local function checkCar()
  local key = playerCar()
  if not key or key == curCar then return end
  curCar = key
  carOn, pausedByUs = nil, false
  local c = perCar[key]
  if c and validId(c.radio) and validId(c.speaker) then
    radio, speaker = c.radio, c.speaker
    if state.streaming then applySetup() end
  end
end

local function remember()
  if curCar then perCar[curCar] = {radio = radio, speaker = speaker} end
  save()
end

local function tryConnect()
  local a = open(AUDIO_PORT)
  if not a then return false end
  local c = open(CTRL_PORT)
  audio, ctrl = a, c
  state.online, state.streaming = true, true
  lastCtrlAt = os.clock()
  js("window._spc.setVol(" .. string.format("%.3f", volume) .. ");window._spc.cur='" .. radio
     .. "';window._spc.curSp='" .. speaker .. "';window._spc.start();")
  lastO, lastG, lastP, lastDims, lastSv, lastDd = -1, -1, 99, nil, -1, -1
  js("window._spc.win(" .. winLevel .. ");window._spc.roomOn=" .. tostring(roomOn) .. ";window._spc.bassOn=" .. tostring(bassLevel > 0) .. ";")
  fails = 0
  log('I', 'spotifyCar', 'connected to the bridge')
  toast("Spotify Car: connected")
  return true
end

local function pumpAudio()
  for _ = 1, READS_PER_FRAME do
    local data, err, part = audio:receive(READ_SIZE)
    local got = data or part
    if got and #got > 0 then
      js("window._spc.push('" .. mime.b64(got) .. "');")
    end
    if err and err ~= "timeout" then return false end
    if not got or #got < READ_SIZE then break end
  end
  return true
end

local function pumpCtrl()
  if not ctrl then return end
  local data, err, part = ctrl:receive(2048)
  local got = data or part
  if got and #got > 0 then
    lastCtrlAt = os.clock()
    ctrlBuf = ctrlBuf .. got
    local last
    for line in ctrlBuf:gmatch("[^\n]+\n") do last = line end
    if last then
      ctrlBuf = ctrlBuf:match("[^\n]*$")
      local ok, t = pcall(jsonDecode, last)
      if ok and type(t) == "table" then
        local newSong = t.playing and t.title and t.title ~= state.title
        state.title = t.title
        state.playing = t.playing and true or false
        if newSong then toast("Now playing: " .. t.title) end
      end
    end
  end
  if err and err ~= "timeout" then
    ctrl = nil
  end
end

-- Car-speaker feel: inside the car it sounds like a head unit (band-limited,
-- bass-boosted). With the camera away from the car it gets muffled and quieter,
-- like hearing it through the body from outside.
local function updateCabin()
  local ok, o, g, pn, dims, sv, dd = pcall(function()
    local veh = musicVehicle()
    if not veh then return nil end
    local cam = getCameraPosition and getCameraPosition() or nil
    if not cam then return nil end
    local pos
    local okb, c = pcall(function() return veh:getSpawnWorldOOBB():getCenter() end)
    pos = okb and c or veh:getPosition()
    local dvec = pos - cam
    local d = dvec:length()
    local sv = 0
    local okv, vel = pcall(function() return veh:getVelocity():length() end)
    if okv and vel then sv = math.max(0, math.min(1, (vel - 3) / 30)) end
    -- Distance from the camera to the car's BODY (0 anywhere inside it), measured in
    -- the car's own frame. The old version used the distance to the car's centre,
    -- which grows whenever the camera lags or pulls back at speed.
    local bd = 0
    pcall(function()
      local p0 = veh:getPosition()
      local fw, upv = veh:getDirectionVector(), veh:getDirectionVectorUp()
      local rt = fw:cross(upv)
      local rel = cam - p0
      local he = veh:getSpawnWorldOOBB():getHalfExtents()
      local hw, hl, hh = math.min(he.x, he.y) + 0.4, math.max(he.x, he.y) + 1.2, he.z + 0.5
      local bx = math.max(0, math.abs(rel:dot(rt)) - hw)
      local by = math.max(0, math.abs(rel:dot(fw)) - hl)
      local bz = math.max(0, math.abs(rel:dot(upv)) - hh)
      bd = math.sqrt(bx * bx + by * by + bz * bz)
    end)
    local out = math.max(0, math.min(1, bd / 5))
    local cn = ""
    pcall(function() cn = tostring(core_camera.getActiveCamName() or "") end)
    -- chase / orbit cameras trail and stretch with speed: never treat them as "far outside"
    if cn == "orbit" or cn == "chase" or cn == "external" or cn == "relative" then out = math.min(out, 0.3) end
    local far = math.max(0, math.min(1, (bd - 6) / 40))
    local gain = (1 - 0.45 * out) * (1 - 0.7 * far)
    -- which side of the camera the car is on, for panning from outside
    local pan = 0
    local okf, fwd = pcall(getCameraForward)
    if okf and fwd and d > 0.01 then
      local right = fwd:cross(vec3(0, 0, 1))
      local rl = right:length()
      if rl > 0.001 then pan = (dvec / d):dot(right / rl) end
    end
    -- cabin size from the car's bounding box (width, length, height)
    local dm
    local oko, he = pcall(function() return veh:getSpawnWorldOOBB():getHalfExtents() end)
    if oko and he then
      local x, y, z = he.x * 2, he.y * 2, he.z * 2
      local width, length = math.min(x, y), math.max(x, y)
      dm = {width * 0.8, math.max(0.9, z * 0.62), length * 0.5}
    end
    return out, gain, pan, dm, sv, bd / 343
  end)
  if not ok or o == nil then return end
  if math.abs(o - lastO) > 0.02 or math.abs(g - lastG) > 0.02 or math.abs(pn - lastP) > 0.03
      or math.abs(sv - lastSv) > 0.03 or math.abs(dd - lastDd) > 0.004 then
    lastO, lastG, lastP, lastSv, lastDd = o, g, pn, sv, dd
    js(string.format("window._spc.cab(%.3f,%.3f,%.3f,%.4f,%.3f);", o, g, pn, dd, sv))
  end
  if dims and (not lastDims or math.abs(dims[1] - lastDims[1]) + math.abs(dims[3] - lastDims[3]) > 0.1) then
    lastDims = dims
    js(string.format("window._spc.room(%.2f,%.2f,%.2f);", dims[1], dims[2], dims[3]))
  end
end

function M.onUpdate(dtReal)
  if not wanted then return end
  if not audio then
    sinceTry = sinceTry + dtReal
    if sinceTry >= (fails < 5 and RETRY_EVERY or RETRY_SLOW) then
      sinceTry = 0
      if not tryConnect() then fails = fails + 1 end
    end
    return
  end
  if not pumpAudio() then
    log('W', 'spotifyCar', 'bridge went away')
    closeAll()
    toast("Spotify Car: bridge stopped")
    return
  end
  pumpCtrl()
  -- A bridge that was killed or restarted can leave a dead connection that never
  -- reports an error. The bridge talks every second, so silence means it is gone:
  -- drop the connection and the retry logic reconnects to the new bridge.
  if ctrl and os.clock() - lastCtrlAt > 6 then
    log('W', 'spotifyCar', 'bridge silent, reconnecting')
    closeAll()
    sinceTry = math.huge
    fails = 0
    return
  end
  camTimer = camTimer + dtReal
  if camTimer >= 0.1 then
    camTimer = 0
    checkCar()
    updateCabin()
  end
  engTimer = engTimer + dtReal
  if engTimer >= 0.5 then
    engTimer = 0
    local veh = musicVehicle()
    if veh then
      pcall(function()
        veh:queueLuaCommand([==[
          local e = electrics.values
          obj:queueGameEngineLua('extensions.spotifyCar.onEngine(' .. tostring(e.ignitionLevel or 2) .. ',' .. tostring(e.engineRunning or 0) .. ')')
        ]==])
      end)
    end
  end
end

local function setWanted(on)
  wanted = on and true or false
  if wanted then
    sinceTry = math.huge
    fails = 0
    bridgeSent = false
  else
    closeAll()
  end
end

-- ----- controls (bound to keys, see the Controls menu) -----

function M.toggle()
  enabled = not enabled
  setWanted(enabled)
  save()
  toast(enabled and "Spotify Car: on" or "Spotify Car: off")
end

local function sendCmd(cmd)
  if not ctrl then
    toast("Spotify Car: the bridge is not running")
    return
  end
  pcall(function() ctrl:send(cmd .. "\n") end)
end

-- Called by the car itself (see onUpdate). Ignition off pauses the music, ignition
-- back on resumes it, but only if this mod was the one that paused it.
function M.onEngine(ign, run)
  local on = (tonumber(ign) or 2) >= 1 or (tonumber(run) or 0) > 0
  if on == carOn then return end
  carOn = on
  if not autoPause or not ctrl then return end
  if not on then
    if state.playing then
      pcall(function() ctrl:send("playpause\n") end)
      pausedByUs = true
      toast("Car off: music paused")
    end
  elseif pausedByUs then
    pausedByUs = false
    if not state.playing then
      pcall(function() ctrl:send("playpause\n") end)
      toast("Car on: music resumed")
    end
  end
end

function M.toggleAutoPause()
  autoPause = not autoPause
  if not autoPause then pausedByUs = false end
  save()
  toast(autoPause and "Pause with the car: on" or "Pause with the car: off")
end

function M.playpause() sendCmd("playpause") end
function M.next() sendCmd("next") end
function M.prev() sendCmd("prev") end

function M.nudgeVolume(d)
  volume = math.max(0, math.min(1, volume + d))
  if state.streaming then
    js("window._spc.setVol(" .. string.format("%.3f", volume) .. ");")
  end
  save()
  toast(string.format("Spotify Car volume: %d%%", math.floor(volume * 100 + 0.5)))
end

function M.stepRadio(d)
  local n = #lists.radios
  local i = (indexOf(lists.radios, radio) - 1 + d) % n + 1
  radio = lists.radios[i].id
  if state.streaming then js("window._spc.radio('" .. radio .. "');") end
  remember()
  toast(string.format("Radio %d/%d: %s", i, n, lists.radios[i].name))
end

function M.stepSpeaker(d)
  local n = #lists.speakers
  local i = (indexOf(lists.speakers, speaker) - 1 + d) % n + 1
  speaker = lists.speakers[i].id
  if state.streaming then js("window._spc.speaker('" .. speaker .. "');") end
  remember()
  toast(string.format("Speakers %d/%d: %s", i, n, lists.speakers[i].name))
end

local WIN_NAMES = {[0] = "closed", [1] = "driver side open", [2] = "both sides open"}

function M.cycleWindows()
  winLevel = (winLevel + 1) % 3
  if state.streaming then js("window._spc.win(" .. winLevel .. ");") end
  save()
  toast("Windows: " .. WIN_NAMES[winLevel])
end

function M.toggleRoom()
  roomOn = not roomOn
  if state.streaming then js("window._spc.useRoom(" .. tostring(roomOn) .. ");") end
  save()
  toast(roomOn and "Cabin simulation: on" or "Cabin simulation: off (plain speakers)")
end

local BASS_NAMES = {[0] = "off", [1] = "light", [2] = "medium", [3] = "heavy"}
local BASS_MUL = {[0] = 0, [1] = 0.5, [2] = 1, [3] = 1.8}
local kickSign = 1

function M.cycleBass()
  bassLevel = (bassLevel + 1) % 4
  if state.streaming then js("window._spc.bassOn=" .. tostring(bassLevel > 0) .. ";") end
  save()
  toast("Bass shake: " .. BASS_NAMES[bassLevel])
end

-- Called by the page about 20 times a second while the music has bass:
-- level 0..1 is the sustained low end, beat 0..1 is a fresh kick drum / bass hit.
-- It nudges the car's reference node with a small velocity (a few cm/s), so the
-- suspension makes it rock. Capped, rate limited, and only while the car is on.
function M.onBass(level, beat)
  if bassLevel == 0 or carOn == false then return end
  local now = os.clock()
  if now - lastKick < 0.04 then return end
  lastKick = now
  local veh = musicVehicle()
  if not veh then return end
  local mul = BASS_MUL[bassLevel] or 1
  local dv = math.min(0.35, (0.035 * (tonumber(level) or 0) + 0.14 * (tonumber(beat) or 0)) * mul)
  if dv < 0.01 then return end
  kickSign = -kickSign
  local side = dv * 0.45 * kickSign
  pcall(function()
    veh:queueLuaCommand(string.format([==[
      local r = obj:getDirectionVector():cross(obj:getDirectionVectorUp())
      obj:applyClusterVelocityScaleAdd(v.data.refNodes[0].ref, 1, r.x * %.4f, r.y * %.4f, %.4f + r.z * %.4f)
    ]==], side, side, dv, side))
  end)
end

function M.onJsError(name)
  log('W', 'spotifyCar', 'player error: ' .. tostring(name))
end

function M.onExtensionLoaded()
  local okd, d = pcall(jsonReadFile, "/ui/modules/spotifyCar/audio_data.json")
  if okd and type(d) == "table" and type(d.radios) == "table" and type(d.speakers) == "table"
      and #d.radios > 0 and #d.speakers > 0 then
    lists.radios, lists.speakers = d.radios, d.speakers
  end
  local ok, t = pcall(jsonReadFile, SAVE)
  if ok and type(t) == "table" then
    if validId(t.radio) then radio = t.radio end
    if validId(t.speaker) then speaker = t.speaker end
    if type(t.volume) == "number" then volume = math.max(0, math.min(1, t.volume)) end
    if t.enabled == false then enabled = false end
    if t.room == false then roomOn = false end
    if type(t.bass) == "number" then bassLevel = math.max(0, math.min(3, math.floor(t.bass))) end
    if t.autoPause == false then autoPause = false end
    if type(t.windows) == "number" then winLevel = math.max(0, math.min(2, math.floor(t.windows))) end
    if type(t.perCar) == "table" then perCar = t.perCar end
  end
  setWanted(enabled)
end

function M.onExtensionUnloaded()
  closeAll()
end

return M
