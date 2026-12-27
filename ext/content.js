// Keys autofill on web pages.
//
// When you focus a login field, this asks Keys (through the extension) for logins saved for this
// site, by name and username only, and offers them under the field. A password reaches the page
// only after a real click (or Enter) on one of them. The same goes for two-factor codes, cards,
// addresses and passkeys. Each embedded frame gets its own copy, which only sees its own site's logins.
// Never on Keys itself.

(() => {
  if (window.origin === 'null') return; // never in sandboxed documents
  const TOP = window.top === window;
  if (document.querySelector('meta[name="application-name"][content="Keys"]')) return;

  // After the extension is reloaded or updated, the copy already in a page is cut off from it.
  // Each copy marks itself; an older one stops reacting the moment a newer one is added.
  const me = {};
  window.__keysAutofill = me;
  const alive = () => {
    try {
      return window.__keysAutofill === me && Boolean(chrome.runtime?.id);
    } catch {
      return false;
    }
  };

  const USERNAME_HINT = /user|e-?mail|login|account|identifier|phone/i;
  const TEXTLIKE = ['text', 'email', 'tel', ''];
  let field = null; // the input the menu belongs to
  let host = null;
  let root = null;
  let menuEl = null;
  let follow = null; // keeps the menu beside its field while open
  let filling = false; // our own focus moves while filling mustn't reopen the menu
  let forced = false; // opened from the right-click menu or the shortcut: any text field will do
  let clicked = null; // the field last right-clicked
  let cache = null; // { at, result }: only an unlocked answer is reused, briefly
  let shownAt = 0; // clicks right after a menu or prompt appears are ignored (a page could time a decoy over it)
  const typed = new WeakMap(); // field → the value the person last typed into it themselves
  const secret = new WeakSet(); // password boxes typed into: still passwords after "Show password" turns them into text
  const keysFilled = new WeakSet(); // fields Keys filled: nothing new to save there
  const fresh = () => performance.now() - shownAt < 450;
  // The person's last click or Tab: the menu opens only for focus they caused, never for a page's own focus() calls.
  let gesture = { at: 0, target: null, tab: false };

  // ------------------------------------------------------------------ fields

  const visible = (el) => {
    if (!el.isConnected) return false;
    const r = el.getBoundingClientRect();
    const s = getComputedStyle(el);
    return r.width > 1 && r.height > 1 && s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
  };
  /** Really on screen: inside the viewport, and no see-through ancestor (a page hiding a field to catch a fill). */
  const onScreen = (el) => {
    if (!visible(el)) return false;
    const r = el.getBoundingClientRect();
    if (r.right <= 0 || r.bottom <= 0 || r.left >= innerWidth || r.top >= innerHeight) return false;
    for (let n = el.parentElement ?? el.getRootNode().host; n; n = n.parentElement ?? n.getRootNode().host) {
      if (Number(getComputedStyle(n).opacity) <= 0.05) return false;
    }
    return true;
  };
  /**
   * Whether the browser itself says an element is fully visible: not covered by anything, not
   * see-through or transformed (IntersectionObserver v2). Clicks on Keys' menu and prompt only count then.
   */
  function watchVisible(el) {
    const state = { visible: false };
    const io = new IntersectionObserver((entries) => (state.visible = entries.at(-1).isVisible), { trackVisibility: true, delay: 100, threshold: [1] });
    io.observe(el);
    state.stop = () => io.disconnect();
    return state;
  }
  const usable = (i) => i instanceof HTMLInputElement && !i.disabled && !i.readOnly && visible(i);
  const typeOf = (i) => (i.getAttribute('type') || 'text').toLowerCase();
  const autoOf = (i) => (i.getAttribute('autocomplete') || '').toLowerCase();

  /** Where to look for a field's partners: its form, or the document (or shadow root) it lives in. */
  const scopeOf = (input) => input.form ?? input.getRootNode();
  const inputsIn = (scope) => [...scope.querySelectorAll('input')].filter(usable);

  /** Card codes and one-time codes are often password boxes too: never filled, never offered for saving. */
  const isCode = (i) =>
    /one-time-code|\bcc-/.test(autoOf(i)) || /(^|[^a-z])(otp|totp|2fa|mfa|cvv|cvc|csc)|(security|verification).?code/i.test(`${i.name} ${i.id}`);
  const isPassword = (i) => i instanceof HTMLInputElement && (typeOf(i) === 'password' || secret.has(i)) && !isCode(i);
  /** A password box someone signs in with, not one they're choosing (sign-up, change password). */
  const isCurrentPassword = (i) => isPassword(i) && !autoOf(i).includes('new-password');
  const passwordsIn = (scope) => inputsIn(scope).filter(isCurrentPassword);

  /** Looks like a username or email box. `strict` also needs a password box beside it, or a clear label. */
  function isUsernameField(i, strict = true) {
    if (!(i instanceof HTMLInputElement) || !TEXTLIKE.includes(typeOf(i)) || secret.has(i) || isCode(i)) return false;
    const auto = autoOf(i);
    if (auto.includes('username') || auto === 'email' || auto.includes('webauthn')) return true;
    if (auto.includes('new-password') || auto === 'off' && !USERNAME_HINT.test(i.name + i.id)) return false;
    const hint = `${i.name} ${i.id} ${i.placeholder} ${i.getAttribute('aria-label') ?? ''}`;
    if (!USERNAME_HINT.test(hint) && typeOf(i) !== 'email') return false;
    return !strict || passwordsIn(scopeOf(i)).length > 0;
  }

  const hintOf = (i) => `${i.name} ${i.id} ${i.placeholder ?? ''} ${i.getAttribute('aria-label') ?? ''} ${i.labels?.[0]?.textContent ?? ''}`.toLowerCase();

  /** A box for a two-factor code (not a card's security code). */
  function isOtp(i) {
    if (!(i instanceof HTMLInputElement) || !['text', 'tel', 'number', 'password', ''].includes(typeOf(i))) return false;
    if (autoOf(i).includes('one-time-code')) return true;
    if (/\bcc-/.test(autoOf(i)) || /cvv|cvc|csc|card/.test(hintOf(i))) return false;
    if (/(^|[^a-z])(otp|totp|2fa|mfa)|two.?factor|(security|verification|authenticat\w*|6.?digit).?code/.test(hintOf(i))) return true;
    return /^(code|token|passcode)$/i.test(i.name || i.id) && (i.inputMode === 'numeric' || (i.maxLength >= 4 && i.maxLength <= 8));
  }

  /** Puts a code in, one digit per box where the site splits it up. */
  function fillCode(first, code) {
    const boxes = first.maxLength === 1 ? inputsIn(scopeOf(first)).filter((i) => i.maxLength === 1 && typeOf(i) === typeOf(first)) : [];
    if (boxes.length === code.length) boxes.forEach((b, n) => setValue(b, code[n]));
    else setValue(first, code);
  }

  // ---- cards and addresses

  const AUTO = {
    'cc-name': ['card', 'holder'], 'cc-number': ['card', 'number'], 'cc-exp': ['card', 'expiry'], 'cc-exp-month': ['card', 'month'], 'cc-exp-year': ['card', 'year'], 'cc-csc': ['card', 'cvv'],
    'given-name': ['identity', 'firstName'], 'family-name': ['identity', 'lastName'], name: ['identity', 'name'], email: ['identity', 'email'], tel: ['identity', 'phone'], organization: ['identity', 'company'],
    'street-address': ['identity', 'street'], 'address-line1': ['identity', 'address'], 'address-line2': ['identity', 'address2'], 'address-level2': ['identity', 'city'], 'address-level1': ['identity', 'state'],
    'postal-code': ['identity', 'postcode'], country: ['identity', 'country'], 'country-name': ['identity', 'country'], bday: ['identity', 'birthday'],
  };
  // For forms without autocomplete hints. First match wins, so the narrow ones come first.
  const HINTS = [
    [/name.{0,6}on.{0,6}card|card.?holder|cc.?name/, 'card', 'holder'],
    [/card.?(num|no\b)|cc.?num/, 'card', 'number'],
    [/cvv|cvc|csc|card.*security.?code/, 'card', 'cvv'],
    [/(exp|cc)\w*.?(month|mm\b)/, 'card', 'month'],
    [/(exp|cc)\w*.?(year|yy)(?!.*mm)/, 'card', 'year'],
    [/expir|exp.?date|mm ?\/ ?yy/, 'card', 'expiry'],
    [/first.?name|given.?name|fname/, 'identity', 'firstName'],
    [/last.?name|surname|family.?name|lname/, 'identity', 'lastName'],
    [/e-?mail/, 'identity', 'email'],
    [/phone|mobile|\btel\b/, 'identity', 'phone'],
    [/company|organi[sz]ation/, 'identity', 'company'],
    [/address.?(line)?.?2|apartment|\bapt\b|suite/, 'identity', 'address2'],
    [/street|address/, 'identity', 'address'],
    [/\bcity|\btown/, 'identity', 'city'],
    [/post.?code|postal|\bzip/, 'identity', 'postcode'],
    [/\bstate\b|province|region|county/, 'identity', 'state'],
    [/country/, 'identity', 'country'],
    [/full.?name|your.?name/, 'identity', 'name'],
  ];
  /** Which part of a card or an address a field wants, as [type, key]. */
  function walletKey(i) {
    const select = i instanceof HTMLSelectElement;
    if (!select && !(i instanceof HTMLTextAreaElement) && !(i instanceof HTMLInputElement && ['text', 'email', 'tel', 'number', 'password', 'month', 'date', ''].includes(typeOf(i)))) return null;
    const auto = autoOf(i).split(/\s+/).findLast((t) => Object.hasOwn(AUTO, t));
    if (auto) return AUTO[auto];
    if (/username|password|one-time-code/.test(autoOf(i))) return null;
    const hint = hintOf(i).replace(/_/g, ' ');
    const found = HINTS.find(([re]) => re.test(hint));
    // A password box is only ever a card's code or number, never part of an address.
    return !found || (typeOf(i) === 'password' && found[1] !== 'card') ? null : [found[1], found[2]];
  }
  /** Laid out somewhere the person can reach, scrolling if needed: never a field a page tucked away to collect more. */
  const reachable = (i) => {
    if (i.disabled || i.readOnly || !visible(i)) return false;
    const r = i.getBoundingClientRect();
    if (r.right + scrollX <= 0 || r.bottom + scrollY <= 0 || r.width < 8 || r.height < 8) return false;
    for (let n = i.parentElement ?? i.getRootNode().host; n; n = n.parentElement ?? n.getRootNode().host) {
      const s = getComputedStyle(n);
      const b = n.getBoundingClientRect();
      if (Number(s.opacity) <= 0.05 || (s.overflow !== 'visible' && (b.width < 2 || b.height < 2))) return false;
    }
    return true;
  };
  const walletFields = (scope, type) =>
    [...scope.querySelectorAll('input, select, textarea')].map((el) => ({ el, key: walletKey(el) })).filter(({ el, key }) => key?.[0] === type && reachable(el));

  /** A checkout or address form's field: one card field is enough; an address form has at least three of its parts. */
  function walletKind(el) {
    if (!isSecureContext) return null;
    const type = walletKey(el)?.[0];
    if (type === 'card') return 'card';
    if (type !== 'identity') return null;
    const keys = new Set(walletFields(scopeOf(el), 'identity').map((f) => f.key[1]));
    return keys.size >= 3 && ['address', 'street', 'postcode', 'city', 'lastName'].some((k) => keys.has(k)) ? 'identity' : null;
  }

  /** Picks the option that means `wanted`, by its value or its text. */
  function choose(select, wanted) {
    const same = (a, b) => a.trim().toLowerCase() === b.trim().toLowerCase();
    const option = [...select.options].find((o) => wanted.some((w) => same(o.value, w) || same(o.text, w))) ?? [...select.options].find((o) => wanted.some((w) => w.length > 2 && o.text.toLowerCase().includes(w.toLowerCase())));
    if (!option) return;
    Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value').set.call(select, option.value);
    select.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    select.dispatchEvent(new Event('change', { bubbles: true }));
  }

  function walletValue(key, d, el) {
    const [, mm, yy] = /^(\d{2})\/(\d{2})$/.exec(d.expiry ?? '') ?? [];
    const name = [d.firstName, d.lastName].filter(Boolean).join(' ');
    switch (key) {
      case 'number':
        return (d.number ?? '').replace(/\D/g, '');
      case 'month':
        return mm && (el instanceof HTMLSelectElement ? [mm, String(Number(mm)), new Date(2000, mm - 1).toLocaleString('en', { month: 'long' })] : mm);
      case 'year':
        return yy && (el instanceof HTMLSelectElement ? [`20${yy}`, yy] : el.maxLength === 2 || /(^|[^y])yy([^y]|$)/i.test(el.placeholder) ? yy : `20${yy}`);
      case 'expiry':
        if (!mm) return d.expiry;
        return typeOf(el) === 'month' ? `20${yy}-${mm}` : /yyyy/i.test(el.placeholder) || el.maxLength === 7 ? `${mm}/20${yy}` : el.maxLength === 4 ? mm + yy : `${mm}/${yy}`;
      case 'name':
        return name;
      case 'street':
        return [d.address, d.address2].filter(Boolean).join(el instanceof HTMLTextAreaElement ? '\n' : ', ');
      case 'country': {
        if (!(el instanceof HTMLSelectElement) || !d.country) return d.country;
        const names = new Intl.DisplayNames(['en'], { type: 'region' });
        const code = [...el.options].map((o) => o.value).find((v) => /^[A-Z]{2}$/i.test(v) && names.of(v.toUpperCase())?.toLowerCase() === d.country.toLowerCase());
        return [d.country, ...(code ? [code] : [])];
      }
      default:
        return d[key];
    }
  }

  /** Fills the form around `anchor` with a card or a person: only the parts the form asks for. */
  function fillWallet(anchor, { type, details }) {
    if (!isSecureContext) return { filled: false };
    const inPage = (scope) => walletFields(scope, type);
    const fields = anchor?.isConnected ? inPage(scopeOf(anchor)) : inPage(document);
    filling = true;
    let filled = false;
    try {
      for (const { el, key } of fields) {
        const value = walletValue(key[1], details, el);
        if (!value?.length) continue;
        if (el instanceof HTMLSelectElement) choose(el, [value].flat());
        else setValue(el, value);
        filled = true;
      }
      anchor?.focus({ preventScroll: true });
    } finally {
      setTimeout(() => (filling = false), 0);
    }
    close();
    return { filled };
  }

  /** Login fields get the menu. Loose ones (an email box on a page with no password yet) only when Keys has a login for the site. */
  function loginKind(el) {
    if (!(el instanceof HTMLInputElement) || el.disabled || el.readOnly || !onScreen(el)) return null;
    if (isOtp(el)) return 'otp';
    const wallet = walletKind(el);
    if (wallet === 'card') return wallet;
    if (isCurrentPassword(el)) return 'strong';
    if (isUsernameField(el, true)) return 'strong';
    if (wallet) return wallet;
    if (isUsernameField(el, false)) return 'loose';
    return null;
  }

  /** The focused element, looking inside shadow roots. */
  function deepActive() {
    let el = document.activeElement;
    while (el?.shadowRoot?.activeElement) el = el.shadowRoot.activeElement;
    return el;
  }

  /** The username box that goes with a password box: the closest likely one before it. */
  function usernameBefore(password) {
    const inputs = inputsIn(scopeOf(password));
    const before = inputs.slice(0, inputs.indexOf(password)).reverse();
    return before.find((i) => isUsernameField(i, false)) ?? before.find((i) => TEXTLIKE.includes(typeOf(i)) && !isPassword(i) && !isCode(i)) ?? null;
  }

  /** The password box that goes with a username box: the first one after it, in the same form. */
  function passwordAfter(user) {
    const inputs = inputsIn(scopeOf(user));
    return inputs.slice(inputs.indexOf(user) + 1).find(isCurrentPassword) ?? null;
  }

  /** Sets a value the way typing would, so frameworks like React notice it. */
  function setValue(input, value) {
    const setter = Object.getOwnPropertyDescriptor((input instanceof HTMLTextAreaElement ? HTMLTextAreaElement : HTMLInputElement).prototype, 'value').set;
    input.focus({ preventScroll: true });
    setter.call(input, value);
    input.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
  }

  /** Fills the form around `anchor` (or the page's login form, for the popup's Fill button). */
  function fill(anchor, { username, password, code }) {
    // The site may have re-rendered its form while Keys was answering: use the field in focus now.
    if (anchor && (!anchor.isConnected || !onScreen(anchor))) {
      const now = deepActive();
      anchor = now instanceof HTMLInputElement && loginKind(now) ? now : null;
    }
    let user = null;
    let pass = null;
    let otp = null;
    if (anchor && isOtp(anchor)) {
      otp = anchor;
    } else if (anchor && isCurrentPassword(anchor)) {
      pass = anchor;
      user = usernameBefore(anchor);
    } else if (anchor) {
      user = anchor;
      pass = passwordAfter(anchor);
    } else {
      pass = passwordsIn(document)[0] ?? null;
      user = pass ? usernameBefore(pass) : (inputsIn(document).find((i) => isUsernameField(i, false)) ?? null);
    }
    // A code box beside the password, or on its own in the sign-in's next step.
    if (code) otp ??= inputsIn(pass || user ? scopeOf(pass ?? user) : document).find((i) => isOtp(i) && onScreen(i)) ?? null;
    filling = true;
    try {
      if (user && !onScreen(user)) user = null; // never into a field the person can't see
      if (pass && !onScreen(pass)) pass = null;
      if (user && username) setValue(user, username);
      if (pass && password) setValue(pass, password);
      if (pass) keysFilled.add(pass);
      if (otp && code) fillCode(otp, code);
      else otp = null;
      (otp ?? pass ?? user)?.focus({ preventScroll: true });
    } finally {
      // Focus events from the moves above arrive synchronously; let them pass before listening again.
      setTimeout(() => (filling = false), 0);
    }
    close();
    return { filled: Boolean(user || pass || otp) };
  }

  const ask = (msg) =>
    new Promise((resolve) => {
      if (!alive()) return resolve({ ok: false });
      try {
        chrome.runtime.sendMessage(msg, (res) => resolve(chrome.runtime.lastError ? { ok: false } : (res ?? { ok: false })));
      } catch {
        resolve({ ok: false });
      }
    });

  // ------------------------------------------------------------------ the menu

  const asset = (path) => chrome.runtime.getURL(path);
  const STYLE = `
    @font-face { font-family: 'Keys Inter'; font-weight: 100 900; font-display: swap;
      src: url('${asset('fonts/inter.woff2')}') format('woff2-variations'); }
    :host { all: initial !important; position: fixed !important; inset: 0 auto auto 0 !important;
      width: 0 !important; height: 0 !important; overflow: visible !important; margin: 0 !important;
      padding: 0 !important; border: 0 !important; background: none !important; z-index: 2147483647 !important; }
    .menu { position: fixed; z-index: 2147483647; box-sizing: border-box; width: min(300px, calc(100vw - 16px)); max-height: calc(100vh - 16px); overflow-y: auto; padding: 6px;
      font: 13.5px/1.4 'Keys Inter', ui-sans-serif, system-ui, -apple-system, 'Segoe UI', sans-serif;
      -webkit-font-smoothing: antialiased; color: #0a0a0a; background: #fff; text-align: left;
      border: 1px solid #e7e7e9; border-radius: 16px;
      box-shadow: 0 24px 48px -12px rgba(10,10,10,.18), 0 8px 16px -8px rgba(10,10,10,.08);
      animation: in .16s cubic-bezier(.2,0,0,1); transform-origin: top left; user-select: none; }
    .menu[data-above] { transform-origin: bottom left; --from: 4px; }
    @keyframes in { from { opacity: 0; transform: translateY(var(--from, -4px)) scale(.98); } }
    .head { display: flex; align-items: center; gap: 7px; padding: 6px 8px 8px; color: #71717a;
      font-size: 12px; font-weight: 600; }
    .list { display: grid; gap: 2px; max-height: 248px; overflow-y: auto; overscroll-behavior: contain; }
    button { all: unset; box-sizing: border-box; display: flex; align-items: center; gap: 10px; width: 100%;
      min-height: 46px; padding: 6px 8px; border-radius: 10px; cursor: pointer; }
    button:hover, button:focus-visible { background: #f4f4f5; }
    button:active { background: #ececee; }
    .tile { flex: none; display: grid; place-items: center; width: 32px; height: 32px; overflow: hidden;
      border: 1px solid #e7e7e9; border-radius: 9px; background: #fafafa; color: #3f3f46;
      font-size: 13px; font-weight: 600; }
    .tile img { width: 100%; height: 100%; object-fit: cover; }
    .text { display: grid; min-width: 0; }
    .title, .sub { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .title { font-weight: 550; }
    .sub { color: #71717a; font-size: 12.5px; }
    .foot { margin-top: 6px; padding-top: 6px; border-top: 1px solid #e7e7e9; }
    .foot button { min-height: 34px; color: #71717a; font-size: 12.5px; font-weight: 500; }
    .foot svg { width: 15px; height: 15px; fill: none; stroke: currentColor; stroke-width: 2;
      stroke-linecap: round; stroke-linejoin: round; margin: 0 9px; }
    @media (prefers-color-scheme: dark) {
      .menu { color: #f2f3f4; background: #1c1d1f; border-color: #2e3033;
        box-shadow: 0 24px 56px -12px rgba(0,0,0,.75), 0 0 0 1px rgba(255,255,255,.04); }
      button:hover, button:focus-visible { background: #2a2b2e; }
      button:active { background: #313236; }
      .tile { background: #1f2022; border-color: #2e3033; color: #cbced1; }
      .head, .sub, .foot button { color: #a5a8ad; }
      .foot { border-color: #2e3033; }
    }
    @media (prefers-reduced-motion: reduce) { .menu { animation-name: fade; } }
    @keyframes fade { from { opacity: 0; } }`;

  let menuSeen = null;
  function close() {
    menuSeen?.stop();
    menuSeen = null;
    clearInterval(follow);
    follow = null;
    host?.remove();
    host = root = menuEl = null;
  }

  /** Keeps the menu beside the field; hides it if the field is gone or scrolled out of view. */
  function place() {
    if (!alive()) return close(); // an older copy after an extension update: tidy up
    if (!menuEl || !field) return;
    if (!field.isConnected || !visible(field)) return close();
    const r = field.getBoundingClientRect();
    if (r.bottom < 0 || r.top > window.innerHeight) return close();
    const height = menuEl.offsetHeight;
    const above = window.innerHeight - r.bottom < height + 12 && r.top > height + 12;
    menuEl.toggleAttribute('data-above', above);
    menuEl.style.left = `${Math.max(8, Math.min(r.left, window.innerWidth - menuEl.offsetWidth - 8))}px`;
    // In a short embedded frame the menu may have to cover the field to fit at all.
    menuEl.style.top = `${Math.max(8, above ? r.top - height - 6 : Math.min(r.bottom + 6, Math.max(8, window.innerHeight - height - 8)))}px`;
  }

  function svg(paths) {
    const ns = 'http://www.w3.org/2000/svg';
    const el = document.createElementNS(ns, 'svg');
    el.setAttribute('viewBox', '0 0 24 24');
    el.setAttribute('aria-hidden', 'true');
    for (const d of paths) {
      const p = document.createElementNS(ns, 'path');
      p.setAttribute('d', d);
      el.append(p);
    }
    return el;
  }

  function option(row) {
    const b = document.createElement('button');
    b.type = 'button';
    b.setAttribute('role', 'option');
    const tile = document.createElement('span');
    tile.className = 'tile';
    if (/^data:image\/(png|jpeg|webp);base64,/.test(row.icon ?? '')) {
      const img = document.createElement('img');
      img.src = row.icon;
      img.alt = '';
      tile.append(img);
    } else tile.textContent = (row.title.match(/[\p{L}\p{N}]/u)?.[0] ?? '?').toUpperCase();
    const text = document.createElement('span');
    text.className = 'text';
    const title = document.createElement('span');
    title.className = 'title';
    title.textContent = row.title;
    text.append(title);
    if (row.sub) {
      const sub = document.createElement('span');
      sub.className = 'sub';
      sub.textContent = row.sub;
      text.append(sub);
    }
    b.append(tile, text);
    return b;
  }

  /** Only the person's own click or key counts. Keys the menu handles don't reach the page. */
  function wire(b, run) {
    b.addEventListener('click', (e) => {
      if (!e.isTrusted || fresh()) return;
      // Covered or faded by the page (a decoy over the menu): don't act on the click; offer the toolbar popup instead.
      if (!menuSeen?.visible) return void (close(), ask({ type: 'keys:open-popup' }));
      run();
    });
    b.addEventListener('keydown', (e) => {
      const all = [...root.querySelectorAll('button')];
      const i = all.indexOf(b);
      if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
        e.preventDefault();
        e.stopPropagation();
        all[(i + (e.key === 'ArrowDown' ? 1 : -1) + all.length) % all.length]?.focus();
      } else if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        const back = field;
        close();
        back?.focus();
      } else if (e.key === 'Tab') {
        // Let Tab carry on from the field, as if the menu weren't there.
        const back = field;
        close();
        back?.focus();
      }
    });
  }

  // Sign-in boxes built by the site itself count too: many close on any click outside them.
  const DIALOG = 'dialog[open], [popover], [role="dialog"], [aria-modal="true"]';
  /** The dialog a field is in, looking out through shadow roots. */
  function dialogOf(el) {
    for (let n = el; n; n = n.getRootNode().host) {
      const found = n.closest(DIALOG);
      if (found) return found;
    }
    return null;
  }

  /** What happens inside Keys' own menu and prompt stays there: a page closing its sign-in box on "outside" clicks never sees them. */
  function keepInside(shadow) {
    for (const type of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'click', 'touchstart', 'touchend', 'focusin', 'keydown', 'keyup']) {
      shadow.addEventListener(type, (e) => e.stopPropagation());
    }
  }

  function show(anchor, rows) {
    close();
    field = anchor;
    host = document.createElement('keys-autofill');
    root = host.attachShadow({ mode: 'closed' }); // page scripts can't read the names in it
    keepInside(root);
    const style = document.createElement('style');
    style.textContent = STYLE;
    menuEl = document.createElement('div');
    menuEl.className = 'menu';
    // Clicking anywhere on the menu keeps focus in the field (and the menu open).
    menuEl.addEventListener('mousedown', (e) => e.preventDefault());
    const head = document.createElement('div');
    head.className = 'head';
    head.append('Keys');
    const list = document.createElement('div');
    list.className = 'list';
    list.setAttribute('role', 'listbox');
    list.setAttribute('aria-label', 'Items from Keys');
    for (const row of rows) {
      const b = option(row);
      wire(b, row.run);
      list.append(b);
    }
    const foot = document.createElement('div');
    foot.className = 'foot';
    const manage = document.createElement('button');
    manage.type = 'button';
    manage.append(svg(['M15 3h6v6', 'M10 14 21 3', 'M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6']), 'Open Keys');
    wire(manage, () => (close(), ask({ type: 'keys:open-app' })));
    foot.append(manage);
    menuEl.append(head, list, foot);
    root.append(style, menuEl);
    // Inside a sign-in dialog the menu has to live in the dialog too, or the dialog makes it unclickable.
    (dialogOf(anchor) ?? document.documentElement).append(host);
    // The top layer puts it above modal dialogs and popovers, whatever their z-index.
    if (host.showPopover) {
      host.setAttribute('popover', 'manual');
      try {
        host.showPopover();
      } catch {
        /* not supported here: z-index alone */
      }
    }
    shownAt = performance.now();
    menuSeen = watchVisible(menuEl);
    place();
    follow = setInterval(place, 250); // pages re-render, animate and move fields around
  }

  let walletCache = null;
  /** What Keys has for a field. An unlocked answer is reused for 10 s; any other only for 2 s ("locked" must clear soon
   *  after unlocking), which also keeps a page focusing fields in a loop from flooding Keys. */
  async function lookup(kind) {
    const wallet = kind === 'card' || kind === 'identity' || kind === 'wallet';
    const held = wallet ? walletCache : cache;
    if (held && Date.now() - held.at <= (held.result?.ok && held.result.result.state === 'unlocked' ? 10_000 : 2000)) return held.result;
    const next = { at: Date.now(), result: await ask({ type: wallet ? 'keys:page-wallet' : 'keys:page-logins' }) };
    if (wallet) walletCache = next;
    else cache = next;
    return next.result;
  }

  async function offer(anchor, kind) {
    const before = anchor.value;
    const result = await lookup(kind);
    if (field !== anchor || deepActive() !== anchor || anchor.value !== before) return;
    present(anchor, kind, result);
  }

  function present(anchor, kind, res) {
    if (!res?.ok) return;
    const { state, logins = [], items = [] } = res.result;
    const again = () => {
      // Locked (or the item changed) since the menu opened: show the current state.
      cache = walletCache = null;
      if (deepActive() === anchor) void offer(anchor, kind);
    };
    const waiting = kind === 'loose' || kind === 'strong' || forced ? (conditional?.passkeys ?? []) : [];
    const rows = waiting.map((p) => ({ title: p.title, sub: `Passkey · ${p.username || location.hostname}`, icon: p.icon, run: () => (close(), void conditional?.use(p.credentialId)) }));
    if (state === 'locked' && ['strong', 'otp', 'card'].includes(kind)) {
      rows.push({
        title: 'Keys is locked',
        sub: kind === 'card' ? 'Unlock to fill a card' : kind === 'otp' ? 'Unlock to fill your code' : 'Unlock to fill your login',
        run: () => {
          close();
          void ask({ type: 'keys:open-popup' });
        },
      });
    } else if (state === 'unlocked') {
      const wanted = kind === 'otp' ? logins.filter((l) => l.hasTotp) : logins;
      for (const l of wanted) {
        rows.push({
          title: l.title,
          sub: kind === 'otp' ? `Two-factor code${l.username ? ` · ${l.username}` : ''}` : l.username || 'No username',
          icon: l.icon,
          run: async () => {
            const res = await ask({ type: 'keys:page-fill', id: l.id });
            if (res?.ok) fill(anchor, res.result);
            else again();
          },
        });
      }
      for (const w of items.filter((w) => kind === 'wallet' || w.type === kind)) {
        rows.push({
          title: w.title,
          sub: w.subtitle,
          icon: w.icon,
          run: async () => {
            const res = await ask({ type: 'keys:page-wallet-fill', id: w.id });
            if (res?.ok) fillWallet(anchor, res.result);
            else again();
          },
        });
      }
      if (!rows.length && forced) {
        rows.push({ title: kind === 'wallet' ? 'No cards or identities' : 'No logins for this site', sub: 'Add one in Keys', run: () => (close(), void ask({ type: 'keys:open-app' })) });
      }
    }
    if (rows.length) show(anchor, rows);
    // Not connected, Keys not running, or nothing saved here: stay quiet rather than nag.
  }

  let offering = null; // the field Keys is being asked about
  function maybeOffer(el, byPerson = false) {
    if (!alive() || filling) return;
    const recent = performance.now() - gesture.at < 1000;
    if (!byPerson && !(recent && (gesture.tab || gesture.target === el))) return;
    const kind = loginKind(el);
    if (!kind || offering === el) return;
    forced = false;
    field = offering = el;
    void offer(el, kind).finally(() => (offering = null));
  }

  /** Opens the menu from the right-click menu or the keyboard shortcut, on the field meant by it. */
  async function openMenu(what, byClick) {
    let el = byClick ? clicked : deepActive();
    if (!(el instanceof HTMLInputElement) || !visible(el) || (!byClick && !loginKind(el))) {
      if (byClick) return false;
      el = passwordsIn(document).find(onScreen) ?? inputsIn(document).find((i) => onScreen(i) && isUsernameField(i, false));
      if (!el) return false;
    }
    filling = true;
    el.focus({ preventScroll: true });
    setTimeout(() => (filling = false), 0);
    cache = walletCache = null;
    forced = true;
    field = el;
    await offer(el, what === 'wallet' ? 'wallet' : isOtp(el) ? 'otp' : 'strong');
    return Boolean(host);
  }

  /** 20 characters with every kind in them, put in the new-password box and the one that repeats it. */
  function useNewPassword() {
    if (!(clicked instanceof HTMLInputElement) || !onScreen(clicked)) return false;
    const sets = ['ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!@#$%^&*-_=+'];
    const all = sets.join('');
    const pick = (from) => {
      // Values past the last whole multiple would make the first letters likelier: draw again.
      let n;
      do n = crypto.getRandomValues(new Uint32Array(1))[0];
      while (n >= Math.floor(2 ** 32 / from.length) * from.length);
      return from[n % from.length];
    };
    const length = clicked.maxLength > 0 ? Math.max(8, Math.min(20, clicked.maxLength)) : 20;
    let value;
    do value = Array.from({ length }, () => pick(all)).join('');
    while (!sets.every((set) => [...value].some((c) => set.includes(c))));
    const boxes = isPassword(clicked) ? inputsIn(scopeOf(clicked)).filter((i) => i === clicked || (isPassword(i) && onScreen(i) && !i.value && (autoOf(i).includes('new-password') || /confirm|repeat|again|retype|verify/.test(hintOf(i))))) : [clicked];
    filling = true;
    for (const box of boxes) {
      setValue(box, value);
      typed.set(box, value); // chosen by the person, so Keys offers to save it when the form is sent
      keysFilled.delete(box);
    }
    setTimeout(() => (filling = false), 0);
    return true;
  }

  // ------------------------------------------------------------------ offer to save

  // A sent sign-in or sign-up form is offered to Keys. Only the person's click on "Save" stores it;
  // the page itself can't press it (closed shadow root, trusted clicks only).
  let lastCaptured = '';
  let saveHost = null;

  /**
   * The password being set: on a change-password or sign-up form that's the new one (marked
   * new-password, or the value typed twice for confirmation), not the current one above it.
   */
  function submittedPassword(scope) {
    const filled = inputsIn(scope).filter((i) => isPassword(i) && i.value);
    if (!filled.length) return null;
    const marked = filled.find((i) => autoOf(i).includes('new-password'));
    if (marked) return marked;
    const twice = filled.find((i, n) => filled.some((o, m) => m !== n && o.value === i.value));
    return twice ?? filled[filled.length - 1];
  }

  let lastUsername = ''; // from an earlier step of a multi-step sign-in, typed on this page

  /** `afterClick`: sent a moment later, unless the button turned out to be "Show password". */
  function capture(from, afterClick = false) {
    const scope = from?.form ?? (from instanceof Element ? scopeOf(from) : document);
    const pass = submittedPassword(scope) ?? submittedPassword(document);
    // Only what the person typed: a page setting values from script, or a login Keys filled, isn't offered.
    if (!pass || typed.get(pass) !== pass.value || keysFilled.has(pass)) return;
    const user = usernameBefore(pass);
    const username = (user && isUsernameField(user, false) ? user.value.trim() : '') || lastUsername;
    const password = pass.value;
    const startPath = location.origin + location.pathname; // "?error=1" or a #hash on the same page isn't a success
    if (!afterClick) return sendCapture(pass, username, password, startPath);
    const type = typeOf(pass);
    setTimeout(() => typeOf(pass) === type && sendCapture(pass, username, password, startPath), 0);
  }

  function sendCapture(pass, username, password, startPath) {
    const fingerprint = `${username}\n${password}`;
    if (fingerprint === lastCaptured) return;
    lastCaptured = fingerprint;
    if (saveHost) closeSave(true);
    void ask({ type: 'keys:page-captured', username, password }).then((res) => {
      if (!res?.ok || !res.result.offer) return;
      // Ask only once the sign-in has gone through: the page moved on, or the form went away.
      // If the form is still there a few seconds later the password was probably wrong, so stay quiet
      // (the next page in this tab still gets the question if it does go through).
      const started = Date.now();
      const wait = () => {
        if (!alive() || saveHost) return;
        if (location.origin + location.pathname !== startPath || !pass.isConnected || !visible(pass)) return TOP ? showSave(res.result.offer) : void ask({ type: 'keys:page-raise' });
        if (Date.now() - started < 8000) setTimeout(wait, 400);
      };
      setTimeout(wait, 400);
    });
  }

  const EASE = 'cubic-bezier(.2,0,0,1)';
  const SAVE_STYLE = `
    @font-face { font-family: 'Keys Inter'; font-weight: 100 900; font-display: swap;
      src: url('${asset('fonts/inter.woff2')}') format('woff2-variations'); }
    :host { all: initial !important; position: fixed !important; inset: 16px 16px auto auto !important;
      z-index: 2147483647 !important; margin: 0 !important; padding: 0 !important; border: 0 !important;
      background: none !important; width: auto !important; height: auto !important; overflow: visible !important; }
    .card {
      --bg: #fff; --fg: #0a0a0a; --muted: #71717a; --line: #e7e7e9; --hover: #f4f4f5;
      --btn-bg: #0a0a0a; --btn-fg: #fff; --btn-hover: #27272a; --ring: #52525b; --good: #16a34a; --bad: #dc2626;
      box-sizing: border-box; width: 344px; max-width: calc(100vw - 32px); padding: 16px; overflow: hidden;
      font: 13.5px/1.45 'Keys Inter', ui-sans-serif, system-ui, -apple-system, 'Segoe UI', sans-serif;
      -webkit-font-smoothing: antialiased; color: var(--fg); background: var(--bg); text-align: left;
      border: 1px solid var(--line); border-radius: 16px;
      box-shadow: 0 24px 48px -12px rgba(10,10,10,.2), 0 8px 16px -8px rgba(10,10,10,.08);
      transform-origin: top right;
      transition: opacity .2s ${EASE}, transform .2s ${EASE}, height .24s ${EASE}; }
    .card[data-state='entering'], .card[data-state='leaving'] { opacity: 0; transform: translateY(-8px) scale(.97); }
    .card[data-state='leaving'] { transition-duration: .16s; }
    .view { transition: opacity .16s ${EASE}, transform .16s ${EASE}; }
    .view[data-hidden] { opacity: 0; transform: translateY(4px); }
    .head { display: flex; align-items: flex-start; gap: 11px; }
    .text { min-width: 0; flex: 1; }
    .title { font-size: 14.5px; font-weight: 600; letter-spacing: -.01em; }
    .sub { margin-top: 1px; color: var(--muted); font-size: 12.5px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .x { all: unset; flex: none; display: grid; place-items: center; width: 26px; height: 26px; margin: -3px -4px 0 0;
      border-radius: 8px; color: var(--muted); cursor: pointer; transition: background .15s, color .15s; }
    .x:hover, .x:focus-visible { background: var(--hover); color: var(--fg); }
    .x svg { width: 15px; height: 15px; fill: none; stroke: currentColor; stroke-width: 2; stroke-linecap: round; }
    .row { display: flex; align-items: center; gap: 6px; margin-top: 14px; }
    .card .btn { all: unset; box-sizing: border-box; display: inline-flex; align-items: center; justify-content: center; gap: 7px;
      height: 34px; padding: 0 14px; border-radius: 10px; font-size: 13px; font-weight: 550; white-space: nowrap; cursor: pointer;
      transition: background .15s, color .15s, border-color .15s, transform .1s, opacity .15s; }
    .card .btn:active { transform: scale(.97); }
    .x:focus-visible, .card .btn:focus-visible { box-shadow: 0 0 0 1.5px var(--ring); }
    .card .btn[disabled] { cursor: default; opacity: .55; transform: none; }
    .card .btn.ghost { padding: 0 10px; color: var(--muted); }
    .card .btn.ghost:hover:not([disabled]) { background: var(--hover); color: var(--fg); }
    .card .btn.outline { margin-left: auto; border: 1px solid var(--line); color: var(--fg); }
    .card .btn.outline:hover:not([disabled]) { background: var(--hover); }
    .card .btn.primary { background: var(--btn-bg); color: var(--btn-fg); min-width: 72px; }
    .card .btn.primary:hover:not([disabled]) { background: var(--btn-hover); }
    .card .btn.primary[aria-busy='true'] { opacity: 1; }
    .spin { width: 13px; height: 13px; border: 2px solid currentColor; border-right-color: transparent; border-radius: 50%;
      animation: spin .7s linear infinite; }
    @keyframes spin { to { transform: rotate(360deg); } }
    .error { margin-top: 10px; color: var(--bad); font-size: 12.5px; }
    .error:empty { display: none; }
    .done { display: flex; align-items: center; gap: 10px; font-weight: 550; }
    .done .tick { display: grid; place-items: center; width: 30px; height: 30px; flex: none; border-radius: 50%;
      background: color-mix(in srgb, var(--good) 16%, transparent); }
    .done svg { width: 16px; height: 16px; fill: none; stroke: var(--good); stroke-width: 2.6; stroke-linecap: round; stroke-linejoin: round;
      stroke-dasharray: 24; stroke-dashoffset: 24; animation: draw .35s .08s ${EASE} forwards; }
    @keyframes draw { to { stroke-dashoffset: 0; } }
    .done small { display: block; color: var(--muted); font-size: 12.5px; font-weight: 400; }
    @media (prefers-color-scheme: dark) {
      .card { --bg: #1c1d1f; --fg: #f2f3f4; --muted: #a5a8ad; --line: #2e3033; --hover: #2a2b2e;
        --btn-bg: #f2f3f4; --btn-fg: #1c1d1f; --btn-hover: #d5d8da; --ring: #a5a8ad; --good: #22c55e; --bad: #f87171;
        box-shadow: 0 24px 56px -12px rgba(0,0,0,.75), 0 0 0 1px rgba(255,255,255,.04); }
    }
    @media (prefers-reduced-motion: reduce) {
      .card, .view { transition-property: opacity; }
      .card[data-state], .view[data-hidden], .card .btn:active { transform: none; }
      .done svg { animation: none; stroke-dashoffset: 0; }
    }`;

  let saveTimer;

  /** Fades the prompt out, then removes it. */
  function closeSave(now = false) {
    clearTimeout(saveTimer);
    const leaving = saveHost;
    saveHost = null;
    if (!leaving) return;
    leaving.__seen?.stop();
    const card = leaving.__card;
    if (now || !card) return leaving.remove();
    card.dataset.state = 'leaving';
    setTimeout(() => leaving.remove(), 170);
  }

  /** Swaps the card's contents with a short crossfade, animating its height to fit. */
  function swapView(card, next) {
    const from = card.getBoundingClientRect().height;
    const old = card.querySelector('.view');
    if (old) old.dataset.hidden = '';
    setTimeout(() => {
      next.dataset.hidden = '';
      card.replaceChildren(next);
      card.style.height = `${from}px`;
      const to = next.getBoundingClientRect().height + 32 + 2; // padding and border
      requestAnimationFrame(() => {
        card.style.height = `${to}px`;
        delete next.dataset.hidden;
      });
    }, 140);
  }

  function showSave(offer) {
    closeSave(true);
    shownAt = performance.now();
    const hostEl = document.createElement('keys-save');
    saveHost = hostEl;
    const shadow = hostEl.attachShadow({ mode: 'closed' });
    keepInside(shadow);
    const style = document.createElement('style');
    style.textContent = SAVE_STYLE;
    const card = document.createElement('div');
    card.className = 'card';
    card.dataset.state = 'entering';
    card.setAttribute('role', 'dialog');
    card.setAttribute('aria-label', 'Save to Keys');
    card.setAttribute('aria-live', 'polite');
    hostEl.__card = card;

    const view = document.createElement('div');
    view.className = 'view';
    const head = document.createElement('div');
    head.className = 'head';
    const text = document.createElement('div');
    text.className = 'text';
    const title = document.createElement('div');
    title.className = 'title';
    title.textContent = offer.status === 'update' ? 'Update the password in Keys?' : 'Save this login to Keys?';
    const sub = document.createElement('div');
    sub.className = 'sub';
    sub.textContent = offer.username ? `${offer.username} · ${offer.host}` : offer.host;
    text.append(title, sub);
    const x = document.createElement('button');
    x.className = 'x';
    x.setAttribute('aria-label', 'Close');
    x.append(svg(['M18 6 6 18', 'm6 6 12 12']));
    head.append(text, x);

    const row = document.createElement('div');
    row.className = 'row';
    const btn = (label, kind) => {
      const b = document.createElement('button');
      b.className = `btn ${kind}`;
      b.textContent = label;
      row.append(b);
      return b;
    };
    const never = btn('Never for this site', 'ghost');
    const later = btn('Not now', 'outline');
    const saveLabel = offer.status === 'update' ? 'Update' : 'Save';
    const save = btn(saveLabel, 'primary');
    const error = document.createElement('div');
    error.className = 'error';
    error.setAttribute('role', 'alert');
    view.append(head, row, error);

    const buttons = [x, never, later, save];
    const busy = (on) => {
      for (const b of buttons) b.disabled = on;
      save.setAttribute('aria-busy', String(on));
      if (on) {
        const sp = document.createElement('span');
        sp.className = 'spin';
        save.replaceChildren(sp, 'Saving');
      } else save.replaceChildren(saveLabel);
    };
    const seen = watchVisible(card);
    hostEl.__seen = seen;
    const trusted = (b, run) =>
      b.addEventListener('click', (e) => {
        if (!e.isTrusted || b.disabled || fresh()) return;
        if (!seen.visible) return void (error.textContent = 'Something on the page is covering this. Scroll or close it, then try again.');
        run();
      });
    const dismiss = (neverAgain) => {
      closeSave();
      void ask({ type: 'keys:page-dismiss', offerId: offer.id, never: neverAgain });
    };
    trusted(x, () => dismiss(false));
    trusted(later, () => dismiss(false));
    trusted(never, () => dismiss(true));
    trusted(save, async () => {
      error.textContent = '';
      busy(true);
      const res = await ask({ type: 'keys:page-save', offerId: offer.id });
      if (saveHost !== hostEl) return;
      if (!res?.ok) {
        busy(false);
        error.textContent =
          res?.code === 'LOCKED' ? 'Keys is locked. Unlock it, then press Save again.' : res?.code === 'OFFLINE' ? 'Keys isn’t running. Start it, then press Save again.' : (res?.error ?? 'Couldn’t save. Try again.');
        return;
      }
      cache = null; // the menu should list the new login next time
      clearTimeout(saveTimer);
      const done = document.createElement('div');
      done.className = 'view done';
      const tick = document.createElement('span');
      tick.className = 'tick';
      tick.append(svg(['M20 6 9 17l-5-5']));
      const words = document.createElement('span');
      words.append(res.result.status === 'updated' ? 'Password updated in Keys' : res.result.status === 'same' ? 'Already in Keys' : 'Saved to Keys');
      const small = document.createElement('small');
      small.textContent = offer.username ? `${offer.username} · ${offer.host}` : offer.host;
      words.append(small);
      done.append(tick, words);
      swapView(card, done);
      saveTimer = setTimeout(() => saveHost === hostEl && closeSave(), 2200);
    });
    card.addEventListener('keydown', (e) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        dismiss(false);
      }
    });

    card.append(view);
    shadow.append(style, card);
    // Inside a modal sign-in dialog the prompt has to live in it too, and the top layer keeps it above the page.
    (document.querySelector('dialog[open]') ?? document.documentElement).append(hostEl);
    if (hostEl.showPopover) {
      hostEl.setAttribute('popover', 'manual');
      try {
        hostEl.showPopover();
      } catch {
        /* z-index alone */
      }
    }
    requestAnimationFrame(() => requestAnimationFrame(() => delete card.dataset.state));
    // The question lapses with the login Keys is holding for it.
    const left = (offer.expiresAt ?? Date.now() + 120_000) - Date.now();
    saveTimer = setTimeout(() => saveHost === hostEl && closeSave(), Math.max(0, left));
  }

  // ------------------------------------------------------------------ passkeys

  // passkeys-page.js hands over the page's passkey requests. The page could write the same messages itself:
  // that gains it nothing, since only the person's click here uses a passkey, and only for this site's address.
  let conditional = null; // a sign-in waiting for a passkey picked from the menu: { id, passkeys, use }
  let prompt = null; // { id, close }
  const answer = (id, rest) => window.postMessage({ keysPasskey: 'answer', id, ...rest }, location.origin);
  const NOT_ALLOWED = { name: 'NotAllowedError', message: 'The operation either timed out or was not allowed.' };

  if (TOP) {
    window.addEventListener('message', (e) => {
      const m = e.data;
      if (e.source !== window || typeof m?.id !== 'string' || !alive()) return;
      if (m.keysPasskey === 'cancel') {
        if (conditional?.id === m.id) conditional = null;
        if (prompt?.id === m.id) prompt.close();
      } else if (m.keysPasskey === 'ask' && ['create', 'get', 'conditional'].includes(m.kind) && m.body) {
        if (seenRequests.has(m.id)) return; // knocked again before our answer arrived
        seenRequests.add(m.id);
        answer(m.id, { heard: true });
        void passkeyRequest(m.id, m.kind, m.body);
      }
    });
  }
  const seenRequests = new Set();

  async function passkeyRequest(id, kind, body) {
    const elsewhere = () => answer(id, { result: null }); // the browser's own passkeys
    const found = await ask({ type: 'keys:page-passkeys', body });
    const { state, passkeys = [] } = found?.result ?? {};
    if (!found?.ok || (state !== 'unlocked' && state !== 'locked')) return elsewhere();
    const sign = async (credentialId) => {
      const res = await ask({ type: 'keys:page-passkey-sign', body: { ...body, credentials: [credentialId] } });
      if (!res?.ok) throw new Error(res?.error ?? 'Couldn’t use that passkey');
      answer(id, { result: res.result });
    };
    if (kind === 'conditional') {
      if (state !== 'unlocked' || !passkeys.length) return; // the browser's own list carries on by itself
      conditional = { id, passkeys, use: (credentialId) => sign(credentialId).catch(() => {}) };
      return;
    }
    if (state === 'unlocked' && kind === 'get' && !passkeys.length) return elsewhere();
    showPasskey(id, kind, body, state, passkeys, sign, elsewhere);
  }

  function showPasskey(id, kind, body, state, passkeys, sign, elsewhere) {
    prompt?.refuse();
    close();
    closeSave(true);
    shownAt = performance.now();
    const making = kind === 'create';
    const hostEl = document.createElement('keys-passkey');
    const shadow = hostEl.attachShadow({ mode: 'closed' });
    keepInside(shadow);
    const style = document.createElement('style');
    style.textContent = SAVE_STYLE + PASSKEY_STYLE;
    const card = document.createElement('div');
    card.className = 'card';
    card.dataset.state = 'entering';
    card.setAttribute('role', 'dialog');
    card.setAttribute('aria-label', 'Passkey');
    const el = (tag, className, ...children) => {
      const n = document.createElement(tag);
      n.className = className;
      n.append(...children);
      return n;
    };
    const seen = watchVisible(card);
    let poll;
    const shut = () => {
      clearInterval(poll);
      seen.stop();
      if (prompt?.id === id) prompt = null;
      card.dataset.state = 'leaving';
      setTimeout(() => hostEl.remove(), 170);
    };
    const refuse = () => (shut(), answer(id, { error: NOT_ALLOWED }));
    prompt = { id, close: shut, refuse };
    const error = el('div', 'error');
    error.setAttribute('role', 'alert');
    const on = (b, run) =>
      b.addEventListener('click', (e) => {
        if (!e.isTrusted || b.disabled || fresh()) return;
        if (!seen.visible) return void (error.textContent = 'Something on the page is covering this. Scroll or close it, then try again.');
        run();
      });
    const work = async (run) => {
      error.textContent = '';
      for (const b of shadow.querySelectorAll('button')) b.disabled = true;
      try {
        await run();
        shut();
      } catch (e) {
        error.textContent = e.message;
        for (const b of shadow.querySelectorAll('button')) b.disabled = false;
      }
    };
    const make = async () => {
      const res = await ask({ type: 'keys:page-passkey-create', body });
      if (res?.ok) return answer(id, { result: res.result });
      if (res?.code === 'HAS_PASSKEY') return answer(id, { error: { name: 'InvalidStateError', message: 'A passkey for this account is already saved.' } });
      throw new Error(res?.code === 'LOCKED' ? 'Keys is locked. Unlock it, then press Save again.' : (res?.error ?? 'Couldn’t save the passkey'));
    };

    const draw = () => {
      const locked = state === 'locked';
      const x = el('button', 'x', svg(['M18 6 6 18', 'm6 6 12 12']));
      x.setAttribute('aria-label', 'Close');
      on(x, refuse);
      const title = locked ? 'Keys is locked' : making ? 'Save a passkey in Keys?' : 'Sign in with a passkey';
      const sub = locked ? `Unlock it to ${making ? 'save' : 'use'} a passkey` : making && body.userName ? `${body.userName} · ${body.rpId}` : body.rpId;
      const head = el('div', 'head', el('div', 'text', el('div', 'title', title), el('div', 'sub', sub)), x);
      const other = el('button', 'btn ghost', 'Use something else');
      on(other, () => (shut(), elsewhere()));
      const row = el('div', 'row', other);
      const view = el('div', 'view', head);
      if (!locked && !making) {
        const list = el('div', 'picks');
        for (const p of passkeys) {
          const b = option({ title: p.title, sub: p.username, icon: p.icon });
          on(b, () => void work(() => sign(p.credentialId)));
          list.append(b);
        }
        view.append(list);
      } else {
        const main = el('button', 'btn primary', locked ? 'Unlock' : 'Save');
        main.style.marginLeft = 'auto';
        on(main, () => void (locked ? ask({ type: 'keys:open-popup' }) : work(make)));
        row.append(main);
      }
      view.append(row, error);
      card.replaceChildren(view);
    };
    draw();
    if (state === 'locked') {
      // Carries on by itself once Keys is unlocked, wherever that happens.
      poll = setInterval(async () => {
        const res = await ask({ type: 'keys:page-passkeys', body });
        if (prompt?.id !== id || !res?.ok || res.result.state !== 'unlocked') return;
        clearInterval(poll);
        ({ state, passkeys } = res.result);
        if (!making && !passkeys.length) return void (shut(), elsewhere());
        error.textContent = '';
        shownAt = performance.now();
        draw();
      }, 1500);
    }
    card.addEventListener('keydown', (e) => e.key === 'Escape' && e.isTrusted && refuse());
    shadow.append(style, card);
    (document.querySelector('dialog[open]') ?? document.documentElement).append(hostEl);
    if (hostEl.showPopover) {
      hostEl.setAttribute('popover', 'manual');
      try {
        hostEl.showPopover();
      } catch {
        /* z-index alone */
      }
    }
    requestAnimationFrame(() => requestAnimationFrame(() => card.dataset.state === 'entering' && delete card.dataset.state));
  }

  const PASSKEY_STYLE = `
    .picks { display: grid; gap: 2px; max-height: 248px; margin: 12px -8px 0; overflow-y: auto; }
    .picks button { all: unset; box-sizing: border-box; display: flex; align-items: center; gap: 10px; width: 100%; min-height: 46px;
      padding: 6px 8px; border-radius: 10px; cursor: pointer; }
    .picks button:hover, .picks button:focus-visible { background: var(--hover); }
    .picks button[disabled] { opacity: .55; cursor: default; }
    .picks .tile { flex: none; display: grid; place-items: center; width: 32px; height: 32px; overflow: hidden; border: 1px solid var(--line);
      border-radius: 9px; color: var(--muted); font-size: 13px; font-weight: 600; }
    .picks .tile img { width: 100%; height: 100%; object-fit: cover; }
    .picks .text { display: grid; }
    .picks .title { font-size: 13.5px; font-weight: 550; }
    .picks .title, .picks .sub { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .picks .sub { margin: 0; }
    .picks + .row { margin-top: 10px; }`;

  // ------------------------------------------------------------------ events

  document.addEventListener(
    'focusin',
    (e) => {
      const el = e.composedPath()[0]; // the real input, even inside a web component
      if (el instanceof HTMLInputElement) maybeOffer(el);
    },
    true,
  );
  // Focus moving between two fields of one web component never reaches the document: look after each click and Tab.
  const checkShadowFocus = () =>
    setTimeout(() => {
      const el = deepActive();
      if (!(el?.getRootNode() instanceof ShadowRoot)) return;
      if (host && el !== field && el !== host) close();
      if (!host && el instanceof HTMLInputElement) maybeOffer(el);
    }, 0);
  document.addEventListener('mousedown', (e) => e.isTrusted && checkShadowFocus(), true);
  document.addEventListener('keydown', (e) => e.isTrusted && e.key === 'Tab' && checkShadowFocus(), true);
  document.addEventListener('pointerdown', (e) => e.isTrusted && (gesture = { at: performance.now(), target: e.composedPath()[0], tab: false }), true);
  document.addEventListener('keydown', (e) => e.isTrusted && e.key === 'Tab' && (gesture = { at: performance.now(), target: null, tab: true }), true);
  document.addEventListener(
    'focusout',
    (e) => {
      if (!alive() || !host) return;
      // Focus moving from the field into the menu (arrow keys) keeps it open; anything else closes it.
      setTimeout(() => {
        const active = deepActive();
        if (host && active !== field && active !== host) close();
      }, 0);
    },
    true,
  );
  // Clicking an already-focused field (after Escape, say) brings the menu back.
  document.addEventListener(
    'mousedown',
    (e) => {
      if (!alive()) return;
      const el = e.composedPath()[0];
      if (host && !e.composedPath().includes(host) && el !== field) close();
      if (!host && e.isTrusted && el instanceof HTMLInputElement && el === deepActive()) maybeOffer(el, true);
    },
    true,
  );
  document.addEventListener(
    'keydown',
    (e) => {
      if (!alive() || e.composedPath()[0] !== field || !(field instanceof HTMLInputElement)) return;
      if (e.key === 'Escape' && host) {
        // Dismiss the menu only; the page's own Escape (closing its sign-in dialog, say) mustn't fire.
        e.preventDefault();
        e.stopPropagation();
        close();
      } else if (e.key === 'ArrowDown' && !e.altKey && !e.metaKey && !e.ctrlKey) {
        if (host) {
          e.preventDefault();
          e.stopPropagation();
          root.querySelector('.list button, button')?.focus();
        } else if (e.isTrusted && deepActive() === field) maybeOffer(field, true);
      }
    },
    true,
  );
  window.addEventListener('scroll', () => alive() && host && place(), true);
  window.addEventListener('resize', () => alive() && host && place());

  // What the person typed themselves; a username typed on an earlier step of a sign-in is remembered.
  document.addEventListener(
    'input',
    (e) => {
      const el = e.composedPath()[0];
      if (!e.isTrusted || !(el instanceof HTMLInputElement)) return;
      typed.set(el, el.value);
      keysFilled.delete(el);
      if (typeOf(el) === 'password') secret.add(el);
      if (host && el === field) close(); // typing it themselves: the menu would only cover the next field
      if (isUsernameField(el, false) && el.value.trim()) lastUsername = el.value.trim();
    },
    true,
  );
  // Kept by the extension for this tab too, since the password step is often a new page.
  const keepUsername = () => lastUsername && void ask({ type: 'keys:page-username', username: lastUsername });
  document.addEventListener('change', (e) => e.isTrusted && keepUsername(), true);
  window.addEventListener('pagehide', keepUsername); // a web component's change event never gets out of it

  // Sending a login form: a real submit, Enter in a field, or a click on its button
  // (many sites sign in with script instead of submitting the form).
  // Only the person's own submit counts: a page dispatching one from script can't make Keys check values.
  document.addEventListener('submit', (e) => e.isTrusted && alive() && capture(e.target), true);
  document.addEventListener(
    'keydown',
    (e) => {
      const el = e.composedPath()[0];
      if (e.isTrusted && alive() && e.key === 'Enter' && el instanceof HTMLInputElement && (isPassword(el) || loginKind(el) !== null)) capture(el);
    },
    true,
  );
  document.addEventListener(
    'click',
    (e) => {
      if (!alive() || !e.isTrusted) return;
      const b = e.composedPath()[0]?.closest?.('button, input[type="submit"], [role="button"]');
      if (!b || b.closest('keys-autofill, keys-save, keys-passkey')) return;
      const label = `${b.textContent} ${b.getAttribute('value') ?? ''} ${b.getAttribute('aria-label') ?? ''}`.toLowerCase();
      if (b.type === 'submit' || /sign ?in|log ?in|continue|next|sign ?up|register|create|submit/.test(label)) capture(b, true);
    },
    true,
  );
  // After a sign-in the page usually changes: the new page shows the question still waiting for this tab.
  const showPending = (arriving) => ask({ type: 'keys:page-pending' }).then((res) => {
    const offer = res?.ok && res.result.offer;
    if (!offer) return;
    if (arriving && res.result.samePage && inputsIn(document).some(isPassword)) {
      void ask({ type: 'keys:page-dismiss', offerId: offer.id });
      return;
    }
    showSave(offer);
  });
  if (TOP) void showPending(true);

  // A field focused before this script loaded (autofocus) gets the menu on the person's first click or ↓ in it.

  document.addEventListener('contextmenu', (e) => e.isTrusted && (clicked = e.composedPath()[0]), true);

  // From the worker: the popup's "Fill" button, the shortcut and the right-click menu.
  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (!alive()) return false;
    switch (msg?.type) {
      case 'keys:fill': {
        // The tab may have moved to another site while Keys was answering: never fill there.
        if (msg.origin !== location.origin) return sendResponse({ filled: false }), false;
        const active = deepActive();
        const kind = active instanceof HTMLInputElement ? loginKind(active) : null;
        sendResponse(fill(['strong', 'loose', 'otp'].includes(kind) ? active : null, msg));
        return false;
      }
      case 'keys:fill-wallet':
        sendResponse(msg.origin === location.origin ? fillWallet(null, msg.item) : { filled: false });
        return false;
      case 'keys:menu':
        if (msg.what === 'password') return sendResponse({ shown: useNewPassword() }), false;
        void openMenu(msg.what, msg.clicked === true).then((shown) => sendResponse({ shown }));
        return true;
      case 'keys:offer':
        if (TOP) void showPending(false);
        return false;
      default:
        return false;
    }
  });
})();
