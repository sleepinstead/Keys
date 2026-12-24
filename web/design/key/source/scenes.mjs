// The app icon's glass key, posed. spin: about its own length, pitch: ring leans to (+) or away from you, roll: in the picture plane. Degrees.
export const P={
 'icon':          {spin:0,  pitch:0,   roll:-45, half:1.06},
 'front':         {spin:0,  pitch:0,   roll:0,   half:1.10},
 'front-left':    {spin:-20,pitch:-4,  roll:0,   half:1.10},
 'front-right':   {spin:20, pitch:-4,  roll:0,   half:1.10},
 'turned-left':   {spin:-40,pitch:-10, roll:-14, half:1.08},
 'turned-right':  {spin:40, pitch:-10, roll:14,  half:1.08},
 'edge':          {spin:68, pitch:-8,  roll:-24, half:1.08},
 'back':          {spin:180,pitch:0,   roll:45,  half:1.06},
 'from-above':    {spin:-14,pitch:-42, roll:-42, half:1.0, dist:4.5},
 'from-below':    {spin:-14,pitch:36,  roll:-36, half:1.0, dist:4},
 'towards-you':   {spin:18, pitch:-128,roll:-30, half:.95, dist:3.6},
 'pointing-right':{spin:0,  pitch:0,   roll:90,  half:1.10},
 'inserting':     {spin:28, pitch:34,  roll:66,  half:1.0, dist:4},
 'falling':       {spin:-35,pitch:-30, roll:-118,half:1.08},
};
const mul=(a,b)=>a.map((r)=>b[0].map((_,j)=>r.reduce((s,v,k)=>s+v*b[k][j],0)));
const R=({spin,pitch,roll})=>{const[s,p,r]=[spin,pitch,roll].map(v=>v*Math.PI/180),{sin:S,cos:C}=Math;
 return mul([[C(r),-S(r),0],[S(r),C(r),0],[0,0,1]],mul([[1,0,0],[0,C(p),-S(p)],[0,S(p),C(p)]],[[C(s),0,S(s)],[0,1,0],[-S(s),0,C(s)]]));};
const f=(x)=>x.toFixed(5);
export default Object.fromEntries(Object.entries(P).map(([n,v])=>{const m=R(v),d=v.dist??6.5; // columns of the inverse = rows of m
return [n,`#define STEP .85
#define NEE 0
void camera(vec2 uv,out vec3 ro,out vec3 rd){ro=vec3(${f(v.x??0)},${f(v.y??0)},${f(d)});rd=normalize(vec3(uv*${f(v.half)},-${f(d)}));}
vec3 L1(vec2 q){return vec3(0);}vec3 L2(vec2 q){return vec3(0);}
vec3 base(vec3 d){return vec3(1);}
// front: the icon's studio lights. behind: a pale lit card, dimmer to the sides so the glass keeps its edges
const mat3 K=mat3(${m.map(r=>r.map(f).join(',')).join(',')});
float key(vec3 p){p=vec3(dot(vec3(K[0].x,K[1].x,K[2].x),p),dot(vec3(K[0].y,K[1].y,K[2].y),p),dot(vec3(K[0].z,K[1].z,K[2].z),p))+vec3(.06,-.06,0);
 float rg=length(vec2(length(p.xy-vec2(0,.42))-.325,p.z*.95))-.145;float sh=seg3(p,vec3(0,.05,0),vec3(0,-.84,0))-.145;float t1=seg3(p,vec3(.16,-.80,0),vec3(.36,-.80,0))-.118;float t2=seg3(p,vec3(.16,-.46,0),vec3(.31,-.46,0))-.118;return smin(smin(rg,sh,.12),min(t1,t2),.10);}
vec3 env(vec3 d){vec3 c=mix(vec3(.34,.36,.40),vec3(.80,.83,.87),smoothstep(-.6,.9,d.y));
 if(d.z>.02){vec2 q=d.xy/d.z;c+=vec3(1.,.98,.95)*11.*smoothstep(.10,-.10,box2(rot(.35)*(q-vec2(-.95,1.05)),vec2(.95,.6),.2))+vec3(1.,.99,.97)*12.*smoothstep(.05,-.05,box2(q-vec2(-1.25,-.35),vec2(.17,1.15),.12))+vec3(.93,.97,1.)*9.*smoothstep(.05,-.05,box2(q-vec2(1.75,.1),vec2(.13,1.5),.1));}
 else{float s=(gp.z+.75)/max(-d.z,.12);vec2 q=gp.xy+d.xy*s;
  float sh=smoothstep(-.12,.34,key(vec3(q+vec2(-.20,.24),0)));      // the key's own soft shadow on the card
  float gl=smoothstep(.22,-.10,abs(key(vec3(q+vec2(-.12,.15),0))+.02)); // light gathered by the glass
  vec3 w=mix(vec3(.52,.70,.92),vec3(1.16,1.15,1.12),sh)+vec3(.10,.22,.28)*gl;
  w*=mix(.80,1.10,smoothstep(-1.2,1.1,q.y-q.x*.5));
  c=mix(c,w,smoothstep(.0,.35,-d.z));}
 return c;}
float map(vec3 p,out int id){id=1;return key(p);}
M material(int id,vec3 p){M m=mat(vec3(1),.0);m.glass=1.;m.ab=vec3(9.6,2.35,.42);return m;}`];}));
