import { useCallback, useEffect, useRef } from 'react';
import { api, ApiError } from './api.ts';
import { normalizeIcon } from './icon.ts';
import { safeHref } from './util.ts';
import type { Entry, EntrySummary } from '../shared/types.ts';

const AT_ONCE = 2;
const FLUSH_MS = 400;
const TYPING_DELAY_MS = 350;

export async function loadSiteIcon(url: string): Promise<string> {
  return normalizeIcon((await api.siteIcon(url)).icon);
}

export function siteIconOrigin(value: string): string {
  const href = safeHref(value.trim());
  if (!href) return '';
  const { hostname, origin } = new URL(href);
  // Wait for a qualified host instead of looking up partial input like "git".
  return hostname.replace(/\.$/, '').includes('.') || hostname.startsWith('[') ? origin : '';
}

export function useDraftSiteIcon(origin: string, onLoaded: (origin: string, icon: string) => void) {
  const request = useRef<{ origin: string; icon: Promise<string> } | null>(null);
  const latest = useRef(onLoaded);
  latest.current = onLoaded;

  const load = useCallback((site: string) => {
    if (request.current?.origin !== site) {
      request.current = { origin: site, icon: loadSiteIcon(site).catch(() => '') };
    }
    return request.current.icon;
  }, []);

  useEffect(() => {
    if (!origin) return;
    let active = true;
    const timer = window.setTimeout(async () => {
      const icon = await load(origin);
      if (active && icon) latest.current(origin, icon);
    }, TYPING_DELAY_MS);
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [origin, load]);

  return load;
}

/**
 * Gives logins their website's icon by default. Any login with a website and no
 * icon yet ('' — not 'none', which means the user picked the letter) is fetched
 * once per session, a couple at a time. Failures are left alone until next
 * unlock, so an offline session doesn't keep retrying.
 *
 * Results arrive in batches (one list update every few hundred ms, not one per icon), and the
 * queue stops for good when the vault locks or this unmounts.
 */
export function useSiteIcons(entries: EntrySummary[] | null, enabled: boolean, onUpdated: (entries: Entry[]) => void) {
  const tried = useRef(new Set<string>());
  const queue = useRef<EntrySummary[]>([]);
  const running = useRef(0);
  const stopped = useRef(false);
  const done = useRef<Entry[]>([]);
  const flushTimer = useRef<number | undefined>(undefined);
  const latest = useRef(onUpdated);
  latest.current = onUpdated;
  const active = useRef(enabled);
  active.current = enabled;

  useEffect(() => {
    stopped.current = false;
    return () => {
      stopped.current = true;
      window.clearTimeout(flushTimer.current);
    };
  }, []);

  useEffect(() => {
    if (!enabled || !entries) return;
    for (const e of entries) {
      const attempt = `${e.id}:${e.url}`;
      if (e.type === 'login' && e.icon === '' && e.url.trim() && !tried.current.has(attempt)) {
        tried.current.add(attempt);
        queue.current.push(e);
      }
    }
    const flush = () => {
      flushTimer.current = undefined;
      if (stopped.current || !done.current.length) return;
      const batch = done.current;
      done.current = [];
      latest.current(batch);
    };
    const next = () => {
      while (active.current && !stopped.current && running.current < AT_ONCE && queue.current.length) {
        const e = queue.current.shift()!;
        running.current++;
        void (async () => {
          try {
            const icon = await loadSiteIcon(e.url);
            if (stopped.current) return;
            if (!active.current) {
              queue.current.unshift(e);
              return;
            }
            done.current.push(await api.setIcon(e.id, icon, e.url));
            flushTimer.current ??= window.setTimeout(flush, FLUSH_MS);
          } catch (err) {
            // Locked: stop asking (each request would only fail and announce the lock again).
            if (err instanceof ApiError && err.code === 'LOCKED') stopped.current = true;
            /* otherwise no icon for this site, or offline: it keeps its letter */
          } finally {
            running.current--;
            next();
          }
        })();
      }
    };
    next();
  }, [entries, enabled]);
}
