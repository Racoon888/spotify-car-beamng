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
local lastMute, lastCmdAt, lastWhy = nil, -100, nil   -- see reconcile()
local lastCab = ""
local dims_open = nil   -- openings in camera space, filled by updateCabin
local doorL, doorR, doorB = 0, 0, 0                  -- open doors (left, right, back)
local partsSig, partsMode, partsTimer = nil, false, 0 -- speakers / head unit fitted as parts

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
S.dm=null;S.ol=0;S.or=0;S.ob=0;
// speakers fitted as car parts: m = [FL,FR,RL,RR] true/false, null = use the speaker set's layout
S.doorLay=function(){var m=S.dm,Z=S.Z;return [Z,Z,
 m[0]?[-0.75,-0.35,-0.1,0.5]:Z,m[1]?[0.75,-0.35,-0.1,0.5]:Z,
 m[2]?[-0.75,-0.35,0.55,0.45]:Z,m[3]?[0.75,-0.35,0.55,0.45]:Z];};
S.doors=function(m){S.dm=m;S.place();};
// open doors / tailgate: those walls stop holding the sound in
S.open=function(l,r,b){
 S.ol=l;S.or=r;S.ob=b;S.wl=Math.min(2,l+r+b);
 if(S.sc){try{S.sc.setRoomProperties({width:S.dim[0],height:S.dim[1],depth:S.dim[2]},S.mats());}catch(e){err(e);}}
 S.cabApply();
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
 if(r>0.015&&r>S.bavg*1.3&&t-S.bl>130){beat=Math.min(1,(r-S.bavg)/Math.max(S.bavg,0.01)*1.5);S.bl=t;}
 S.bavg=S.bavg*0.92+r*0.08;
 var lv=Math.min(1,r*6);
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
  var dly=c.createDelay(2.0);
  var hs=c.createBiquadFilter();hs.type='highshelf';hs.frequency.value=4000;
  var mo=c.createGain();mo.channelCountMode='explicit';mo.channelInterpretation='speakers';mo.channelCount=2;
  var pan=c.createStereoPanner();
  // outside path: the car as a real 3D source (HRTF), heard through its body
  var inG=c.createGain();
  var oBody=c.createBiquadFilter();oBody.type='lowpass';oBody.Q.value=0.6;oBody.channelCountMode='explicit';oBody.channelCount=1;
  var oAir=c.createBiquadFilter();oAir.type='lowpass';oAir.frequency.value=18000;oAir.Q.value=0.5;
  var mkPan=function(){var q=c.createPanner();q.panningModel='HRTF';q.distanceModel='inverse';q.refDistance=1.5;q.maxDistance=600;q.rolloffFactor=1.15;return q;};
  var oPan=mkPan();
  var oBG=c.createGain();oBG.gain.value=0.3;
  var oG=c.createGain();oG.gain.value=0;
  // sound escaping through an open door / tailgate: its own source at that opening
  var ops=[];
  for(var q=0;q<3;q++){
   var of=c.createBiquadFilter();of.type='lowpass';of.Q.value=0.5;of.frequency.value=16000;of.channelCountMode='explicit';of.channelCount=1;
   var op=mkPan(),og=c.createGain();og.gain.value=0;
   ops.push({f:of,p:op,g:og});
  }
  var g=c.createGain();
  src.connect(hp);hp.connect(ls);ls.connect(md);md.connect(lp);lp.connect(ws);ws.connect(cm);cm.connect(sh);sh.connect(sl);sl.connect(sq);sq.connect(sr);sr.connect(ws2);ws2.connect(dly);dly.connect(mo);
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
  pan.connect(inG);inG.connect(hs);mo.connect(oBody);oBody.connect(oAir);oAir.connect(oPan);oPan.connect(oBG);oBG.connect(oG);ops.forEach(function(e){mo.connect(e.f);e.f.connect(e.p);e.p.connect(e.g);e.g.connect(oG);});oG.connect(hs);hs.connect(g);g.connect(lim);lim.connect(c.destination);
  S.inG=inG;S.oBody=oBody;S.oAir=oAir;S.oPan=oPan;S.oG=oG;S.oBG=oBG;S.ops=ops;S.lim=lim;S.sr=sr;S.ws2=ws2;S.dly=dly;S.hs=hs;S.sh=sh;S.sl=sl;S.sq=sq;S.hp=hp;S.ls=ls;S.md=md;S.lp=lp;S.ws=ws;S.cm=cm;S.mo=mo;S.g=g;S.ng=ng;S.pan=pan;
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
 if(S.ol)o.left='transparent';
 if(S.or)o.right='transparent';
 if(S.ob)o.back='transparent';
 return o;
};
S.place=function(){
 if(!S.sc||!S.spk)return;
 var L=S.dm?S.doorLay():(S.LAY[S.layId]||S.LAY[0]),f=[S.dim[0]/1.5,S.dim[1]/1.15,S.dim[2]/2.4];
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
S.o=0;S.sv=0;S.px=0;S.py=0;S.pz=-1;S.dist=0;S.opn=[[0,0,-1,1],[0,0,-1,1],[0,0,-1,1]];
// o: 0 = in the car, 1 = outside.  x,y,z: car centre relative to your ears (x right,
// y up, z behind).  d: metres, for Doppler (0 in the car).  L/R/B: each opening
// (left doors, right doors, tailgate) as x,y,z + v = how much you can "see" it (0..1).
S.cab=function(o,x,y,z,d,sv,lx,ly,lz,lv,rx,ry,rz,rv,bx,by,bz,bv){
 S.o=o;S.px=x;S.py=y;S.pz=z;S.dist=d;S.sv=sv;
 if(lx!==undefined)S.opn=[[lx,ly,lz,lv],[rx,ry,rz,rv],[bx,by,bz,bv]];
 S.cabApply();
};
S.setPos=function(pn,x,y,z,tt){
 if(pn.positionX){pn.positionX.linearRampToValueAtTime(x,tt);pn.positionY.linearRampToValueAtTime(y,tt);pn.positionZ.linearRampToValueAtTime(z,tt);}
 else pn.setPosition(x,y,z);
};
S.cabApply=function(){
 if(!S.ctx||!S.lp||!S.oPan)return;
 var D=window._spcData;var p=(D&&D.rmap&&D.rmap[S.cur])||S.P[S.cur]||S.P.stock,t=S.ctx.currentTime;
 var o=S.o,sv=S.sv*(1-o),tt=t+0.11,air=Math.max(2500,19000-S.dist*70);
 // inside: the head unit's own tone + louder/brighter with road noise at speed
 S.lp.frequency.setTargetAtTime(p.lp,t,0.12);
 S.ls.gain.setTargetAtTime(p.lg+4*sv,t,0.12);
 S.hs.gain.setTargetAtTime(3*sv,t,0.2);
 S.g.gain.setTargetAtTime(1+0.35*sv,t,0.12);
 // inside <-> outside, equal-power crossfade
 S.inG.gain.setTargetAtTime(Math.cos(o*Math.PI/2),t,0.08);
 S.oG.gain.setTargetAtTime(Math.sin(o*Math.PI/2),t,0.08);
 // closed body: only muffled bass gets through the panels
 S.oBody.frequency.setTargetAtTime(380,t,0.1);
 S.oAir.frequency.setTargetAtTime(air,t,0.2);
 S.setPos(S.oPan,S.px,S.py,S.pz,tt);
 // open doors / tailgate: full sound from the opening; if the car is between you
 // and the opening it is quieter and duller (it has to get around the car)
 var flags=[S.ol,S.or,S.ob];
 for(var k=0;k<3;k++){
  var e=S.ops[k],q=S.opn[k],v=Math.max(0,Math.min(1,q[3]));
  e.g.gain.setTargetAtTime(flags[k]?(0.25+0.75*v):0,t,0.1);
  e.f.frequency.setTargetAtTime(Math.min(air,700+15300*v*v),t,0.1);
  S.setPos(e.p,q[0],q[1],q[2],tt);
 }
 // Doppler: delay = distance / speed of sound, ramped between updates so the
 // pitch glides (f' = f*c/(c+dr/dt)) instead of stepping
 var dt=S.dly.delayTime;dt.cancelScheduledValues(t);dt.setValueAtTime(dt.value,t);
 dt.linearRampToValueAtTime(Math.min(1.9,S.dist/343),tt);
 if(S.pan)S.pan.pan.setTargetAtTime(0,t,0.12);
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
  carOn = nil   -- unknown until the new car reports; pausedByUs is kept so music still resumes
  partsSig = nil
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
  lastMute = nil  -- re-apply mute state on the fresh page stream
  js("window._spc.setVol(" .. string.format("%.3f", volume) .. ");window._spc.cur='" .. radio
     .. "';window._spc.curSp='" .. speaker .. "';window._spc.start();")
  lastO, lastG, lastP, lastDims, lastSv, lastDd = -1, -1, 99, nil, -1, -1
  lastCab = ""
  js("window._spc.open(" .. doorL .. "," .. doorR .. "," .. doorB .. ");window._spc.roomOn=" .. tostring(roomOn) .. ";window._spc.bassOn=true;")
  partsSig = nil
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
-- cameras that ride with the car; any other (external roadside cam, free cam, path...) hears it from outside
local CAR_CAMS = {driver = true, onboard = true, occupant = true, orbit = true, chase = true, relative = true}

local function clamp01(x) return math.max(0, math.min(1, x)) end

-- Where the music car is relative to the camera ("your ears").
-- Driving it (any normal camera): inside sound, no Doppler.
-- On foot, in another car or in free cam: the car is a 3D source out in the world,
-- with distance, direction, body muffling and Doppler.
local function updateCabin()
  local ok, o, x, y, z, d, dims, sv = pcall(function()
    local veh = musicVehicle()
    if not veh then return nil end
    local cam = getCameraPosition and getCameraPosition() or nil
    if not cam then return nil end
    local okb, c = pcall(function() return veh:getSpawnWorldOOBB():getCenter() end)
    local pos = okb and c or veh:getPosition()
    local dvec = pos - cam
    local d = dvec:length()
    local sv = 0
    local okv, vel = pcall(function() return veh:getVelocity():length() end)
    if okv and vel then sv = clamp01((vel - 3) / 30) end
    -- distance from the camera to the car's body (0 anywhere inside it)
    local bd = d
    pcall(function()
      local p0 = veh:getPosition()
      local fw, upv = veh:getDirectionVector(), veh:getDirectionVectorUp()
      local rt = fw:cross(upv)
      local rel = cam - p0
      local he = veh:getSpawnWorldOOBB():getHalfExtents()
      local hw, hl, hh = math.min(he.x, he.y) + 0.2, math.max(he.x, he.y) + 0.6, he.z + 0.3
      local bx = math.max(0, math.abs(rel:dot(rt)) - hw)
      local by = math.max(0, math.abs(rel:dot(fw)) - hl)
      local bz = math.max(0, math.abs(rel:dot(upv)) - hh)
      bd = math.sqrt(bx * bx + by * by + bz * bz)
    end)
    -- openings: left doors, right doors, tailgate, in world space, with the way
    -- each one faces; "visibility" = are you on the side the opening faces
    local openings = {}
    pcall(function()
      local fw, upv = veh:getDirectionVector(), veh:getDirectionVectorUp()
      local rt = fw:cross(upv)
      local he = veh:getSpawnWorldOOBB():getHalfExtents()
      local hw, hl = math.min(he.x, he.y), math.max(he.x, he.y)
      local spots = {{pos - rt * hw + fw * 0.2, -rt}, {pos + rt * hw + fw * 0.2, rt}, {pos - fw * hl, -fw}}
      for i, sp in ipairs(spots) do
        local v = cam - sp[1]
        local len = v:length()
        local cosang = len > 0.01 and v:dot(sp[2]) / len or 1
        openings[i] = {sp[1] - cam, math.max(0, math.min(1, (cosang + 0.25) / 0.5))}
      end
    end)
    local cn = ""
    pcall(function() cn = tostring(core_camera.getActiveCamName() or "") end)
    local okp, pv = pcall(function() return be:getPlayerVehicle(0) end)
    local driving = okp and pv ~= nil and pv:getID() == veh:getID() and CAR_CAMS[cn] == true
    local out = driving and 0 or clamp01((bd - 0.2) / 1.3)
    -- car position in camera space for Web Audio (x right, y up, z behind)
    local x, y, z = 0, 0, -1
    local opx = {}
    pcall(function()
      local fwd = getCameraForward()
      local right = fwd:cross(vec3(0, 0, 1))
      if right:length() < 0.001 then right = vec3(1, 0, 0) end
      right = right / right:length()
      local up = right:cross(fwd)
      x, y, z = dvec:dot(right), dvec:dot(up), -dvec:dot(fwd)
      for i = 1, 3 do
        local o = openings[i]
        if o then opx[i] = {o[1]:dot(right), o[1]:dot(up), -o[1]:dot(fwd), o[2]} end
      end
    end)
    dims_open = opx
    local dm
    local oko, he = pcall(function() return veh:getSpawnWorldOOBB():getHalfExtents() end)
    if oko and he then
      local hx, hy, hz = he.x * 2, he.y * 2, he.z * 2
      dm = {math.min(hx, hy) * 0.8, math.max(0.9, hz * 0.62), math.max(hx, hy) * 0.5}
    end
    return out, x, y, z, driving and 0 or d, dm, sv
  end)
  local opx = dims_open or {}
  if not ok or o == nil then return end
  local parts = {string.format("%.2f,%.2f,%.2f,%.2f,%.2f,%.2f", o, x, y, z, d, sv)}
  for i = 1, 3 do
    local q = opx[i] or {0, 0, -1, 1}
    parts[#parts + 1] = string.format("%.1f,%.1f,%.1f,%.2f", q[1], q[2], q[3], q[4])
  end
  local msg = "window._spc.cab(" .. table.concat(parts, ",") .. ");"
  if msg ~= lastCab then
    lastCab = msg
    js(msg)
  end
  if dims and (not lastDims or math.abs(dims[1] - lastDims[1]) + math.abs(dims[3] - lastDims[3]) > 0.1) then
    lastDims = dims
    js(string.format("window._spc.room(%.2f,%.2f,%.2f);", dims[1], dims[2], dims[3]))
  end
end

-- ----- when the music should play -----
-- One rule, checked twice a second, instead of reacting to single events:
-- music plays only while you are in a map (not the main menu or a loading screen),
-- the game is not paused, and (with "pause with the car" on) the car is switched on.
-- Leaving those states mutes the car at once and pauses Spotify; coming back
-- resumes it, but only if this mod paused it. A pause you did yourself is left alone.

local function inGame()
  local ok, lvl = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
  if not ok or not lvl or lvl == "" then return false end
  local okv, v = pcall(function() return be:getPlayerVehicle(0) end)
  return okv and v ~= nil
end

local function gamePaused()
  local ok, p = pcall(function()
    if simTimeAuthority and simTimeAuthority.getPause then return simTimeAuthority.getPause() end
    if bullettime and bullettime.getPause then return bullettime.getPause() end
    return false
  end)
  return ok and p == true
end

local function holdReason()
  if not inGame() then return "menu" end
  if autoPause and carOn == false then return "car off" end
  return nil
end

-- Speakers and head unit fitted in the Parts Selector (door panel / dashboard
-- "Spotify" variants). When a car has them they decide the sound; otherwise the
-- keyboard choice for that car is used.
local POS_IDX = {FL = 1, FR = 2, RL = 3, RR = 4}

local function readParts(veh)
  local ok, vd = pcall(function() return core_vehicle_manager.getVehicleData(veh:getID()) end)
  local apd = ok and vd and vd.vdata and vd.vdata.activePartsData
  if type(apd) ~= "table" then return nil end
  local rid, mask, types, any = nil, {false, false, false, false}, {}, false
  for name in pairs(apd) do
    if type(name) == "string" and name:sub(1, 11) == "spotifycar_" then
      local r = name:match("^spotifycar_radio_(.+)$") or name:match("^spotifycar_nav_(.+)$")
      if r then rid = r end
      local pos, t = name:match("^spotifycar_spk_(%u%u)_(.+)$")
      if pos and POS_IDX[pos] then mask[POS_IDX[pos]] = true; types[pos] = t; any = true end
    end
  end
  if not rid and not any then return nil end
  local t = types.FL or types.FR or types.RL or types.RR or "coax65"
  return {radio = validId(rid) and rid or "stock", speaker = t .. "_doors", mask = mask}
end

local function updateParts()
  local veh = musicVehicle()
  if not veh then return end
  local p = readParts(veh)
  local sig = p and (p.radio .. "|" .. p.speaker .. "|" .. tostring(p.mask[1]) .. tostring(p.mask[2])
                     .. tostring(p.mask[3]) .. tostring(p.mask[4])) or "none"
  if sig == partsSig then return end
  local first = partsSig == nil
  partsSig = sig
  if p then
    partsMode = true
    radio, speaker = p.radio, p.speaker
    js(string.format("window._spc.speaker('%s');window._spc.radio('%s');window._spc.doors([%s,%s,%s,%s]);",
      speaker, radio, tostring(p.mask[1]), tostring(p.mask[2]), tostring(p.mask[3]), tostring(p.mask[4])))
    local n = 0
    for i = 1, 4 do if p.mask[i] then n = n + 1 end end
    if not first or n == 0 then
      toast(n == 0 and "No door speakers fitted: add them in the Parts Selector"
            or string.format("Car audio: %d door speaker%s", n, n == 1 and "" or "s"))
    end
  elseif partsMode then
    partsMode = false
    js("window._spc.doors(null);")
    local c = curCar and perCar[curCar]
    if c and validId(c.radio) and validId(c.speaker) then radio, speaker = c.radio, c.speaker end
    js("window._spc.speaker('" .. speaker .. "');window._spc.radio('" .. radio .. "');")
  end
end

local function reconcile()
  local why = holdReason()
  local mute = why ~= nil
  if mute ~= lastMute then
    lastMute = mute
    js("window._spc&&window._spc.setVol(" .. (mute and "0" or string.format("%.3f", volume)) .. ");")
  end
  if not ctrl then return end
  local now = os.clock()
  if now - lastCmdAt < 2.5 then return end  -- let the bridge report the new state first
  if why then
    if state.playing then
      pcall(function() ctrl:send("playpause\n") end)
      pausedByUs, lastCmdAt = true, now
      if why ~= "menu" and why ~= lastWhy then toast("Music paused (" .. why .. ")") end
    end
  elseif pausedByUs then
    if state.playing then
      pausedByUs = false          -- you already pressed play yourself
    else
      pcall(function() ctrl:send("playpause\n") end)
      pausedByUs, lastCmdAt = false, now
      if lastWhy and lastWhy ~= "menu" then toast("Music resumed") end
    end
  end
  lastWhy = why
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
  partsTimer = partsTimer + dtReal
  if partsTimer >= 1 then
    partsTimer = 0
    pcall(updateParts)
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
    reconcile()
    local veh = musicVehicle()
    if veh then
      pcall(function()
        veh:queueLuaCommand([==[
          local e = electrics.values
          local l, r, b = 0, 0, 0
          for k, val in pairs(e) do
            if type(k) == 'string' and val == 1 and k:sub(-12) == '_notAttached' then
              local s = k:lower()
              if s:find('tailgate') or s:find('trunk') or s:find('hatch') or s:find('reardoor') then b = 1
              elseif s:find('door') then
                if s:find('_fl') or s:find('_rl') or s:find('doorfl') or s:find('doorrl') or s:find('_l_') or s:find('left') then l = 1
                elseif s:find('_fr') or s:find('_rr') or s:find('doorfr') or s:find('doorrr') or s:find('_r_') or s:find('right') then r = 1
                else b = 1 end
              end
            end
          end
          obj:queueGameEngineLua('extensions.spotifyCar.onEngine(' .. tostring(e.ignitionLevel or 2) .. ',' .. tostring(e.engineRunning or 0) .. ',' .. l .. ',' .. r .. ',' .. b .. ')')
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

-- Called by the car itself (see onUpdate): ignition 1 (accessory) and up counts as on.
function M.onEngine(ign, run, l, r, b)
  carOn = (tonumber(ign) or 2) >= 1 or (tonumber(run) or 0) > 0
  l, r, b = tonumber(l) or 0, tonumber(r) or 0, tonumber(b) or 0
  if l ~= doorL or r ~= doorR or b ~= doorB then
    doorL, doorR, doorB = l, r, b
    if state.streaming then js(string.format("window._spc.open(%d,%d,%d);", l, r, b)) end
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
  if partsMode then
    toast("This car has Spotify parts fitted: change them in the Parts Selector")
    return
  end
  local n = #lists.radios
  local i = (indexOf(lists.radios, radio) - 1 + d) % n + 1
  radio = lists.radios[i].id
  if state.streaming then js("window._spc.radio('" .. radio .. "');") end
  remember()
  toast(string.format("Radio %d/%d: %s", i, n, lists.radios[i].name))
end

function M.stepSpeaker(d)
  if partsMode then
    toast("This car has Spotify parts fitted: change them in the Parts Selector")
    return
  end
  local n = #lists.speakers
  local i = (indexOf(lists.speakers, speaker) - 1 + d) % n + 1
  speaker = lists.speakers[i].id
  if state.streaming then js("window._spc.speaker('" .. speaker .. "');") end
  remember()
  toast(string.format("Speakers %d/%d: %s", i, n, lists.speakers[i].name))
end

function M.toggleRoom()
  roomOn = not roomOn
  if state.streaming then js("window._spc.useRoom(" .. tostring(roomOn) .. ");") end
  save()
  toast(roomOn and "Cabin simulation: on" or "Cabin simulation: off (plain speakers)")
end

-- How hard bass rocks the car depends on the fitted speakers (subwoofers most).
local BASS_BY_TYPE = {subcombo = 1.8, horn = 1.0, monitor = 1.0, comp = 0.9, ribbon = 0.7,
                      oval69 = 1.0, coax65 = 0.8, paper4 = 0.5, factory = 0.5, fullrange = 0.6}
local kickSign = 1

-- Called by the page about 20 times a second while the music has bass:
-- level 0..1 is the sustained low end, beat 0..1 is a fresh kick drum / bass hit.
-- It nudges the car's reference node with a small velocity (a few cm/s), so the
-- suspension makes it rock. Capped, rate limited, and only while the car is on.
function M.onBass(level, beat)
  if carOn == false or lastMute then return end
  local now = os.clock()
  if now - lastKick < 0.07 then return end
  lastKick = now
  local veh = musicVehicle()
  if not veh then return end
  local mul = BASS_BY_TYPE[(speaker or ""):match("^(%w+)") or ""] or 0.8
  local dz = math.min(0.45, (0.05 * (tonumber(level) or 0) + 0.22 * (tonumber(beat) or 0)) * mul)
  if dz < 0.008 then return end
  kickSign = -kickSign
  local roll = dz * 0.5 * kickSign
  pcall(function()
    veh:queueLuaCommand(string.format([==[
      if not spcKick then
        local list = {}
        for _, n in pairs(v.data.nodes) do
          local m = obj:getNodeMass(n.cid) or 0
          if m > 0 then list[#list + 1] = {n.cid, m, (n.pos and n.pos.x or 0) >= 0 and 1 or -1} end
        end
        -- velocity change dz (m/s, up) plus a small left/right roll, applied over 50 ms
        spcKick = function(dz, roll)
          local up = obj:getDirectionVectorUp()
          for i = 1, #list do
            local e = list[i]
            obj:applyForceVectorTime(e[1], up * (e[2] * (dz + roll * e[3]) / 0.05), 0.05)
          end
        end
      end
      pcall(spcKick, %.4f, %.4f)
    ]==], dz, roll))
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
