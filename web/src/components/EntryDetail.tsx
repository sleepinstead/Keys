import { useEffect, useMemo, useRef, useState } from 'react';
import type { ReactNode } from 'react';
import { AnimatePresence, motion } from 'motion/react';
import { ArrowLeft, Check, ChevronDown, Copy, CreditCard, Download, ExternalLink, Eye, EyeOff, KeyRound, Paperclip, Pencil, Star, Timer, Trash2, TriangleAlert } from 'lucide-react';
import { api, errorMessage } from '../api.ts';
import { undoDelete, useConfirm, useCopy, useSettings, useToast } from '../context.tsx';
import { collapse, quick } from '../motion.ts';
import { detailFields } from '../../shared/details.ts';
import { MAX_FILE_BYTES, MAX_FILES } from '../../shared/types.ts';
import { codeFor, parseTotp, totpCode } from '../../shared/totp.ts';
import type { Attachment, Category, Entry, StrengthResult } from '../../shared/types.ts';
import { downloadFile, FIELD_LABELS, fileBase64, formatDate, formatSize, hostname, safeHref, timeAgo, TYPE_LABELS } from '../util.ts';
import { Button, CopyButton, FolderIcon, IconButton, Monogram, SecretText, STRENGTH_TONE, STRENGTH_WORDS, Spinner, Tooltip } from './ui.tsx';

const MASK = '••••••••••••';

function Row({ label, extra, children, actions }: { label: string; extra?: ReactNode; children: ReactNode; actions?: ReactNode }) {
  return (
    <div className="row">
      <div className="row-main">
        <div className="row-label">
          {label}
          {extra}
        </div>
        <div className="row-value">{children}</div>
      </div>
      {actions && <div className="row-actions">{actions}</div>}
    </div>
  );
}

function SecretRow({ label, value, what, extra }: { label: string; value: string; what: string; extra?: ReactNode }) {
  const [shown, setShown] = useState(false);
  const copy = useCopy();
  useEffect(() => setShown(false), [value]);
  return (
    <Row
      label={label}
      extra={extra}
      actions={
        <>
          <IconButton label={shown ? `Hide ${what}` : `Reveal ${what}`} onClick={() => setShown(!shown)} aria-pressed={shown}>
            {shown ? <EyeOff size={16} /> : <Eye size={16} />}
          </IconButton>
          <CopyButton label={`Copy ${what}`} onCopy={() => copy(value, what)} />
        </>
      }
    >
      {shown ? <SecretText value={value} /> : <span className="masked">{MASK}</span>}
    </Row>
  );
}

function PlainRow({ label, value, what }: { label: string; value: string; what: string }) {
  const copy = useCopy();
  return (
    <Row label={label} actions={<CopyButton label={`Copy ${what}`} onCopy={() => copy(value, what, false)} />}>
      {value}
    </Row>
  );
}

/** The live two-factor code, with a ring that empties as it runs out. */
function TotpRow({ value }: { value: string }) {
  const copy = useCopy();
  const spec = useMemo(() => parseTotp(value), [value]);
  const [now, setNow] = useState(Date.now());
  const [code, setCode] = useState('');
  const step = spec ? Math.floor(now / 1000 / spec.period) : 0;
  useEffect(() => {
    const t = window.setInterval(() => setNow(Date.now()), 250);
    return () => window.clearInterval(t);
  }, []);
  useEffect(() => {
    let live = true;
    if (spec) void totpCode(spec, step * spec.period * 1000).then((c) => live && setCode(c));
    return () => {
      live = false;
    };
  }, [spec, step]);
  if (!spec) return <Row label="Two-factor code">This key can’t be read. Edit the item and paste it again.</Row>;
  const left = spec.period - (now / 1000 - step * spec.period);
  const half = Math.ceil(code.length / 2);
  return (
    <Row label="Two-factor code" actions={<CopyButton label="Copy two-factor code" onCopy={async () => copy(await totpCode(spec), 'two-factor code')} />}>
      <span className="totp">
        <span className="secret totp-code">{code.length > 5 ? `${code.slice(0, half)} ${code.slice(half)}` : code}</span>
        <span className="totp-left" data-low={left <= 5 || undefined}>
          <svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
            <circle className="totp-track" cx="8" cy="8" r="6" pathLength="1" />
            <circle className="totp-ring" cx="8" cy="8" r="6" pathLength="1" strokeDasharray="1" strokeDashoffset={1 - left / spec.period} />
          </svg>
          {Math.ceil(left)}s
        </span>
      </span>
    </Row>
  );
}

