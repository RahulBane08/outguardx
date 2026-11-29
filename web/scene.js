// scene.js - the 3D dollhouse prison (copied from outguardx-ui-mockup/run-look-3d.html, look unchanged).
// One scene, built once. Start uses it as an auto-rotating backdrop; Run uses the fixed dollhouse camera.
import * as THREE from "three";
import {OrbitControls} from "three/addons/controls/OrbitControls.js";

export function createScene(host){
const RW=8, RD=6, H=3.4, SX=11.5, SZ=9.5;          // room size, wall height, grid spacing
const ROOMS=[["Cell",0,1,"cell"],["Hall",1,0,"hall"],["Kitchen",1,2,"kitchen"],["Engine Room",2,0,"engine"],["Office",2,1,"office"],
["Yard",2,2,"yard"],["West Room",3,0,"passage"],["East Room",3,2,"passage"],["West Gate",4,0,"gate"],["East Gate",4,2,"gate"]];
const E=[["Cell","Hall"],["Cell","Kitchen"],["Hall","Kitchen"],["Hall","Engine Room"],["Kitchen","Yard"],["Engine Room","West Room"],
["Engine Room","Office"],["Yard","East Room"],["Yard","Office"],["Office","West Room"],["Office","East Room"],["West Room","West Gate"],["East Room","East Gate"]];
const at={};ROOMS.forEach(([n,c,r,k])=>at[n]={x:(c-2)*SX,z:(r-1)*SZ,k});

const RM=matchMedia("(prefers-reduced-motion: reduce)").matches;
const renderer=new THREE.WebGLRenderer({antialias:true});
renderer.setPixelRatio(Math.min(devicePixelRatio,1.25));renderer.shadowMap.enabled=true;renderer.shadowMap.type=THREE.PCFSoftShadowMap;
renderer.outputColorSpace=THREE.SRGBColorSpace;renderer.toneMapping=THREE.ACESFilmicToneMapping;renderer.toneMappingExposure=1.25;
host.appendChild(renderer.domElement);
const scene=new THREE.Scene();scene.background=new THREE.Color(0x070b10);scene.fog=new THREE.Fog(0x070b10,70,130);
const cam=new THREE.PerspectiveCamera(30,1,1,300);cam.position.set(3,60,50);cam.lookAt(3,0,3);
// backdrop (Start): drag = look around, right-drag = pan, scroll = zoom, double-click = reset, slow auto-rotate.
// run: controls off, fixed dollhouse camera.
let BG=true;
const ctl=new OrbitControls(cam,renderer.domElement);ctl.target.set(3,0,3);ctl.enableDamping=true;ctl.dampingFactor=.08;
ctl.minPolarAngle=.35;ctl.maxPolarAngle=1.15;ctl.minAzimuthAngle=-.75;ctl.maxAzimuthAngle=.75;ctl.minDistance=28;ctl.maxDistance=95;ctl.screenSpacePanning=false;
ctl.autoRotate=!RM;ctl.autoRotateSpeed=.35;
const HOME={p:cam.position.clone(),t:ctl.target.clone()};
const west=at["West Gate"], east=at["East Gate"];
const gearPoint=new THREE.Vector3(west.x-SX/2,1.09,(west.z+east.z)/2);
const gearCamera=HOME.p.clone().add(gearPoint.clone().sub(HOME.t));
const savedView={p:HOME.p.clone(),t:HOME.t.clone()};
let back=0,idle=0,thinking=false,baseZoom=1;
function resetView(){if(!thinking)back=1;}
renderer.domElement.addEventListener("dblclick",resetView);
ctl.addEventListener("start",()=>{back=0;idle=-1;ctl.autoRotate=false;});ctl.addEventListener("end",()=>{idle=performance.now();});
ctl.update();

// ---------- procedural textures
function tex(draw,rep=[1,1],sz=256){const c=document.createElement("canvas");c.width=c.height=sz;const g=c.getContext("2d");draw(g,sz);
 const t=new THREE.CanvasTexture(c);t.wrapS=t.wrapT=THREE.RepeatWrapping;t.repeat.set(...rep);t.colorSpace=THREE.SRGBColorSpace;t.anisotropy=8;return t;}
const noise=(g,s,base,amt,n=6000)=>{g.fillStyle=base;g.fillRect(0,0,s,s);for(let i=0;i<n;i++){const v=(Math.random()-.5)*amt;g.fillStyle=`rgba(${v>0?255:0},${v>0?255:0},${v>0?255:0},${Math.abs(v)})`;g.fillRect(Math.random()*s,Math.random()*s,2,2);}};
const T={
 conc:tex((g,s)=>{noise(g,s,"#7b8086",.12);g.strokeStyle="rgba(0,0,0,.18)";g.lineWidth=2;g.strokeRect(0,0,s,s);},[3,2]),
 tile:tex((g,s)=>{noise(g,s,"#a9b1b6",.08);g.strokeStyle="#7d868c";g.lineWidth=3;for(let i=0;i<=s;i+=s/4){g.beginPath();g.moveTo(i,0);g.lineTo(i,s);g.moveTo(0,i);g.lineTo(s,i);g.stroke();}},[2,1.5]),
 grate:tex((g,s)=>{g.fillStyle="#4a4f54";g.fillRect(0,0,s,s);g.strokeStyle="#2c3034";g.lineWidth=6;for(let i=0;i<=s;i+=s/8){g.beginPath();g.moveTo(i,0);g.lineTo(i,s);g.moveTo(0,i);g.lineTo(s,i);g.stroke();}noise(g,s,"rgba(0,0,0,0)",.1,2000);},[3,2]),
 lino:tex((g,s)=>{for(let y=0;y<8;y++)for(let x=0;x<8;x++){g.fillStyle=(x+y)%2?"#8c8573":"#7a7464";g.fillRect(x*s/8,y*s/8,s/8,s/8);}},[2,1.5]),
 asph:tex((g,s)=>{noise(g,s,"#45493f",.16,9000);g.strokeStyle="rgba(230,210,90,.7)";g.lineWidth=5;g.setLineDash([24,18]);g.strokeRect(20,20,s-40,s-40);},[1,1]),
 wall:tex((g,s)=>{noise(g,s,"#c9cdc4",.06);g.fillStyle="#5d7a6c";g.fillRect(0,s*.6,s,s*.4);g.fillStyle="#3d5247";g.fillRect(0,s*.6,s,6);g.strokeStyle="rgba(0,0,0,.07)";for(let y=0;y<s*.6;y+=24){g.beginPath();g.moveTo(0,y);g.lineTo(s,y);g.stroke();}},[3,1]),
 corr:tex((g,s)=>{noise(g,s,"#5d6268",.1);g.fillStyle="rgba(255,200,40,.55)";g.fillRect(0,s*.08,s,6);g.fillRect(0,s*.9,s,6);},[1,1])};
const FL={cell:T.conc,hall:T.tile,kitchen:T.tile,engine:T.grate,office:T.lino,yard:T.asph,passage:T.conc,gate:T.conc};
const M=(c,o={})=>new THREE.MeshStandardMaterial({color:c,roughness:.75,metalness:0,...o});
const steel=M(0xaab4bc,{metalness:.6,roughness:.35}),dark=M(0x2a3138);
function box(w,h,d,mat,x,y,z,p=scene){const m=new THREE.Mesh(new THREE.BoxGeometry(w,h,d),mat);m.position.set(x,y,z);m.castShadow=m.receiveShadow=true;p.add(m);return m;}
function cyl(r,h,mat,x,y,z,p=scene,rx=0,rz=0){const m=new THREE.Mesh(new THREE.CylinderGeometry(r,r,h,16),mat);m.position.set(x,y,z);m.rotation.set(rx,0,rz);m.castShadow=m.receiveShadow=true;p.add(m);return m;}
// A small utility station in the gap between the two gate corridors.
const pipeMetal=M(0x567780,{metalness:.55}), collars=M(0x9baeb2,{metalness:.45});
const station=M(0x293e46,{metalness:.35});
const gx=gearPoint.x,gz=gearPoint.z;
box(6,.28,5,station,gx,.15,gz);
box(2.5,.8,2,station,gx,.68,gz);
for(const side of [-1,1]){
 const z=gz+side*2;
 cyl(.25,5,pipeMetal,gx,.64,z,scene,0,Math.PI/2);
 cyl(.28,3.2,pipeMetal,gx+side*2.36,.64,z+side*1.3,scene,Math.PI/2);
 cyl(.37,.25,collars,gx+side*2.32,.64,z,scene,0,Math.PI/2);
 for(const x of [-1.65,1.65])cyl(.34,.22,collars,gx+x,.64,z,scene,0,Math.PI/2);
}


// ---------- ground + building slab (one continuous floor plate)
const ground=new THREE.Mesh(new THREE.PlaneGeometry(220,220),M(0x0d1318,{roughness:1}));ground.rotation.x=-Math.PI/2;ground.position.y=-.3;ground.receiveShadow=true;scene.add(ground);
const SLAB=tex((g,s)=>{noise(g,s,"#20272e",.06,3000);g.strokeStyle="rgba(255,255,255,.035)";g.lineWidth=2;for(let i=0;i<=s;i+=s/2){g.beginPath();g.moveTo(i,0);g.lineTo(i,s);g.moveTo(0,i);g.lineTo(s,i);g.stroke();}},[14,7]);
box(58,.25,30,M(0xffffff,{map:SLAB,roughness:.95}),.5,-.255,0.5);
box(58.4,.06,.2,M(0x3a444d),.5,-.1,15.6);                                   // slab front edge trim

// ---------- door plan: every passage enters a room through a real doorway
// side: B back, F front (cut-away), L left, R right; o = offset along that wall
const W=2.2,DW=2.4,DH=2.1;
const ROUTES=[["Cell","B",2,"Hall","L",.8],["Cell","F",2,"Kitchen","L",.8],["Hall","F",-2.6,"Kitchen","B",-2.6],
["Hall","R",.8,"Engine Room","L",.8],["Kitchen","R",.8,"Yard","L",.8],["Engine Room","R",.8,"West Room","L",.8],
["Engine Room","F",2.2,"Office","B",2.2],["Yard","R",.8,"East Room","L",.8],["Yard","B",2.2,"Office","F",2.2],
["Office","R",-1.5,"West Room","F",-2.2],["Office","R",1.5,"East Room","B",-2.2],
["West Room","R",.8,"West Gate","L",.8],["East Room","R",.8,"East Gate","L",.8]];
const doors={};const addDoor=(n,s,o)=>{(doors[n]??={L:[],R:[],B:[],F:[]})[s].push(o);};
const dp=(n,s,o)=>{const {x,z}=at[n];return s==="L"?{x:x-RW/2,z:z+o}:s==="R"?{x:x+RW/2,z:z+o}:s==="B"?{x:x+o,z:z-RD/2}:{x:x+o,z:z+RD/2};};
ROUTES.forEach(([a,sa,oa,b,sb,ob])=>{addDoor(a,sa,oa);addDoor(b,sb,ob);});
addDoor("West Gate","R",.8);addDoor("East Gate","R",.8);

T.corr=tex((g,s)=>{noise(g,s,"#666c72",.05,2500);g.fillStyle="rgba(255,206,64,.75)";g.fillRect(0,s*.06,s,3);g.fillRect(0,s*.94-3,s,3);
 g.fillStyle="rgba(0,0,0,.18)";g.fillRect(0,s-2,s,2);},[1,1]);
const cwall=M(0x3d5247,{roughness:.6}),ccap=M(0xc9cdc4,{roughness:.5}),corrLights=[];
function seg(p,q,ext0,ext1){const dx=q.x-p.x,dz=q.z-p.z,L=Math.hypot(dx,dz),ux=dx/L,uz=dz/L,len=L+ext0+ext1,c={x:p.x-ux*ext0+ux*len/2,z:p.z-uz*ext0+uz*len/2};
 const g=new THREE.Group();g.position.set(c.x,0,c.z);g.rotation.y=Math.atan2(dx,dz);scene.add(g);
 const t=T.corr.clone();t.needsUpdate=true;t.repeat.set(1,len/2.2);t.rotation=Math.PI/2;
 const f=new THREE.Mesh(new THREE.BoxGeometry(W,.12,len),M(0xffffff,{map:t,roughness:.55}));f.position.y=-.06;f.receiveShadow=true;g.add(f);return len;}
function wallLine(pts){for(let i=0;i<pts.length-1;i++){const p=pts[i],q=pts[i+1],dx=q.x-p.x,dz=q.z-p.z,L=Math.hypot(dx,dz);
 const g=new THREE.Group();g.position.set((p.x+q.x)/2,0,(p.z+q.z)/2);g.rotation.y=Math.atan2(dx,dz);scene.add(g);
 const e0=i>0?.08:0,e1=i<pts.length-2?.08:0;box(.16,.9,L+e0+e1,cwall,0,.45,(e1-e0)/2,g);box(.24,.06,L+e0+e1,ccap,0,.93,(e1-e0)/2,g);}}
function corridor(P){const n=P.length;
 const N=i=>{const a=P[i],b=P[i+1],L=Math.hypot(b.x-a.x,b.z-a.z);return{x:-(b.z-a.z)/L,z:(b.x-a.x)/L};};
 const off=s=>P.map((p,i)=>{const k=i===0?N(0):i===n-1?N(n-2):{x:N(i-1).x+N(i).x,z:N(i-1).z+N(i).z};return{x:p.x+k.x*s*W/2,z:p.z+k.z*s*W/2};});
 let best=0,bi=0;for(let i=0;i<n-1;i++){const l=seg(P[i],P[i+1],i>0?W/2:0,i<n-2?W/2:0);if(l>best){best=l;bi=i;}}
 wallLine(off(1));wallLine(off(-1));
 const m={x:(P[bi].x+P[bi+1].x)/2,z:(P[bi].z+P[bi+1].z)/2},lamp=new THREE.PointLight(0xfff2cc,6,7,2);lamp.position.set(m.x,1.7,m.z);scene.add(lamp);corrLights.push(lamp);}
ROUTES.forEach(([a,sa,oa,b,sb,ob])=>{const A=dp(a,sa,oa),B=dp(b,sb,ob),vA=sa==="B"||sa==="F";
 const P=(Math.abs(A.x-B.x)<.01||Math.abs(A.z-B.z)<.01)?[A,B]:[A,vA?{x:A.x,z:B.z}:{x:B.x,z:A.z},B];corridor(P);});
// ---------- the ONE one-way passage (rules: Yard -> Office for the player; no move leads back, guards may use it both ways):
// three floor chevrons, hazard yellow like the corridor stripes, point the only way a player can go
{const A=dp("Yard","B",2.2),B=dp("Office","F",2.2),dx=B.x-A.x,dz=B.z-A.z;
 const sh=new THREE.Shape();[[-.6,-.12],[0,.38],[.6,-.12],[.6,-.42],[0,.08],[-.6,-.42]].forEach(([x,y],i)=>i?sh.lineTo(x,y):sh.moveTo(x,y));
 const geo=new THREE.ShapeGeometry(sh),mat=M(0xffce40,{emissive:0x6b5210,roughness:.6,side:THREE.DoubleSide});
 for(const t of [.3,.5,.7]){const c=new THREE.Mesh(geo,mat);c.rotation.order="YXZ";c.rotation.set(Math.PI/2,Math.atan2(dx,dz),0);
  c.position.set(A.x+dx*t,.012,A.z+dz*t);scene.add(c);}}

// ---------- rooms (dollhouse: back + side walls, front cut to a low lip) with doorways
const labels=[],roomLights=[],wallMats=[];
const jamb=M(0x232b33,{metalness:.5,roughness:.4});
function sideWall(g,s,gaps,mat,h,th){const along=s==="B"||s==="F",half=(along?RW:RD)/2+(along?.15:0),pos=s==="L"?-RW/2:s==="R"?RW/2:s==="B"?-RD/2:RD/2;
 const cuts=gaps.map(o=>[o-DW/2,o+DW/2]).sort((a,b)=>a[0]-b[0]);let u=-half;const pieces=[];
 cuts.forEach(([a,b])=>{if(a>u)pieces.push([u,a]);u=b;});if(u<half)pieces.push([u,half]);
 const put=(u0,u1,y0,y1,m)=>{const c=(u0+u1)/2,l=u1-u0,hh=y1-y0;along?box(l,hh,th,m,c,y0+hh/2,pos,g):box(th,hh,l,m,pos,y0+hh/2,c,g);};
 pieces.forEach(([a,b])=>put(a,b,0,h,mat));
 cuts.forEach(([a,b])=>{if(h>1){put(a,b,DH,h,mat);put(a-.04,a+.08,0,DH,jamb);put(b-.08,b+.04,0,DH,jamb);put(a,b,DH-.08,DH,jamb);}
  const c=(a+b)/2;along?box(DW,.03,.5,jamb,c,.015,pos,g):box(.5,.03,DW,jamb,pos,.015,c,g);});}
ROOMS.forEach(([n,,,k])=>{const {x,z}=at[n];const g=new THREE.Group();g.position.set(x,0,z);scene.add(g);const D=doors[n]||{L:[],R:[],B:[],F:[]};
 const fl=new THREE.Mesh(new THREE.BoxGeometry(RW,.2,RD),M(0xffffff,{map:FL[k]}));fl.position.y=-.1;fl.receiveShadow=true;g.add(fl);
 const wt=T.wall.clone();wt.needsUpdate=true;const wm=M(0xffffff,{map:wt}),wm2=M(0xffffff,{map:wt,color:0xd8dbd6});wallMats.push(wm,wm2);
 sideWall(g,"B",D.B,wm,H,.25);sideWall(g,"L",D.L,wm2,H,.25);sideWall(g,"R",D.R,wm2,H,.25);sideWall(g,"F",D.F,dark,.35,.25);
 box(1.2,.5,.08,M(0x1a2430,{emissive:0x0a1520}),-.6,H-.7,-RD/2+.15,g); // wall vent/sign
 const l=new THREE.PointLight(0xfff0d0,18,11,2);roomLights.push(l);l.position.set(0,H+.6,.5);g.add(l);
 props(k,g);labels.push([n,new THREE.Vector3(x-RW/2+1.6,H+.4,z-RD/2)]);});

function props(k,g){
 if(k==="cell"){box(3,.5,1.4,M(0x7d8a96),-2.2,.45,-2.1,g);box(2.8,.25,1.2,M(0xe6e2d6),-2.2,.8,-2.1,g);box(.8,.18,1,M(0xffffff),-3.2,1,-2.1,g);
  box(3,.12,1.4,M(0x7d8a96),-2.2,1.7,-2.1,g);box(2.8,.2,1.2,M(0xd8d2c4),-2.2,1.86,-2.1,g);for(const sx of[-3.6,-.8])cyl(.06,2,steel,sx,1,-1.5,g);
  cyl(.35,.5,M(0xf0f0f0,{roughness:.3}),3.2,.25,.9,g);box(.25,.5,.7,M(0xf0f0f0,{roughness:.3}),3.72,.6,.9,g);
  for(let i=0;i<14;i++){const bx=-RW/2+.4+i*.55;if(bx>.75&&bx<3.25)continue;cyl(.05,H,steel,bx,H/2,RD/2-.2,g);}box(RW,.12,.12,steel,0,H-.05,RD/2-.2,g);
  const door=new THREE.Group();door.position.set(.8,0,RD/2-.2);door.rotation.y=-1.1;g.add(door);for(let i=0;i<5;i++)cyl(.05,H-.2,steel,.2+i*.45,(H-.2)/2,0,door);box(2.2,.1,.1,steel,1.1,H-.25,0,door);box(2.2,.1,.1,steel,1.1,.15,0,door);}
 if(k==="hall"){box(5,.08,.5,M(0xd9c24a),0,.03,1.6,g);for(const sx of[-2,2])box(.6,.8,.6,M(0x55606a),sx,.4,-2.3,g);}
 if(k==="kitchen"){box(4.8,1,1,steel,1.2,.5,-2.3,g);for(let i=0;i<3;i++)cyl(.35,.4,M(0x8a959e,{metalness:.5,roughness:.4}),-.4+i*1.6,1.2,-2.3,g);
  box(4,.12,1.6,steel,0,.85,.8,g);for(const sx of[-1.6,1.6])box(.1,.8,1.4,steel,sx,.4,.8,g);box(4,.1,.4,steel,0,.45,-.3,g);box(4,.1,.4,steel,0,.45,1.9,g);}
 if(k==="engine"){const bm=M(0x5f6b52,{metalness:.4,roughness:.5});cyl(1,2.2,bm,-2.4,1.1,-1.6,g);cyl(.8,1.8,bm,2.4,.9,-1.8,g);
  cyl(.18,4.4,M(0xa36a3a,{metalness:.5,roughness:.4}),0,2,-2.3,g,0,Math.PI/2);cyl(.14,1.6,M(0xa36a3a,{metalness:.5}),-1.4,1.3,-2.3,g);
  box(.9,1.2,.6,M(0x39424a),-3.1,.6,1.8,g);}
 if(k==="office"){box(3,.12,1.3,M(0x6a5038),-.6,.95,-1,g);for(const sx of[-1.9,.7])box(.12,.9,1.1,M(0x4d3a28),sx,.45,-1,g);
  box(1.1,.7,.08,M(0x111a22,{emissive:0x0f3a35}),-.6,1.4,-1.4,g);box(.7,.08,.7,M(0x22282e),-.6,.55,.1,g);box(.7,.7,.08,M(0x22282e),-.6,.9,.42,g);
  box(.9,1.8,.7,M(0x6f7882,{metalness:.3}),-3.3,.9,-2.4,g);box(.9,1.8,.7,M(0x6f7882,{metalness:.3}),-2.3,.9,-2.4,g);}
 if(k==="yard"){for(let i=0;i<9;i++){const fx=-RW/2+.3+i*.92;if(fx>.9&&fx<3.5)continue;cyl(.05,2.2,steel,fx,1.1,-RD/2+.4,g);}
  const net=new THREE.Mesh(new THREE.PlaneGeometry(4.6,2,18,8),M(0xc5ccd2,{wireframe:true,transparent:true,opacity:.35}));net.position.set(-1.4,1.1,-RD/2+.4);g.add(net);
  const ball=new THREE.Mesh(new THREE.SphereGeometry(.28,24,16),M(0xd2602e));ball.position.set(2.6,.28,1.4);ball.castShadow=true;g.add(ball);
  cyl(.1,2.6,steel,-3,1.3,-1.2,g);box(1.2,.8,.08,M(0xf2f2f2),-3,2.6,-1.1,g);}
 if(k==="gate"){// the right wall doorway IS the exit: open sliding gate + green header
  const fr=M(0x1b2a22,{metalness:.4,roughness:.5});box(.35,H,.35,fr,RW/2,H/2,.8-DW/2-.15,g);box(.35,H,.35,fr,RW/2,H/2,.8+DW/2+.15,g);
  const glow=new THREE.Mesh(new THREE.BoxGeometry(.14,.14,DW+.6),M(0x3ddc84,{emissive:0x3ddc84,emissiveIntensity:2}));glow.position.set(RW/2-.1,DH+.15,.8);g.add(glow);
  const slide=new THREE.Group();slide.position.set(RW/2+.35,0,-1.6);g.add(slide);for(let i=0;i<7;i++)cyl(.05,2.1,steel,0,1.05,-.9+i*.3,slide);box(.08,.1,2,steel,0,2.05,0,slide);box(.08,.1,2,steel,0,.1,0,slide);
  const gl=new THREE.PointLight(0x3ddc84,14,8,2);gl.position.set(RW/2-1.2,1.6,.8);g.add(gl);
  const pad=new THREE.Mesh(new THREE.BoxGeometry(2.4,.04,DW),M(0x3ddc84,{emissive:0x3ddc84,emissiveIntensity:.5,transparent:true,opacity:.6}));pad.position.set(RW/2-1.3,.02,.8);g.add(pad);
  box(.9,.4,.06,M(0x0f1f17,{emissive:0x3ddc84,emissiveIntensity:.25}),0,H-.7,-RD/2+.15,g);
  const road=new THREE.Group();road.position.set(RW/2+3,0,.8);g.add(road);box(6,.1,3,M(0x2b3036,{roughness:.9}),0,-.08,0,road);
  for(let i=0;i<3;i++)box(1,.02,.12,M(0x3ddc84,{emissive:0x3ddc84,emissiveIntensity:.8}),-2+i*2,0,0,road);}
}

function person({skin=0xc89a74,shirt,pants,hair=0x2a1d14,cap=null,vest=null}){
 const g=new THREE.Group();const S=M(skin,{roughness:.6}),C=M(shirt,{roughness:.8}),P=M(pants,{roughness:.85}),B=M(0x1a1a1a);
 const cap3=(r,h,m,x,y,z,rz=0)=>{const o=new THREE.Mesh(new THREE.CapsuleGeometry(r,h,6,12),m);o.position.set(x,y,z);o.rotation.z=rz;o.castShadow=true;g.add(o);return o;};
 cap3(.13,.55,P,-.14,.42,0);cap3(.13,.55,P,.14,.42,0);
 box(.2,.1,.32,B,-.14,.05,.06,g);box(.2,.1,.32,B,.14,.05,.06,g);
 cap3(.27,.42,C,0,1.05,0);if(vest)box(.5,.4,.36,M(vest),0,1.1,0,g);
 cap3(.09,.5,C,-.38,1.05,0,.12);cap3(.09,.5,C,.38,1.05,0,-.12);
 const hd=new THREE.Mesh(new THREE.SphereGeometry(.2,24,18),S);hd.position.y=1.62;hd.castShadow=true;g.add(hd);
 const hr=new THREE.Mesh(new THREE.SphereGeometry(.21,24,18,0,Math.PI*2,0,Math.PI/2.1),M(hair));hr.position.y=1.65;g.add(hr);
 if(cap){const cm=M(cap);cyl(.22,.12,cm,0,1.79,0,g);box(.3,.03,.18,cm,0,1.74,.2,g);}
 for(const sx of[-.07,.07]){const e=new THREE.Mesh(new THREE.SphereGeometry(.025,8,8),B);e.position.set(sx,1.65,.18);g.add(e);}
 g.scale.setScalar(1.9);return g;}

const hemi=new THREE.HemisphereLight(0xbfd4ff,0x1a1410,.55);scene.add(hemi);
const sun=new THREE.DirectionalLight(0xfff1dc,1.4);sun.position.set(-18,40,26);sun.castShadow=true;sun.shadow.mapSize.set(innerWidth<=640?1024:2048,innerWidth<=640?1024:2048);
Object.assign(sun.shadow.camera,{left:-35,right:35,top:25,bottom:-25,near:1,far:120});sun.shadow.bias=-.0004;sun.shadow.radius=4;scene.add(sun);

const THEMES={
 night:{bg:0x070b10,hemi:[0xbfd4ff,0x1a1410,.55],sun:[0xfff1dc,1.4],lamp:[0xfff0d0,18],wall:[0xffffff,0xd8dbd6],exp:1.25},
 day:{bg:0xdfe8ee,hemi:[0xffffff,0x8a7f6a,1.3],sun:[0xfff3dc,2.6],lamp:[0xfff0d0,4],wall:[0xffffff,0xeceee8],exp:1.15},
 frost:{bg:0x0b1620,hemi:[0xd6f3ff,0x203040,.9],sun:[0xe8f8ff,1.9],lamp:[0x9ee8ff,12],wall:[0xe6f4ff,0xcfe4f2],exp:1.2}};
let themeName="night",alertLevel=0;
const alertTint=new THREE.Color(0xff683c);
function setAlert(level){alertLevel=level;sun.color.setHex(THEMES[themeName].sun[0]).lerp(alertTint,alertLevel*.08);}
function theme(n){const t=THEMES[n];if(!t)return;themeName=n;scene.background.setHex(t.bg);if(scene.fog)scene.fog.color.setHex(t.bg);
 hemi.color.setHex(t.hemi[0]);hemi.groundColor.setHex(t.hemi[1]);hemi.intensity=t.hemi[2];setAlert(alertLevel);sun.intensity=t.sun[1];
 roomLights.forEach(l=>{l.color.setHex(t.lamp[0]);l.intensity=t.lamp[1];});corrLights.forEach(l=>{l.color.setHex(t.lamp[0]);l.intensity=t.lamp[1]/3;});wallMats.forEach((m,i)=>m.color.setHex(t.wall[i%2]));renderer.toneMappingExposure=t.exp;}

// ---------- people: 'you' + guard slots 0..3 (G1, G2, G3, G1b)
const people={};
const OFF={you:[-2.2,1],0:[2.4,1.2],1:[2.4,-.9],2:[-.2,-1],3:[.2,2]};
const RING={you:0xff9f1c,0:0xff6b6b,1:0xb18cff,2:0x3fb6ff,3:0xe86bd6};
const LOOK={
 you:{shirt:0xff8a1c,pants:0xf07a10,skin:0xb98762},
 0:{shirt:0x8c3b3b,pants:0x2b2f3a,cap:0x2b2f3a,vest:0xd85a5a,skin:0x8d5f42},
 1:{shirt:0x6d5a9e,pants:0x2b2f3a,cap:0x2b2f3a,vest:0x8a74c8,skin:0xd2a07c},
 2:{shirt:0x2d6c99,pants:0x2b2f3a,cap:0x2b2f3a,vest:0x3fa4e6,skin:0xe0b38e,hair:0x6b4a2a},
 3:{shirt:0x8a3b7e,pants:0x2b2f3a,cap:0x2b2f3a,vest:0xe86bd6,skin:0xc89a74}};
for(const k of Object.keys(LOOK)){const p=person(LOOK[k]);scene.add(p);
 const r=new THREE.Mesh(new THREE.RingGeometry(.55,.72,40),new THREE.MeshBasicMaterial({color:RING[k],transparent:true,opacity:.9}));r.rotation.x=-Math.PI/2;r.position.y=.03;p.add(r);
 people[k]={p,ring:r,room:null,tw:null};}
function placeAt(k,room){const a=at[room];if(!a)return;const q=people[k],o=OFF[k];q.room=room;q.p.position.x=a.x+o[0];q.p.position.z=a.z+o[1];}
// pos = {you:roomName, 0:roomName|null, ...}; snaps, cancels walks
function setPeople(pos){for(const k of Object.keys(people)){if(!(k in pos))continue;const q=people[k];
 if(q.tw){const w=q.tw;q.tw=null;w.done();}
 if(pos[k]==null||!at[pos[k]]){q.p.visible=false;q.room=null;}else{q.p.visible=true;placeAt(k,pos[k]);}}}
function walk(k,room,ms){const q=people[k],a=at[room];
 return new Promise(res=>{if(!a){res();return;}
  if(RM||ms<=0||!q.p.visible||q.room===room){q.p.visible=true;placeAt(k,room);res();return;}
  if(q.tw){const w=q.tw;q.tw=null;w.done();}
  const o=OFF[k],x0=q.p.position.x,z0=q.p.position.z,x1=a.x+o[0],z1=a.z+o[1];
  q.room=room;q.p.rotation.y=Math.atan2(x1-x0,z1-z0);
  q.tw={t0:performance.now(),ms,x0,z0,x1,z1,done(){q.p.position.x=x1;q.p.position.z=z1;res();}};});}

// ---------- legal moves: glowing floor outlines
const legalM={};
function legalMesh(n){if(legalM[n])return legalM[n];const {x,z}=at[n];const s=new THREE.Shape();const w=RW/2-.35,d=RD/2-.35;s.moveTo(-w,-d);s.lineTo(w,-d);s.lineTo(w,d);s.lineTo(-w,d);s.lineTo(-w,-d);
 const h=new THREE.Path();const w2=w-.12,d2=d-.12;h.moveTo(-w2,-d2);h.lineTo(-w2,d2);h.lineTo(w2,d2);h.lineTo(w2,-d2);h.lineTo(-w2,-d2);s.holes.push(h);
 const m=new THREE.Mesh(new THREE.ShapeGeometry(s),new THREE.MeshBasicMaterial({color:0x46d9c4,transparent:true}));m.rotation.x=-Math.PI/2;m.position.set(x,.03,z);m.visible=false;scene.add(m);return legalM[n]=m;}
function setLegal(names){for(const n of Object.keys(legalM))legalM[n].visible=false;for(const n of names)if(at[n])legalMesh(n).visible=true;}

// ---------- planned-path arrows (shown guards)
let arrows=[];const mids={};
function setArrows(list){arrows.forEach(o=>{scene.remove(o);o.traverse(c=>{c.geometry&&c.geometry.dispose();c.material&&c.material.dispose();});});arrows=[];for(const k in mids)delete mids[k];
 for(const {key,to,id=key,dashed=false,color,opacity=1} of list){const q=people[key],t=at[to];if(!q||!t||!q.p.visible)continue;
  const a0=new THREE.Vector3(q.p.position.x,.4,q.p.position.z),a1=new THREE.Vector3(t.x+OFF[key][0]*.15,.4,t.z+OFF[key][1]*.15);
  if(a0.distanceTo(a1)<2.5){a0.x-=1.2;a1.x+=1.2;}
  const c=new THREE.QuadraticBezierCurve3(a0,new THREE.Vector3((a0.x+a1.x)/2,3.2+a0.distanceTo(a1)*.1,(a0.z+a1.z)/2),a1);
  const g=new THREE.Group();const col=color??(dashed?0x54d6c9:0xb18cff);
  if(dashed){
   const line=new THREE.Line(new THREE.BufferGeometry().setFromPoints(c.getPoints(24)),new THREE.LineDashedMaterial({color:col,opacity,transparent:opacity<1,dashSize:.65,gapSize:.4}));
   line.computeLineDistances();g.add(line);
  }else g.add(new THREE.Mesh(new THREE.TubeGeometry(c,40,.1,8),new THREE.MeshBasicMaterial({color:col})));
  const cone=new THREE.Mesh(new THREE.ConeGeometry(.32,.7,16),new THREE.MeshBasicMaterial({color:col,opacity,transparent:opacity<1}));cone.position.copy(a1);
  cone.quaternion.setFromUnitVectors(new THREE.Vector3(0,1,0),c.getTangent(1).normalize());g.add(cone);scene.add(g);arrows.push(g);
  mids[id]=c.getPoint(.5).add(new THREE.Vector3(0,.6,0));}}

// ---------- HTML overlay anchored to 3D points (labels, tags, bubbles, odds)
const ov=document.createElement("div");ov.id="ov";document.body.appendChild(ov);const tags=[];
function track(el,fn){ov.appendChild(el);tags.push([el,fn]);}
const reckoner=host.ownerDocument.getElementById("reckoner");
track(reckoner,()=>gearPoint);
function focusGear(on){
 if(on&&!thinking){savedView.p.copy(cam.position);savedView.t.copy(ctl.target);back=0;}
 if(!on&&thinking&&!RM){cam.position.copy(savedView.p);ctl.target.copy(savedView.t);cam.zoom=baseZoom;cam.updateProjectionMatrix();}
 thinking=on;reckoner.hidden=!on;ctl.enabled=!on;
}
const gateBadges=new Map();
for(const side of ["West","East"]){
 const badge=document.createElement("span");badge.className="gate-badge";badge.textContent="Locked";
 const exit=at[side+" Room"];
 track(badge,()=>new THREE.Vector3(exit.x+SX/2,2.6,exit.z+.8));gateBadges.set(side,badge);
}
// the one-way chute gets a badge in the same style as the gate's "Locked" (text, so the direction reads at any camera angle)
{const A=dp("Yard","B",2.2),B=dp("Office","F",2.2),b=document.createElement("span");b.className="gate-badge oneway";
 b.textContent="One way to Office";b.title="Yard to Office only: no door leads back from the Office to the Yard";
 track(b,()=>new THREE.Vector3((A.x+B.x)/2,2.6,(A.z+B.z)/2));}
function setGates(room,opening){
 for(const [side,badge] of gateBadges){
  const open=room===side+" Room"&&(opening===true||opening===1);
  badge.dataset.open=String(open);badge.textContent=open?"Open":"Locked";
  badge.title=side+" Gate: "+badge.textContent.toLowerCase();
 }
}
function untrack(el){const i=tags.findIndex(t=>t[0]===el);if(i>=0)tags.splice(i,1);el.remove();}
labels.forEach(([n,v])=>{const d=document.createElement("div");d.className="lbl";d.textContent=n;track(d,()=>v);});
const head=k=>people[k].p.visible?people[k].p.position.clone().add(new THREE.Vector3(0,4.1,0)):null;
function place(){const w=innerWidth,h=innerHeight;for(const [d,fn] of tags){const v=fn();if(!v||d.hidden){d.style.visibility="hidden";continue;}
 const p=v.clone().project(cam);d.style.visibility="visible";d.style.left=(p.x*.5+.5)*w+"px";d.style.top=(-p.y*.5+.5)*h+"px";}}
function resize(){renderer.setSize(innerWidth,innerHeight);cam.aspect=innerWidth/innerHeight;
 cam.fov=cam.aspect<1.6?35:28.5;baseZoom=cam.aspect<1.6?Math.max(.3,cam.aspect/1.6):1;cam.zoom=baseZoom;cam.updateProjectionMatrix();place();}
addEventListener("resize",resize);resize();

function setBackdrop(on){BG=on;ctl.enabled=!thinking;ov.style.display=on?"none":"";
 if(on){ctl.autoRotate=!RM;idle=0;}else{ctl.autoRotate=false;back=1;}}
setBackdrop(true);
// sample positions behind the Start screen
setPeople({you:"Engine Room",0:"East Room",1:"Engine Room",2:"Yard",3:null});

const clock=new THREE.Clock();
let lastFrame=0;
renderer.setAnimationLoop(()=>{const now=performance.now();
 if(document.hidden||((BG||thinking)&&now-lastFrame<1000/30-1))return;
 const frameMs=now-lastFrame;lastFrame=now;
 const t=clock.getElapsedTime();
 if(!BG&&!RM){
   const zoom=thinking?baseZoom*1.6:baseZoom;
   if(thinking||Math.abs(cam.zoom-zoom)>.001){
     const blend=1-Math.exp(-frameMs/140);
     cam.position.lerp(thinking?gearCamera:HOME.p,blend);
     ctl.target.lerp(thinking?gearPoint:HOME.t,blend);
     cam.zoom+=(zoom-cam.zoom)*blend;
     cam.updateProjectionMatrix();
   }
 }
 if(back){cam.position.lerp(HOME.p,.08);ctl.target.lerp(HOME.t,.08);if(cam.position.distanceTo(HOME.p)<.05)back=0;}
 if(BG&&!RM&&idle>0&&now-idle>4000){ctl.autoRotate=true;idle=0;}
 if(ctl.autoRotate){const a=ctl.getAzimuthalAngle();if(a>.6)ctl.autoRotateSpeed=Math.abs(ctl.autoRotateSpeed);if(a<-.6)ctl.autoRotateSpeed=-Math.abs(ctl.autoRotateSpeed);}
 for(const k in people){const q=people[k];if(q.tw){const w=q.tw,f=Math.min(1,(now-w.t0)/w.ms),e=f<.5?2*f*f:1-Math.pow(-2*f+2,2)/2;
   q.p.position.x=w.x0+(w.x1-w.x0)*e;q.p.position.z=w.z0+(w.z1-w.z0)*e;if(f>=1){q.tw=null;w.done();}}}
 ctl.update();place();
 if(!RM)for(const k in people)if(people[k].p.visible)people[k].p.position.y=Math.abs(Math.sin(t*2+(+k||0)))*.04;
 const pulse=RM?.85:.75+.25*Math.sin(t*3);for(const n in legalM)if(legalM[n].visible)legalM[n].material.opacity=pulse;
 renderer.render(scene,cam);});

const roomAnchor = n => at[n] ? new THREE.Vector3(at[n].x, 2.8, at[n].z) : null;
return {roomAnchor,setTheme:theme,setBackdrop,focusGear,resetView,setGates,setAlert,setPeople,walk,setLegal,setArrows,track,untrack,head,arrowMid:k=>mids[k]||null,hasRoom:n=>!!at[n]};
}
