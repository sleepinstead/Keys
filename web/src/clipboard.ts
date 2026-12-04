// Clipboard clearing is best-effort. Never overwrite text that replaced our copy.

let timer: number | undefined;
let pending: Promise<string> | null = null;
let copySequence = 0;

async function digest(text: string): Promise<string> {
  const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
}

async function wipe(expected: Promise<string>): Promise<void> {
  if (pending !== expected) return;
  if (!document.hasFocus()) {
    window.addEventListener('focus', () => void wipe(expected), { once: true });
    return;
  }
  try {
    const current = await navigator.clipboard.readText();
    if (await digest(current) === await expected && pending === expected) {
      await navigator.clipboard.writeText('');
    }
  } catch {
    // Clipboard access can be denied or unavailable.
  } finally {
    if (pending === expected) pending = null;
  }
}

export async function copyText(text: string, clearAfterSeconds: number): Promise<void> {
  const sequence = ++copySequence;
  await navigator.clipboard.writeText(text);
  if (sequence !== copySequence) return;
  window.clearTimeout(timer);
  timer = undefined;
  pending = null;
  if (clearAfterSeconds <= 0) return;
  const expected = digest(text).catch(() => '');
  pending = expected;
  timer = window.setTimeout(() => {
    timer = undefined;
    void wipe(expected);
  }, clearAfterSeconds * 1000);
}

/** Called on lock. */
export function clearClipboardNow(): void {
  if (!pending) return;
  window.clearTimeout(timer);
  timer = undefined;
  void wipe(pending);
}