/** Files kept with the item: add, save to disk, remove. */
function Files({ entry, onChanged }: { entry: Entry; onChanged: (e: Entry) => void }) {
  const [busy, setBusy] = useState(false);
  const input = useRef<HTMLInputElement>(null);
  const toast = useToast();
  const confirm = useConfirm();
  const run = async (work: () => Promise<void>) => {
    setBusy(true);
    try {
      await work();
    } catch (err) {
      toast(errorMessage(err), 'error');
    } finally {
      setBusy(false);
    }
  };
  const add = (file: File) => {
    if (file.size > MAX_FILE_BYTES) return toast('Files can be up to 10 MB', 'error');
    void run(async () => {
      onChanged(await api.addFile(entry.id, file.name, await fileBase64(file)));
      toast(`Attached ${file.name}`);
    });
  };
  const save = (f: Attachment) =>
    void run(async () => {
      const { data } = await api.readFile(entry.id, f.id);
      downloadFile(f.name, 'application/octet-stream', Uint8Array.from(atob(data), (c) => c.charCodeAt(0)));
    });
  const remove = async (f: Attachment) => {
    if (!(await confirm({ title: `Delete ${f.name}?`, body: 'The file is removed from this item. This can’t be undone.', confirmLabel: 'Delete file', danger: true }))) return;
    void run(async () => onChanged(await api.removeFile(entry.id, f.id)));
  };
  return (
    <div className="group">
      {entry.attachments.map((f) => (
        <Row
          key={f.id}
          label={formatSize(f.size)}
          actions={
            <>
              <IconButton label={`Save ${f.name}`} disabled={busy} onClick={() => save(f)}>
                <Download size={16} />
              </IconButton>
              <IconButton label={`Delete ${f.name}`} disabled={busy} onClick={() => void remove(f)}>
                <Trash2 size={16} />
              </IconButton>
            </>
          }
        >
          {f.name}
        </Row>
      ))}
      {entry.attachments.length < MAX_FILES && (
        <button type="button" className="cat-add-btn" disabled={busy} onClick={() => input.current?.click()}>
          {busy ? <Spinner size={15} /> : <Paperclip size={15} />}
          <span>Attach a file</span>
        </button>
      )}
      <input
        ref={input}
        type="file"
        hidden
        onChange={(e) => {
          const file = e.target.files?.[0];
          e.target.value = '';
          if (file) add(file);
        }}
      />
    </div>
  );
}

/** A quick-action button. Copy actions briefly turn into a "Copied" confirmation. */
function QuickAction({ icon, children, onRun }: { icon: ReactNode; children: ReactNode; onRun: () => boolean | void | Promise<boolean | void> }) {
  const [done, setDone] = useState(false);
  const timer = useRef<number>(undefined);
  useEffect(() => () => window.clearTimeout(timer.current), []);
  return (
    <Button
      variant="outline"
      size="sm"
      className={done ? 'btn-done' : undefined}
      icon={<span className="btn-icon-swap" key={done ? 'done' : 'idle'}>{done ? <Check size={14} /> : icon}</span>}
      onClick={async () => {
        const ok = await onRun();
        if (ok !== true) return;
        setDone(true);
        window.clearTimeout(timer.current);
        timer.current = window.setTimeout(() => setDone(false), 1400);
      }}
    >
      {done ? 'Copied' : children}
    </Button>
  );
}

