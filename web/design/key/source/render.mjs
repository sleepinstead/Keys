// Renders the glass key, centred on a transparent 1024 px square.
//   npm i --no-save playwright-core
//   CHROME="/path/to/Chrome" node render.mjs [names|all] [samples] [out folder]
// Angles are in scenes.mjs (spin, pitch, roll in degrees). More samples, less grain.
import fs from 'node:fs';
import { chromium } from 'playwright-core';
import scenes from './scenes.mjs';
const [names = 'all', samples = '400', out = '..'] = process.argv.slice(2);
const here = (f) => new URL(f, import.meta.url);
const centre = async(u)=>{const im=new Image();im.src=u;await im.decode();const S=im.width,c=document.createElement('canvas');c.width=c.height=S;const x=c.getContext('2d');x.drawImage(im,0,0);const d=x.getImageData(0,0,S,S).data;let a=S,b=0,e=S,g=0;for(let j=0;j<S;j++)for(let i=0;i<S;i++)if(d[(j*S+i)*4+3]>2){a=Math.min(a,i);b=Math.max(b,i);e=Math.min(e,j);g=Math.max(g,j);}
 const o=document.createElement('canvas');o.width=o.height=1024;const y=o.getContext('2d');y.imageSmoothingQuality='high';const k=1024/S*1.06;y.drawImage(im,512-(a+b+1)/2*k,512-(e+g+1)/2*k,S*k,S*k);return[o.toDataURL(),Math.round((b-a)*k),Math.round((g-e)*k),a<=1||e<=1||b>=S-2||g>=S-2];};
const b = await chromium.launch({ executablePath: process.env.CHROME, headless: false, args: ['--headless=new', '--use-angle=metal', '--ignore-gpu-blocklist'] });
fs.mkdirSync(out, { recursive: true });
for (const n of names === 'all' ? Object.keys(scenes) : names.split(',')) {
  const p = await b.newPage();
  await p.setContent(fs.readFileSync(here('rt.html'), 'utf8'));
  await p.evaluate(([t, s]) => { window.TRACE = t; window.SCENES = s; }, [fs.readFileSync(here('trace.glsl'), 'utf8'), scenes]);
  await p.evaluate((n) => window.setup(n, 1200), n);
  for (let i = 0; i < +samples; i += 4) await p.evaluate(() => window.step(4));
  const [png, , , cut] = await p.evaluate(centre, await p.evaluate(() => window.show(1)));
  fs.writeFileSync(`${out}/${n}.png`, Buffer.from(png.split(',')[1], 'base64'));
  console.log(n, cut ? 'is cut off: raise its `half` in scenes.mjs' : 'ok');
  await p.close();
}
await b.close();
