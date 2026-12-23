// Copies the fonts and logos and turns the Lucide icons the web UI uses into Resources/icons.json
// ({ name: [[path, filled]] }, 24-unit grid), so both apps draw the same outlines.
//   node scripts/assets.mjs      (needs web/node_modules)
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const root = path.resolve(import.meta.dirname, '../..');
const out = path.join(root, 'mac/Sources/KeysUI/Resources');
const lucide = path.join(root, 'web/node_modules/lucide-react/dist/esm');
fs.mkdirSync(out, { recursive: true });
for (const f of ['inter/files/inter', 'geist-mono/files/geist-mono'])
  for (const set of ['latin', 'latin-ext', 'cyrillic', 'cyrillic-ext', 'greek', 'greek-ext', 'vietnamese', 'symbols2']) {
    const src = path.join(root, `web/node_modules/@fontsource-variable/${f}-${set}-wght-normal.woff2`);
    if (fs.existsSync(src)) fs.copyFileSync(src, path.join(out, path.basename(src)));
  }
const index = fs.readFileSync(path.join(lucide, 'lucide-react.mjs'), 'utf8');
const files = {};
for (const m of index.matchAll(/export \{ ([^}]*) \} from '\.\/icons\/([^']+)\.mjs'/g)) for (const n of m[1].matchAll(/default as (\w+)/g)) files[n[1]] = m[2];
const used = new Set();
const walk = (d) => fs.readdirSync(d, { withFileTypes: true }).forEach((e) => {
  const p = path.join(d, e.name);
  if (e.isDirectory()) return walk(p);
  if (!/\.tsx?$/.test(p)) return;
  for (const m of fs.readFileSync(p, 'utf8').matchAll(/import \{([^}]*)\} from 'lucide-react'/g)) for (const n of m[1].split(',')) { const k = n.trim().split(/\s+as\s+/)[0]; if (k && files[k]) used.add(k); }
});
walk(path.join(root, 'web/src'));
const n = (v) => Number(v ?? 0);
const oval = (cx, cy, rx, ry) => `M${cx + rx} ${cy}A${rx} ${ry} 0 1 1 ${cx - rx} ${cy}A${rx} ${ry} 0 1 1 ${cx + rx} ${cy}Z`;
const shape = ([tag, a]) => {
  if (tag === 'path') return a.d;
  if (tag === 'circle') return oval(n(a.cx), n(a.cy), n(a.r), n(a.r));
  if (tag === 'ellipse') return oval(n(a.cx), n(a.cy), n(a.rx), n(a.ry));
  if (tag === 'line') return `M${n(a.x1)} ${n(a.y1)}L${n(a.x2)} ${n(a.y2)}`;
  if (tag === 'rect') {
    const [x, y, w, h] = [n(a.x), n(a.y), n(a.width), n(a.height)], r = Math.min(n(a.rx ?? a.ry), w / 2, h / 2);
    return r ? `M${x + r} ${y}H${x + w - r}A${r} ${r} 0 0 1 ${x + w} ${y + r}V${y + h - r}A${r} ${r} 0 0 1 ${x + w - r} ${y + h}H${x + r}A${r} ${r} 0 0 1 ${x} ${y + h - r}V${y + r}A${r} ${r} 0 0 1 ${x + r} ${y}Z` : `M${x} ${y}H${x + w}V${y + h}H${x}Z`;
  }
  const p = a.points.trim().split(/[\s,]+/);
  return 'M' + p.reduce((s, v, i) => s + (i ? (i % 2 ? ' ' : 'L') : '') + v, '') + (tag === 'polygon' ? 'Z' : '');
};
const icons = {};
for (const k of [...used].sort()) {
  const { __iconData } = await import(pathToFileURL(path.join(lucide, 'icons', `${files[k]}.mjs`)));
  icons[k] = __iconData.node.map((e) => [shape(e), !!e[1].fill && e[1].fill !== 'none']);
}
fs.writeFileSync(path.join(out, 'icons.json'), JSON.stringify(icons));
// The icon chooser's list: [id, label, search words].
const set = fs.readFileSync(path.join(root, 'web/src/components/iconSet.ts'), 'utf8');
const rows = [...set.matchAll(/^  \['(\w+)', '([^']*)', '([^']*)', \w+\],$/gm)].map((m) => [m[1], m[2], m[3]]);
fs.writeFileSync(path.join(out, 'iconset.json'), JSON.stringify(rows));
console.log(Object.keys(icons).length, 'icons,', rows.length, 'in the chooser');
