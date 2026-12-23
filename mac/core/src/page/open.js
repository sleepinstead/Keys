// The browser extension opens this page when it wants Keys: pass that on to the app.
const open = () => {
  const what = location.hash.slice(1);
  if (what) history.replaceState(null, '', '/');
  void fetch('/native/open', { method: 'POST', headers: { 'x-keys-request': '1' }, body: what }).catch(() => {});
};
addEventListener('hashchange', () => { if (location.hash) open(); });
document.addEventListener('visibilitychange', () => { if (!document.hidden) open(); });
open();
