import { randomToken, safeEqual } from './crypto.ts';

/** Longer than any pause of a busy server, shorter than a nap worth protecting. */
const SLEEP_MS = 30_000;

/**
 * Holds the decrypted vault key in memory for exactly one session.
 * The key is zeroed on lock, idle timeout, or process exit; it never touches disk.
 */
export class SessionManager {
  private key: Buffer | null = null;
  private token: string | null = null;
  private lastActivity = 0;
  private lastTick = Date.now();
  private readonly idleMs: () => number;
  private readonly lockOnSleep: () => boolean;
  private readonly timer: NodeJS.Timeout;
  private readonly listeners = new Set<() => void>();
  private readonly openListeners = new Set<() => void>();

  constructor(idleMs: () => number, lockOnSleep: () => boolean = () => true) {
    this.idleMs = idleMs;
    this.lockOnSleep = lockOnSleep;
    this.timer = setInterval(() => this.tick(), 1000);
    this.timer.unref();
  }

  /** Starts a new session, replacing (and invalidating) any existing one. */
  open(key: Buffer): string {
    this.lock();
    this.key = key;
    this.token = randomToken();
    this.lastActivity = Date.now();
    for (const fn of this.openListeners) fn();
    return this.token;
  }

  /** Swaps in a new vault key (after a password change) and keeps the same session. */
  rekey(key: Buffer): void {
    if (!this.key) {
      key.fill(0);
      return;
    }
    this.key.fill(0);
    this.key = key;
    for (const fn of this.openListeners) fn();
  }

  onOpen(fn: () => void): void {
    this.openListeners.add(fn);
  }

  get unlocked(): boolean {
    return this.key !== null;
  }

  /** Returns the vault key if `token` is the live session. Optionally counts as activity. */
  authorize(token: string | undefined, touch = true): Buffer | null {
    this.expireIfIdle();
    if (!this.key || !this.token || !token || !safeEqual(token, this.token)) return null;
    if (touch) this.lastActivity = Date.now();
    return this.key;
  }

  /**
   * The vault key while Keys is unlocked, for the browser extension (which has no session token
   * of its own). Optionally counts as activity.
   */
  peek(touch: boolean): Buffer | null {
    this.expireIfIdle();
    if (!this.key) return null;
    if (touch) this.lastActivity = Date.now();
    return this.key;
  }

  expiresAt(): number | null {
    return this.key ? this.lastActivity + this.idleMs() : null;
  }

  lock(): void {
    if (this.key) this.key.fill(0);
    const wasUnlocked = this.key !== null;
    this.key = null;
    this.token = null;
    if (wasUnlocked) for (const fn of this.listeners) fn();
  }

  onLock(fn: () => void): void {
    this.listeners.add(fn);
  }

  /** The clock jumping ahead means the computer slept: don't wake up unlocked, unless Settings says so. */
  tick(now = Date.now()): void {
    const slept = now - this.lastTick > SLEEP_MS;
    this.lastTick = now;
    this.expireIfIdle();
    if (slept && this.key && this.lockOnSleep()) this.lock();
  }

  private expireIfIdle(): void {
    if (!this.key) return;
    try {
      if (Date.now() - this.lastActivity < this.idleMs()) return;
    } catch {
      /* the database became unreachable (a removed drive, say): lock rather than crash in a timer */
    }
    this.lock();
  }

  dispose(): void {
    clearInterval(this.timer);
    this.lock();
  }
}
