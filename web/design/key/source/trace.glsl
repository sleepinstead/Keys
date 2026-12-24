#version 300 es
precision highp float;precision highp int;
uniform float R;uniform uint F;out vec4 o;
uint s0;vec3 gp;float gd;
uint pcg(){s0=s0*747796405u+2891336453u;uint w=((s0>>((s0>>28u)+4u))^s0)*277803737u;return (w>>22u)^w;}
float rnd(){return float(pcg())/4294967296.;}
const float PI=3.14159265;
struct M{vec3 c;float rough;float metal;float coat;vec3 e;float glass;vec3 ab;};
M mat(vec3 c,float r){return M(c,r,0.,0.,vec3(0),0.,vec3(0));}
mat2 rot(float a){float c=cos(a),s=sin(a);return mat2(c,-s,s,c);}
float smin(float a,float b,float k){float h=max(k-abs(a-b),0.)/k;return min(a,b)-h*h*k*.25;}
float smax(float a,float b,float k){return -smin(-a,-b,k);}
float box2(vec2 p,vec2 b,float r){vec2 q=abs(p)-b+r;return length(max(q,0.))+min(max(q.x,q.y),0.)-r;}
float box3(vec3 p,vec3 b,float r){vec3 q=abs(p)-b+r;return length(max(q,0.))+min(max(q.x,max(q.y,q.z)),0.)-r;}
float seg(vec2 p,vec2 a,vec2 b){vec2 q=p-a,d=b-a;return length(q-d*clamp(dot(q,d)/dot(d,d),0.,1.));}
float seg3(vec3 p,vec3 a,vec3 b){vec3 q=p-a,d=b-a;return length(q-d*clamp(dot(q,d)/dot(d,d),0.,1.));}
float ext(float d,float z,float h,float r){vec2 w=vec2(d+r,abs(z)-h+r);return min(max(w.x,w.y),0.)+length(max(w,0.))-r;}
float trap(vec2 p,float r1,float r2,float he){vec2 k1=vec2(r2,he),k2=vec2(r2-r1,2.*he);p.x=abs(p.x);vec2 ca=vec2(p.x-min(p.x,(p.y<0.)?r1:r2),abs(p.y)-he);vec2 cb=p-k1+k2*clamp(dot(k1-p,k2)/dot(k2,k2),0.,1.);float s=(cb.x<0.&&ca.y<0.)?-1.:1.;return s*sqrt(min(dot(ca,ca),dot(cb,cb)));}
// a keyhole: round head, flared skirt. About 1 tall
float hole(vec2 p){return smin(length(p-vec2(0,.2))-.25,trap(p-vec2(0,-.16),.24,.1,.26)-.03,.05);}
float map(vec3 p,out int id);
M material(int id,vec3 p);
vec3 env(vec3 d);
void camera(vec2 uv,out vec3 ro,out vec3 rd);
//SCENE
#ifndef NB
#define NB 18
#endif
float m1(vec3 p){int i;return map(p,i);}
vec3 nrm(vec3 p){vec2 e=vec2(1,-1)*.0006;return normalize(e.xyy*m1(p+e.xyy)+e.yyx*m1(p+e.yyx)+e.yxy*m1(p+e.yxy)+e.xxx*m1(p+e.xxx));}
vec3 cosd(vec3 n){float a=rnd()*2.*PI,z=rnd()*2.-1.;vec3 v=vec3(sqrt(1.-z*z)*vec2(cos(a),sin(a)),z);return normalize(n+v*.999);}
vec3 ggx(vec3 n,float r){float a=r*r,u=rnd(),ph=rnd()*2.*PI;float ct=sqrt((1.-u)/(1.+(a*a-1.)*u)),st=sqrt(1.-ct*ct);vec3 t=normalize(cross(abs(n.z)<.9?vec3(0,0,1):vec3(1,0,0),n)),b=cross(n,t);return normalize(t*st*cos(ph)+b*st*sin(ph)+n*ct);}
bool hits(vec3 ro,vec3 rd){float t=.002;int id;for(int i=0;i<120;i++){vec3 p=ro+rd*t;float d=map(p,id);if(d<.0004)return true;t+=d*STEP;if(p.z>2.2)return false;}return false;}
void main(){
 s0=uint(gl_FragCoord.x)*1973u+uint(gl_FragCoord.y)*9277u+F*26699u;pcg();s0+=F*7919u;pcg();
 vec2 uv=(gl_FragCoord.xy+vec2(rnd(),rnd()))/R*2.-1.;
 vec3 ro,rd;camera(uv,ro,rd);
 vec3 L=vec3(0),T=vec3(1);float A=0.;gd=0.;float side=1.;bool spec=true;
 for(int b=0;b<NB;b++){
  float t=.001;int id=0;bool hit=false;
  for(int i=0;i<220;i++){float d=map(ro+rd*t,id)*side;if(abs(d)<.00025*(1.+t*.2)){hit=true;break;}t+=d*STEP;if(t>14.)break;}
  if(!hit){if(b==0)break;A=1.;gp=ro;L+=T*env(rd);break;}
  A=1.;
  vec3 p=ro+rd*t;vec3 n=nrm(p);if(side<0.)n=-n;M m=material(id,p);
  if(side<0.){float d1=gd+t;T*=exp(-m.ab*.62*(exp(-gd/.62)-exp(-d1/.62)));gd=d1;}
  L+=T*m.e;
  if(m.glass>.5){
   float eta=side>0.?1./1.45:1.45;vec3 h=m.rough>.01?ggx(n,m.rough):n;float c=clamp(-dot(rd,h),0.,1.);
   float f0=.034;float k=1.-eta*eta*(1.-c*c);float cc=side>0.?c:sqrt(max(k,0.));float fr=k<0.?1.:f0+(1.-f0)*pow(1.-cc,5.);
   float pr=b==0?max(fr,.45):fr;if(pr>=1.||rnd()<pr){T*=fr/pr;rd=reflect(rd,h);ro=p+n*.002;}else{T*=(1.-fr)/(1.-pr);rd=normalize(refract(rd,h,eta));ro=p-n*.002;side=-side;}
   continue;
  }
  float c=clamp(-dot(rd,n),0.,1.);
  if(m.metal>.5){vec3 h=ggx(n,m.rough);rd=reflect(rd,h);if(dot(rd,n)<0.)break;T*=m.c+(1.-m.c)*pow(1.-clamp(dot(rd,h),0.,1.),5.);}
  else{float fr=m.coat*(.04+.96*pow(1.-c,5.));
   if(rnd()<fr){vec3 h=ggx(n,m.rough);rd=reflect(rd,h);if(dot(rd,n)<0.)break;}
   else{T*=m.c;
    if(NEE==1){bool one=rnd()<.7;vec2 h=one?vec2(1.07,.72):vec2(.22,1.56);vec2 v=(vec2(rnd(),rnd())*2.-1.)*h;vec2 q=one?v*rot(.35)+vec2(-.95,1.05):v+vec2(1.75,.1);vec3 l=normalize(vec3(q,1));float cs=dot(n,l);
     if(cs>0.&&l.z>0.){float w=4.*h.x*h.y/pow(1.+dot(q,q),1.5)/(one?.7:.3);vec3 e=(one?L1(q):L2(q))*cs*w/PI;if(e.r>1e-5&&!hits(p+n*.003,l))L+=T*e;}spec=false;ro=p+n*.002;rd=cosd(n);if(b>3){float q=max(T.x,max(T.y,T.z));if(rnd()>q)break;T/=q;}continue;}
    rd=cosd(n);}}
  spec=true;ro=p+n*.002;
  float q=max(T.x,max(T.y,T.z));if(b>3){if(rnd()>q)break;T/=q;}
 }
 if(any(isnan(L))||any(isinf(L)))L=vec3(0);
 o=vec4(min(L,vec3(9)),A);
}