export function EntryDetail({
  entryId,
  categories,
  onEdit,
  onDeleted,
  onChanged,
  onBack,
  version,
}: {
  entryId: string;
  categories: Category[];
  onEdit: (entry: Entry) => void;
  onDeleted: (id: string) => void;
  onChanged: (entry: Entry) => void;
  onBack: () => void;
  /** Bumped after an edit so the detail reloads. */
  version: number;
}) {
  const [entry, setEntry] = useState<Entry | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [historyOpen, setHistoryOpen] = useState(false);
  const confirm = useConfirm();
  const toast = useToast();
  const copy = useCopy();
  const { settings } = useSettings();
  const hideIcons = settings.hideIcons;
  const [strength, setStrength] = useState<StrengthResult | null>(null);
  const shownId = useRef<string | null>(null);
  const current = useRef(entryId); // the selected item, for answers that arrive after a switch
  current.current = entryId;

  // The item on screen stays until the next one (and its strength rating) has fully loaded,
  // then they swap in one go: no spinner flash, and no badges popping in afterwards.
  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const next = await api.entry(entryId);
        const rating =
          next.type === 'login' && next.password
            ? await api.strength(next.password, [next.username, next.title, hostname(next.url)]).catch(() => null)
            : null;
        if (cancelled) return;
        if (shownId.current !== next.id) setHistoryOpen(false);
        shownId.current = next.id;
        setError(null);
        setEntry(next);
        setStrength(rating);
      } catch (err) {
        if (!cancelled) setError(errorMessage(err));
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [entryId, version]);

  if (error) {
    return (
      <section className="detail detail-center">
        <p className="form-error">{error}</p>
      </section>
    );
  }
  if (!entry) {
    return (
      <section className="detail detail-center detail-waiting" aria-busy="true">
        <Spinner size={18} />
      </section>
    );
  }

  const labels = FIELD_LABELS[entry.type];
  const category = categories.find((c) => c.id === entry.categoryId);
  const href = safeHref(entry.url);
  const codes = entry.codes.split(/\r?\n/).map((c) => c.trim()).filter(Boolean);
  const fields = detailFields(entry.type).filter((f) => entry.details[f.key]);
  const hasSite = entry.type !== 'note' && entry.type !== 'card' && entry.type !== 'identity';
  const breached = entry.breach && entry.breach.count > 0;

  async function toggleFavorite() {
    if (!entry) return;
    try {
      // Only the star changes on the server: sending the whole item back could undo a newer edit
      // (say, a password the browser extension saved after this page loaded).
      await api.updateEntries([entry.id], { favorite: !entry.favorite });
      const updated = await api.entry(entry.id);
      onChanged(updated);
      if (current.current === updated.id) setEntry(updated); // the user may have moved on meanwhile
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  async function remove() {
    if (!entry) return;
    try {
      await api.deleteEntry(entry.id);
      toast(`Moved ${entry.title} to Recently deleted`, 'info', undoDelete([entry.id], toast));
      onDeleted(entry.id);
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  const changed = (updated: Entry) => {
    onChanged(updated);
    if (current.current === updated.id) setEntry(updated);
  };

  async function removePasskey(p: Entry['passkeys'][number]) {
    if (!entry) return;
    const ok = await confirm({
      title: `Delete the passkey for ${p.rpId}?`,
      body: 'You won’t be able to sign in with it any more. Remove it from the website too.',
      confirmLabel: 'Delete passkey',
      danger: true,
    });
    if (!ok) return;
    try {
      changed(await api.removePasskey(entry.id, p.credentialId));
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  async function clearHistory() {
    if (!entry) return;
    const ok = await confirm({
      title: 'Clear password history?',
      body: 'Previous passwords for this item will be deleted. The current one stays.',
      confirmLabel: 'Clear history',
      danger: true,
    });
    if (!ok) return;
    try {
      const cleared = await api.clearHistory(entry.id);
      if (current.current === cleared.id) {
        setEntry(cleared);
        setHistoryOpen(false);
      }
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  const strengthChip = strength && (
    <Tooltip content={`Takes ${strength.crackTime} to crack`}>
      <span className="badge" data-tone={STRENGTH_TONE[strength.score]}>
        {STRENGTH_WORDS[strength.score]}
      </span>
    </Tooltip>
  );

  return (
    // While the next item loads, this one stays visible but can't be acted on (Delete would hit the wrong item).
    <section className="detail" aria-labelledby="detail-title" aria-busy={entry.id !== entryId} inert={entry.id !== entryId}>
      <div className="detail-toolbar">
        <IconButton label="Back to list" className="only-narrow" onClick={onBack}>
          <ArrowLeft size={18} />
        </IconButton>
        <div className="toolbar-end">
          <IconButton label={entry.favorite ? 'Remove from favorites' : 'Add to favorites'} onClick={() => void toggleFavorite()} aria-pressed={entry.favorite}>
            <Star size={16} className={entry.favorite ? 'is-fav' : undefined} />
          </IconButton>
          {href && (
            <IconButton label={`Open ${hostname(entry.url)}`} onClick={() => window.open(href, '_blank', 'noopener,noreferrer')}>
              <ExternalLink size={16} />
            </IconButton>
          )}
          <IconButton label="Edit" shortcut="E" onClick={() => onEdit(entry)}>
            <Pencil size={16} />
          </IconButton>
          <span className="toolbar-sep" aria-hidden="true" />
          <IconButton label="Delete item" className="icon-btn-danger" onClick={() => void remove()}>
            <Trash2 size={16} />
          </IconButton>
        </div>
      </div>

      {/* Keyed by item: a new item starts at the top with fresh state, and fades in once. */}
      <div className="detail-scroll" key={entry.id}>
        <div className="detail-layout">
          <header className="hero">
          {!hideIcons[entry.type] && <Monogram title={entry.title} type={entry.type} size="lg" icon={entry.icon} />}
          <div className="hero-text">
            <h1 id="detail-title" className="hero-title">
              {entry.title}
            </h1>
            <p className="hero-meta">
              <span className="badge badge-outline">{TYPE_LABELS[entry.type].one}</span>
              {settings.categoriesEnabled && category && (
                <span className="badge badge-outline">
                  <FolderIcon color={category.color} size={12} />
                  {category.name}
                </span>
              )}
            </p>
          </div>
        </header>

          <div className="detail-main">
        {breached && (
          <div className="notice notice-bad">
            <TriangleAlert size={16} />
            <p>
              <strong>This password appears in data breaches.</strong> It’s been seen {entry.breach!.count.toLocaleString()} times in leaked password
              lists. Change it on the site, then update it here.
            </p>
          </div>
        )}

        {((hasSite && (entry.username || entry.password || entry.url || entry.totp || codes.length > 0)) || fields.length > 0 || entry.customFields.length > 0) && (
          <div className="group">
            {fields.map((f) =>
              f.secret ? (
                <SecretRow key={`${entry.id}:${f.key}`} label={f.label} value={entry.details[f.key]!} what={f.label === 'PIN' ? 'PIN' : f.label.toLowerCase()} />
              ) : (
                <PlainRow key={f.key} label={f.label} value={entry.details[f.key]!} what={f.label.toLowerCase()} />
              ),
            )}
            {hasSite && entry.username && <PlainRow label={labels.username} value={entry.username} what={labels.username.toLowerCase()} />}
            {(entry.type === 'login' || entry.type === 'apiKey') && entry.password && (
              <SecretRow key={entry.id} label={labels.password} value={entry.password} what={labels.password.toLowerCase()} extra={entry.type === 'login' ? strengthChip : undefined} />
            )}
            {entry.type === 'login' && entry.totp && <TotpRow value={entry.totp} />}
            {entry.type === 'recovery' && codes.length > 0 && <CodesRow key={entry.id} codes={codes} />}
            {hasSite && entry.url && (
              <Row
                label={labels.url}
                actions={
                  <>
                    <CopyButton label={`Copy ${labels.url.toLowerCase()}`} onCopy={() => copy(entry.url, labels.url.toLowerCase(), false)} />
                    {href && (
                      <Tooltip content={`Open ${hostname(entry.url)}`}>
                        <a className="icon-btn icon-btn-ghost" href={href} target="_blank" rel="noopener noreferrer" aria-label={`Open ${hostname(entry.url)}`}>
                          <ExternalLink size={16} />
                        </a>
                      </Tooltip>
                    )}
                  </>
                }
              >
                {href ? (
                  <a className="row-link" href={href} target="_blank" rel="noopener noreferrer">
                    {hostname(entry.url)}
                  </a>
                ) : (
                  entry.url
                )}
              </Row>
            )}
            {hasSite &&
              entry.urls.map((u, i) => {
                const to = safeHref(u);
                return (
                  <Row
                    key={`${u}:${i}`}
                    label={labels.url}
                    actions={<CopyButton label={`Copy ${labels.url.toLowerCase()}`} onCopy={() => copy(u, labels.url.toLowerCase(), false)} />}
                  >
                    {to ? (
                      <a className="row-link" href={to} target="_blank" rel="noopener noreferrer">
                        {hostname(u)}
                      </a>
                    ) : (
                      u
                    )}
                  </Row>
                );
              })}
            {entry.customFields.map((f) =>
              f.hidden ? (
                <SecretRow key={`${entry.id}:${f.id}`} label={f.label || 'Field'} value={f.value} what={(f.label || 'field').toLowerCase()} />
              ) : (
                <PlainRow key={f.id} label={f.label || 'Field'} value={f.value} what={(f.label || 'field').toLowerCase()} />
              ),
            )}
          </div>
        )}

        {entry.notes && (
          <div className="group group-pad">
            <div className="row-label">{labels.notes}</div>
            <p className="notes-text">{entry.notes}</p>
          </div>
        )}

        {entry.passkeys.length > 0 && (
          <div className="group">
            {entry.passkeys.map((p) => (
              <Row
                key={p.credentialId}
                label={`Passkey · ${formatDate(p.createdAt)}`}
                actions={
                  <IconButton label={`Delete passkey for ${p.rpId}`} onClick={() => void removePasskey(p)}>
                    <Trash2 size={16} />
                  </IconButton>
                }
              >
                {[p.userName || p.userDisplayName, p.rpId].filter(Boolean).join(' · ')}
              </Row>
            ))}
          </div>
        )}

        <Files key={`files-${entry.id}`} entry={entry} onChanged={changed} />

        {entry.history.length > 0 && (
          <div className="group">
            <button type="button" className="disclosure" aria-expanded={historyOpen} onClick={() => setHistoryOpen(!historyOpen)}>
              <span>Password history</span>
              <span className="badge">{entry.history.length}</span>
              <motion.span className="disclosure-chev" animate={{ rotate: historyOpen ? 180 : 0 }} transition={quick}>
                <ChevronDown size={16} />
              </motion.span>
            </button>
            <AnimatePresence initial={false}>
              {historyOpen && (
                <motion.div className="collapse" {...collapse}>
                  {entry.history.map((h, i) => (
                    <SecretRow key={`${entry.id}:${i}`} label={`Used until ${formatDate(h.changedAt)}`} value={h.password} what="old password" />
                  ))}
                  <div className="collapse-foot">
                    <Button variant="ghost" size="sm" className="text-danger" icon={<Trash2 size={14} />} onClick={clearHistory}>
                      Clear history
                    </Button>
                  </div>
                </motion.div>
              )}
            </AnimatePresence>
          </div>
        )}

          </div>

          <aside className="detail-side" aria-label="Item details">
            {(((entry.type === 'login' || entry.type === 'apiKey') && (entry.username || entry.password || entry.totp)) || entry.details.number || href) && (
              <div className="side-card">
                <h2 className="side-title">Quick actions</h2>
                <div className="side-actions">
                  {entry.username && hasSite && (
                    <QuickAction icon={<Copy size={14} />} onRun={() => copy(entry.username, labels.username.toLowerCase(), false)}>
                      Copy {labels.username.toLowerCase()}
                    </QuickAction>
                  )}
                  {(entry.type === 'login' || entry.type === 'apiKey') && entry.password && (
                    <QuickAction icon={<KeyRound size={14} />} onRun={() => copy(entry.password, labels.password.toLowerCase())}>
                      Copy {labels.password.toLowerCase()}
                    </QuickAction>
                  )}
                  {entry.type === 'login' && entry.totp && (
                    <QuickAction
                      icon={<Timer size={14} />}
                      onRun={async () => {
                        const code = await codeFor(entry.totp);
                        return code ? copy(code, 'two-factor code') : false;
                      }}
                    >
                      Copy two-factor code
                    </QuickAction>
                  )}
                  {entry.type === 'card' && entry.details.number && (
                    <QuickAction icon={<CreditCard size={14} />} onRun={() => copy(entry.details.number!, 'card number')}>
                      Copy card number
                    </QuickAction>
                  )}
                  {href && (
                    <QuickAction icon={<ExternalLink size={14} />} onRun={() => void window.open(href, '_blank', 'noopener,noreferrer')}>
                      Open {hostname(entry.url)}
                    </QuickAction>
                  )}
                </div>
              </div>
            )}

            {(entry.type === 'login' || entry.type === 'apiKey') && entry.password && (
              <div className="side-card">
                <h2 className="side-title">Security</h2>
                <dl className="side-list">
                  {entry.type === 'login' && (
                    <div>
                      <dt>Strength</dt>
                      <dd>
                        {strength ? (
                          <span className="badge" data-tone={STRENGTH_TONE[strength.score]}>
                            {STRENGTH_WORDS[strength.score]}
                          </span>
                        ) : (
                          '…'
                        )}
                      </dd>
                    </div>
                  )}
                  {entry.type === 'login' && strength && (
                    <div>
                      <dt>Time to crack</dt>
                      <dd>{strength.crackTime}</dd>
                    </div>
                  )}
                  {entry.type === 'login' && (
                    <div>
                      <dt>Breaches</dt>
                      <dd>
                        {entry.breach ? (
                          entry.breach.count > 0 ? (
                            <span className="badge" data-tone="bad">Seen {entry.breach.count.toLocaleString()}×</span>
                          ) : (
                            <span className="badge" data-tone="good">Not found</span>
                          )
                        ) : (
                          <span className="muted">Not checked</span>
                        )}
                      </dd>
                    </div>
                  )}
                  <div>
                    <dt>{entry.type === 'apiKey' ? 'Secret changed' : 'Password changed'}</dt>
                    <dd>{timeAgo(entry.passwordUpdatedAt)}</dd>
                  </div>
                  <div>
                    <dt>Previous {entry.type === 'apiKey' ? 'secrets' : 'passwords'}</dt>
                    <dd>{entry.history.length}</dd>
                  </div>
                </dl>
              </div>
            )}

            <div className="side-card">
              <h2 className="side-title">Details</h2>
              <dl className="side-list">
                <div>
                  <dt>Type</dt>
                  <dd>{TYPE_LABELS[entry.type].one}</dd>
                </div>
                {settings.categoriesEnabled && (
                  <div>
                    <dt>Category</dt>
                    <dd>{category ? category.name : <span className="muted">None</span>}</dd>
                  </div>
                )}
                <div>
                  <dt>Favorite</dt>
                  <dd>{entry.favorite ? 'Yes' : 'No'}</dd>
                </div>
                {entry.customFields.length > 0 && (
                  <div>
                    <dt>Extra fields</dt>
                    <dd>{entry.customFields.length}</dd>
                  </div>
                )}
                <div>
                  <dt>Last edited</dt>
                  <dd>{timeAgo(entry.updatedAt)}</dd>
                </div>
                <div>
                  <dt>Created</dt>
                  <dd>{formatDate(entry.createdAt)}</dd>
                </div>
              </dl>
            </div>
          </aside>
        </div>
      </div>
    </section>
  );
}

function CodesRow({ codes }: { codes: string[] }) {
  const [shown, setShown] = useState(false);
  const copy = useCopy();
  return (
    <Row
      label="Recovery codes"
      extra={<span className="badge">{codes.length}</span>}
      actions={
        <>
          <IconButton label={shown ? 'Hide codes' : 'Reveal codes'} onClick={() => setShown(!shown)} aria-pressed={shown}>
            {shown ? <EyeOff size={16} /> : <Eye size={16} />}
          </IconButton>
          <CopyButton label="Copy all codes" onCopy={() => copy(codes.join('\n'), 'recovery codes')} />
        </>
      }
    >
      {shown ? (
        <ol className="codes">
          {codes.map((c, i) => (
            <li key={i}>
              <Tooltip content="Copy code">
                <button type="button" className="code-chip" onClick={() => void copy(c, `code ${i + 1}`)}>
                  <span className="code-num">{i + 1}</span>
                  <SecretText value={c} />
                </button>
              </Tooltip>
            </li>
          ))}
        </ol>
      ) : (
        <span className="masked">{MASK}</span>
      )}
    </Row>
  );
}
