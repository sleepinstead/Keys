// Updates for the Mac app (mac/). Its server downloads a new version in the background and these
// show it: a toast with Install / Not now / Skip, and "Check for updates" in Settings. In the
// browser the server has no updater (404), so neither appears.
import { useCallback, useEffect, useState } from 'react';
import { api, ApiError } from './api.ts';
import type { UpdateStatus } from './api.ts';
import { Button } from './components/ui.tsx';

const CHANGED = 'keys:update-changed';
const POLL_MS = 60_000;
const QUICK_MS = 3_000;

/** The updater's state, refreshed every minute and after any action. Null: no updater here. */
export function useUpdates() {
  const [status, setStatus] = useState<UpdateStatus | null>(null);
  const [available, setAvailable] = useState(true);

  const refresh = useCallback(async () => {
    try {
      setStatus(await api.update());
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) setAvailable(false);
    }
  }, []);

  // Quick looks while something is on its way (the first check runs a few seconds after launch,
  // then the download), a slow one otherwise.
  const busy = !status || status.state === 'downloading' || status.state === 'installing';
  const [started] = useState(() => Date.now());
  useEffect(() => {
    if (!available) return;
    void refresh();
    window.addEventListener(CHANGED, refresh);
    return () => window.removeEventListener(CHANGED, refresh);
  }, [available, refresh]);
  useEffect(() => {
    if (!available) return;
    const quick = busy || status?.state === 'none' && Date.now() - started < 60_000;
    const timer = window.setTimeout(() => void refresh(), quick ? QUICK_MS : POLL_MS);
    return () => window.clearTimeout(timer);
  }, [available, busy, refresh, started, status]);

  const act = useCallback(async (action: 'install' | 'later' | 'skip' | 'check') => {
    const next = await api.updateAction(action);
    setStatus(next);
    window.dispatchEvent(new Event(CHANGED));
    return next;
  }, []);

  return { status: available ? status : null, act };
}

/** Bottom-right card once an update is downloaded. */
export function UpdateToast() {
  const { status, act } = useUpdates();
  const [error, setError] = useState('');
  if (!status) return null;
  const installing = status.state === 'installing';
  if (!(status.state === 'ready' && !status.dismissed) && !installing && !error) return null;

  const run = (action: 'install' | 'later' | 'skip') => {
    setError('');
    act(action).catch((err: unknown) => setError(err instanceof Error ? err.message : 'The update couldn’t be installed'));
  };

  return (
    <section className="update-toast" aria-label="Update available" aria-live="polite">
      <h2>Keys {status.version}</h2>
      <p>{error || (installing ? 'Restarting…' : 'Ready to install.')}</p>
      {!installing && (
        <div className="update-toast-actions">
          <button type="button" onClick={() => run('skip')}>Skip</button>
          <button type="button" onClick={() => run('later')}>Later</button>
          <button type="button" className="update-toast-primary" onClick={() => run('install')}>Restart</button>
        </div>
      )}
    </section>
  );
}

/** The "Updates" row in Settings. */
export function UpdatesRow({ updates }: { updates: ReturnType<typeof useUpdates> }) {
  const { status, act } = updates;
  const [checking, setChecking] = useState(false);
  const [note, setNote] = useState('');
  if (!status) return null;

  const check = async () => {
    setChecking(true);
    setNote('');
    try {
      const next = await act('check');
      if (next.state === 'none') setNote('You’re up to date.');
      if (next.state === 'error') setNote(`Couldn’t check: ${next.error ?? 'unknown error'}`);
    } catch {
      setNote('Couldn’t check for updates.');
    } finally {
      setChecking(false);
    }
  };

  let desc = note || `You have Keys ${status.current ?? ''}.`;
  if (status.state === 'downloading') desc = `Downloading Keys ${status.version}…`;
  if (status.state === 'ready') desc = `Keys ${status.version} is ready to install.`;
  if (status.state === 'installing') desc = `Installing Keys ${status.version}…`;

  return (
    <div className="setting-row">
      <div>
        <div className="setting-label">Updates</div>
        <div className="setting-desc">{desc}</div>
      </div>
      {status.state === 'ready' ? (
        <Button size="sm" variant="primary" onClick={() => void act('install')}>Install and restart</Button>
      ) : (
        <Button size="sm" variant="outline" loading={checking} disabled={status.state === 'downloading' || status.state === 'installing'} onClick={() => void check()}>
          Check for updates
        </Button>
      )}
    </div>
  );
}
