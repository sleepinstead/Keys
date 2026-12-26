// Passkeys on web pages, part one: runs as part of the page and stands in front of the browser's own
// passkey calls. It decides nothing: content.js shows Keys' prompt and the worker talks to Keys, which
// checks the site's address itself. Without an answer from Keys, the browser's own passkeys are used.

(() => {
  const container = window.CredentialsContainer?.prototype;
  if (window.top !== window || !container || !window.PublicKeyCredential || !isSecureContext) return;
  const native = { create: container.create, get: container.get };
  const post = window.postMessage.bind(window);
  const NativeError = window.DOMException;

  const encode = (source) => {
    const bytes = ArrayBuffer.isView(source) ? new Uint8Array(source.buffer, source.byteOffset, source.byteLength) : new Uint8Array(source);
    let text = '';
    for (const b of bytes) text += String.fromCharCode(b);
    return btoa(text).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  };
  const decode = (text) => Uint8Array.from(atob(text.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0)).buffer;

  /** Asks Keys' part of the page. Null means "not Keys": nobody there, or the person chose something else. */
  function ask(kind, body, signal) {
    return new Promise((resolve, reject) => {
      const id = crypto.randomUUID();
      const started = performance.now();
      let heard = false;
      const finish = (run, value) => {
        window.removeEventListener('message', onMessage);
        signal?.removeEventListener('abort', onAbort);
        clearInterval(knock);
        run(value);
      };
      const onMessage = (e) => {
        const m = e.data;
        if (e.source !== window || m?.keysPasskey !== 'answer' || m.id !== id) return;
        if (m.heard) heard = true;
        else if (m.error) finish(reject, new NativeError(m.error.message, m.error.name));
        else finish(resolve, m.result ?? null);
      };
      const onAbort = () => {
        post({ keysPasskey: 'cancel', id }, location.origin);
        finish(reject, signal.reason);
      };
      // content.js arrives once the page has been read: keep knocking until then.
      const send = () => {
        if (heard) return;
        if (document.readyState === 'complete' && performance.now() - started > 1000) return finish(resolve, null);
        post({ keysPasskey: 'ask', id, kind, body }, location.origin);
      };
      window.addEventListener('message', onMessage);
      signal?.addEventListener('abort', onAbort);
      const knock = setInterval(send, 150);
      send();
    });
  }

  const own = (proto, values) => Object.create(proto, Object.fromEntries(Object.entries(values).map(([k, value]) => [k, { value, enumerable: true }])));

  function credential(answer, response, extensions) {
    const json = Object.fromEntries(Object.entries(answer).filter(([k, v]) => k !== 'credentialId' && v));
    return own(PublicKeyCredential.prototype, {
      id: answer.credentialId,
      rawId: decode(answer.credentialId),
      type: 'public-key',
      authenticatorAttachment: 'platform',
      response,
      getClientExtensionResults: () => extensions,
      toJSON: () => ({ id: answer.credentialId, rawId: answer.credentialId, type: 'public-key', authenticatorAttachment: 'platform', clientExtensionResults: extensions, response: json }),
    });
  }

  function created(answer, options) {
    const transports = ['internal', 'hybrid'];
    const response = own(AuthenticatorAttestationResponse.prototype, {
      clientDataJSON: decode(answer.clientDataJSON),
      attestationObject: decode(answer.attestationObject),
      getAuthenticatorData: () => decode(answer.authenticatorData),
      getPublicKey: () => decode(answer.publicKey),
      getPublicKeyAlgorithm: () => -7,
      getTransports: () => [...transports],
    });
    return credential({ ...answer, transports, publicKeyAlgorithm: -7 }, response, options.extensions?.credProps ? { credProps: { rk: true } } : {});
  }

  function signed(answer) {
    const response = own(AuthenticatorAssertionResponse.prototype, {
      clientDataJSON: decode(answer.clientDataJSON),
      authenticatorData: decode(answer.authenticatorData),
      signature: decode(answer.signature),
      userHandle: answer.userHandle ? decode(answer.userHandle) : null,
    });
    return credential(answer, response, {});
  }

  const ids = (list) => [...(list ?? [])].map((c) => encode(c.id));

  async function create(options) {
    const pk = options?.publicKey;
    const algorithms = [...(pk?.pubKeyCredParams ?? [])];
    // A security key was asked for, or a kind of key Keys doesn't make: not for Keys.
    if (!pk || options.mediation === 'conditional' || pk.authenticatorSelection?.authenticatorAttachment === 'cross-platform' || (algorithms.length && !algorithms.some((p) => p.alg === -7))) {
      return native.create.call(this, options);
    }
    options.signal?.throwIfAborted();
    const answer = await ask(
      'create',
      {
        rpId: pk.rp?.id ?? location.hostname,
        challenge: encode(pk.challenge),
        credentials: ids(pk.excludeCredentials),
        userHandle: encode(pk.user.id),
        userName: String(pk.user.name ?? ''),
        userDisplayName: String(pk.user.displayName ?? ''),
      },
      options.signal,
    );
    return answer ? created(answer, pk) : native.create.call(this, options);
  }

  async function get(options) {
    const pk = options?.publicKey;
    if (!pk) return native.get.call(this, options);
    options.signal?.throwIfAborted();
    const body = { rpId: pk.rpId ?? location.hostname, challenge: encode(pk.challenge), credentials: ids(pk.allowCredentials) };
    if (options.mediation !== 'conditional') {
      const answer = await ask('get', body, options.signal);
      return answer ? signed(answer) : native.get.call(this, options);
    }
    // Offered inside the sign-in field: Keys' menu and the browser's own list wait side by side.
    const [ours, theirs] = [new AbortController(), new AbortController()];
    const stop = () => (ours.abort(options.signal.reason), theirs.abort(options.signal.reason));
    options.signal?.addEventListener('abort', stop);
    try {
      return await Promise.race([
        ask('conditional', body, ours.signal).then((answer) => (answer ? signed(answer) : new Promise(() => {}))),
        native.get.call(this, { ...options, signal: theirs.signal }),
      ]);
    } finally {
      options.signal?.removeEventListener('abort', stop);
      ours.abort(new NativeError('Finished', 'AbortError'));
      theirs.abort(new NativeError('Finished', 'AbortError'));
    }
  }

  // Bad options must fail the way the browser fails them: the real call says what's wrong.
  const careful = (mine, original) =>
    function (options) {
      return mine.call(this, options).catch((e) => (e instanceof TypeError ? original.call(this, options) : Promise.reject(e)));
    };
  for (const [name, mine] of [['create', create], ['get', get]]) {
    Object.defineProperty(container, name, { value: Object.defineProperty(careful(mine, native[name]), 'name', { value: name }), configurable: true, enumerable: true, writable: true });
  }
})();
