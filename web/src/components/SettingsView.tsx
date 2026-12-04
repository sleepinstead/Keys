import { createContext, Fragment, useContext, useEffect, useRef, useState } from 'react';
import type { DragEvent, FormEvent, ReactNode } from 'react';
import { AnimatePresence, motion } from 'motion/react';
import { Check, Eye, EyeOff, FileDown, FileLock2, FileSpreadsheet, FileUp, Pencil, Plus, Search, Trash2, TriangleAlert, X } from 'lucide-react';
import { api, ApiError, errorMessage, LOCK_EVENT } from '../api.ts';
import { useConfirm, useSettings, useToast } from '../context.tsx';
import { collapse, fade } from '../motion.ts';
import { ENTRY_TYPES } from '../../shared/types.ts';
import type { BrowserPairing, Category, SyncConflict, SyncStatus, CategoryColor, Credential, EntryType, ExportFormat, PinStatus, StorageInfo, VaultStatus } from '../../shared/types.ts';
import { isWeakPin } from '../../shared/generator.ts';
import { CREDENTIAL_NAMES, choiceFromCredential, CredentialPicker } from './credential.tsx';
import type { CredentialChoice } from './credential.tsx';

import { cloudFolders, downloadBytes, downloadFile, plural, timeAgo, TYPE_LABELS } from '../util.ts';
import { StorageDialog } from './StorageDialog.tsx';
import { ColorMenu } from './ColorMenu.tsx';
import { Select } from './Select.tsx';
import type { StorageMode } from './StorageDialog.tsx';
import { Button, Dialog, Field, IconButton, OtpInput, radioKeys, radioTabIndex, Segmented, Spinner, StrengthMeter, Switch, ThemeToggle, useStrength, FolderIcon } from './ui.tsx';

const searchTerms = {
  appearance: 'appearance theme system light dark mode',
  icons: 'icons website favicons logins notes API keys recovery codes',
  credential: 'change unlock method master password PIN none credential',
  locking: 'locking',
  pin: 'unlock with a PIN quick unlock setup change master password',
  audit: 'security audit',
  storage: 'database file location path connect move download new empty database built in default erase wipe iCloud Google Drive',
  sharing: 'your other devices computers sync shared conflicts conflicting copy merge',
  backup: 'backup import export restore download encrypted JSON CSV Bitwarden Firefox Safari Chrome LastPass 1Password',
  categories: 'categories folders manage rename create delete add recolour organize',
  browser: 'browser extension connect pair code disconnect Chrome Edge Brave Chromium autofill',
};
type SettingSection = keyof typeof searchTerms;
export type SettingsTarget = Extract<SettingSection, 'backup' | 'sharing' | 'browser'>;
const VisibleSettings = createContext<ReadonlySet<SettingSection> | null>(null);

function matchingRows<Row extends string>(terms: string[], title: string, rows: [Row, string][]): Set<Row> {
  return new Set(rows.filter(([, words]) => terms.every((term) => `${title} ${words}`.toLowerCase().includes(term))).map(([row]) => row));
}

function Section({ section, title, lede, children }: {
  section: SettingSection;
  title: string;
  lede?: ReactNode;
  children: ReactNode;
}) {
  const visible = useContext(VisibleSettings);
  return (
    <section className="settings-section" data-settings-section={section} hidden={visible !== null && !visible.has(section)}>
      <header className="settings-section-head">
        <h3>{title}</h3>
        {lede && <p>{lede}</p>}
      </header>
      <div className="settings-section-body">{children}</div>
    </section>
  );
}

function SelectRow({
  label,
  desc,
  value,
  options,
  onChange,
}: {
  label: string;
  desc?: string;
  value: number;
  options: [number, string][];
  onChange: (v: number) => void;
}) {
  const id = `set-${label.replace(/\W+/g, '-').toLowerCase()}`;
  return (
    <div className="setting-row">
      <div>
        <label htmlFor={id} className="setting-label">
          {label}
        </label>
        {desc && <div className="setting-desc">{desc}</div>}
      </div>
      <Select id={id} value={value} onChange={onChange} options={options.map(([v, l]) => ({ value: v, label: l }))} />
    </div>
  );
}

export function SettingsView({
  target,
  categories,
  sync,
  onMerged,
  connectBrowser,
  onConnectBrowserDone,
  onCategoriesChanged,
  onImported,
  onStatusChanged,
}: {
  target?: SettingsTarget;
  categories: Category[];
  /** Other computers using this database file, and conflict copies to merge. */
  sync: SyncStatus | null;
  onMerged: () => Promise<void>;
  /** Opens the "connect a browser" dialog (from the extension's link). */
  connectBrowser: boolean;
  onConnectBrowserDone: () => void;
  onCategoriesChanged: () => Promise<void>;
  onImported: () => Promise<void>;
  onStatusChanged: (status: VaultStatus) => void;
}) {
  const { settings, updateSettings } = useSettings();
  const save = (patch: Parameters<typeof updateSettings>[0]) => void updateSettings(patch).catch(() => {});
  const [vaultStatus, setVaultStatus] = useState<VaultStatus | null>(null);
  const [browsers, setBrowsers] = useState<BrowserPairing[] | null>(null);
  const [query, setQuery] = useState('');
  const search = useRef<HTMLInputElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const updateVaultStatus = (status: VaultStatus) => {
    setVaultStatus(status);
    onStatusChanged(status);
  };
  const refreshStatus = () => api.status().then(updateVaultStatus).catch(() => {});
  useEffect(() => {
    let live = true;
    void Promise.all([api.status().catch(() => null), api.browsers().catch(() => [])]).then(([st, list]) => {
      if (!live) return;
      setVaultStatus(st);
      setBrowsers(list);
    });
    return () => {
      live = false;
    };
  }, []);
  const [version, setVersion] = useState<string | undefined>();
  useEffect(() => {
    api.appInfo().then(
      (i) => setVersion(i.version),
      () => undefined,
    );
  }, []);
  const credential: Credential = vaultStatus?.credential ?? { type: 'password' };
  const terms = query.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
  const lockingRows = matchingRows(terms, searchTerms.locking, [
    ['automatic', 'automatic unlock open without master password PIN'],
    ['idle', 'lock after inactivity idle timeout'],
    ['background', 'lock in the background switch tabs minimise minimize window'],
    ['clipboard', 'clear copied secrets passwords codes clipboard'],
  ]);
  if (!vaultStatus || credential.type === 'none') lockingRows.delete('automatic');
  const auditRows = matchingRows(terms, searchTerms.audit, [
    ['age', 'flag passwords older than age outdated'],
    ['breach', 'breach checking Have I Been Pwned'],
  ]);
  const visible = new Set((Object.keys(searchTerms) as SettingSection[]).filter((section) => {
    if (section === 'locking') return lockingRows.size > 0;
    if (section === 'audit') return auditRows.size > 0;
    if (section === 'credential' || section === 'storage' || section === 'sharing' || section === 'pin') {
      if (!vaultStatus) return false;
      if (section === 'sharing' && vaultStatus.storage.isDefault) return false;
      if (section === 'pin' && credential.type !== 'password') return false;
    }
    return terms.every((term) => searchTerms[section].toLowerCase().includes(term));
  }));
  const hasSearch = terms.length > 0;

  useEffect(() => {
    if (target || connectBrowser) setQuery('');
  }, [target, connectBrowser]);

  useEffect(() => {
    if (!target || !browsers) return;
    const frame = requestAnimationFrame(() => {
      content.current?.querySelector<HTMLElement>(`[data-settings-section="${target}"]`)?.scrollIntoView({ block: 'start' });
    });
    return () => cancelAnimationFrame(frame);
  }, [target, browsers]);

  return (
    <>
      <div className="settings-search">
        <Search size={16} aria-hidden="true" />
        <input
          ref={search}
          className="input"
          type="search"
          aria-label="Search settings"
          placeholder="Search settings"
          spellCheck={false}
          data-autofocus
          value={query}
          onChange={(event) => {
            setQuery(event.target.value);
            if (content.current) content.current.scrollTop = 0;
          }}
        />
        {query && (
          <IconButton label="Clear settings search" onClick={() => {
            setQuery('');
            if (content.current) content.current.scrollTop = 0;
            search.current?.focus();
          }}><X size={14} /></IconButton>
        )}
      </div>
      <div ref={content} className="dialog-body settings-content">
        {!browsers ? <div className="settings-loading" role="status" aria-label="Loading settings"><Spinner /></div> : (
          <VisibleSettings.Provider value={visible}>
            {hasSearch && <span className="visually-hidden" role="status">{plural(visible.size, 'matching section')}</span>}
            {!visible.size && (
              <div className="settings-empty">
                <h3>No matching settings</h3>
                <p>Try a term like “theme”, “PIN”, or “backup”.</p>
              </div>
            )}
            <Section section="appearance" title="Appearance">
              <div className="group">
                <div className="setting-row">
                  <div>
                    <div className="setting-label">Theme</div>
                    <div className="setting-desc">Match your system, or always use light or dark.</div>
                  </div>
                  <ThemeToggle value={settings.appearance} onChange={(v) => save({ appearance: v })} />
                </div>
              </div>
            </Section>

            <Section section="icons" title="Icons" lede="Kinds that are off show as plain text rows. Logins also fetch website icons.">
              <div className="icon-chips" role="group" aria-label="Show icons for">
                {(Object.keys(TYPE_LABELS) as EntryType[]).map((type) => {
                  const shown = !settings.hideIcons[type];
                  return (
                    <button
                      key={type}
                      type="button"
                      className="icon-chip"
                      aria-pressed={shown}
                      onClick={() => save({ hideIcons: { ...settings.hideIcons, [type]: shown } })}
                    >
                      {shown && <Check size={13} aria-hidden="true" />}
                      {TYPE_LABELS[type].many}
                    </button>
                  );
                })}
              </div>
            </Section>

            {vaultStatus && <CredentialSection credential={credential} onChanged={refreshStatus} />}
            <Section section="locking" title="Locking">
              <div className="group">
                {vaultStatus && lockingRows.has('automatic') && <AutoUnlockRow status={vaultStatus} onChanged={updateVaultStatus} />}
                {lockingRows.has('idle') && <SelectRow
                  label="Lock after inactivity"
                  value={settings.autoLockMinutes}
                  onChange={(v) => save({ autoLockMinutes: v })}
                  options={[
                    [1, '1 min'],
                    [5, '5 min'],
                    [15, '15 min'],
                    [30, '30 min'],
                    [60, '1 hr'],
                    [240, '4 hr'],
                  ]}
                />}
                {lockingRows.has('background') && <SelectRow
                  label="Lock in the background"
                  desc="Starts when you switch tabs or minimise the window"
                  value={settings.lockOnHiddenSeconds}
                  onChange={(v) => save({ lockOnHiddenSeconds: v })}
                  options={[
                    [0, 'Never'],
                    [10, '10 sec'],
                    [60, '1 min'],
                    [300, '5 min'],
                  ]}
                />}
                {lockingRows.has('clipboard') && <SelectRow
                  label="Clear copied secrets"
                  desc="Wipes passwords and codes from the clipboard"
                  value={settings.clipboardClearSeconds}
                  onChange={(v) => save({ clipboardClearSeconds: v })}
                  options={[
                    [10, '10 sec'],
                    [30, '30 sec'],
                    [60, '1 min'],
                    [120, '2 min'],
                    [0, 'Never'],
                  ]}
                />}
              </div>
            </Section>

            {vaultStatus && credential.type === 'password' && <PinSection pin={vaultStatus.pin} credential={credential} onChanged={refreshStatus} />}

            <Section section="audit" title="Security audit">
              <div className="group">
                {auditRows.has('age') && <SelectRow
                  label="Flag passwords older than"
                  value={settings.outdatedDays}
                  onChange={(v) => save({ outdatedDays: v })}
                  options={[
                    [90, '3 months'],
                    [180, '6 months'],
                    [365, '1 year'],
                    [730, '2 years'],
                  ]}
                />}
                {auditRows.has('breach') && <div className="setting-row">
                  <div>
                    <label htmlFor="breach-switch" className="setting-label">
                      Breach checking
                    </label>
                    <div className="setting-desc">Looks up a 5-character hash prefix on Have I Been Pwned. Your passwords are never sent.</div>
                  </div>
                  <Switch id="breach-switch" checked={settings.breachCheckEnabled} onChange={(v) => save({ breachCheckEnabled: v })} label="Breach checking" />
                </div>}
              </div>
            </Section>

            <BrowserSection initial={browsers} connect={connectBrowser} onConnectDone={onConnectBrowserDone} />
            {vaultStatus && <StorageSection storage={vaultStatus.storage} credential={vaultStatus.credential} onMoved={refreshStatus} />}
            {vaultStatus && !vaultStatus.storage.isDefault && <SharingSection sync={sync} onMerged={onMerged} />}
            <BackupSection credential={credential} onImported={onImported} />
            <CategoriesSection categories={categories} onChanged={onCategoriesChanged} />
            {!hasSearch && version && <footer className="settings-version">Keys {version}</footer>}
          </VisibleSettings.Provider>
        )}
      </div>
    </>
  );
}

const fileName = (p: string) => p.split(/[\\/]/).pop() ?? p;

/** Shortens a long path to its start and its file name, keeping both readable. */
function shortPath(p: string): string {
  const home = p.match(/^\/Users\/[^/]+/)?.[0];
  const nice = (home ? '~' + p.slice(home.length) : p).replace('~/Library/Mobile Documents/com~apple~CloudDocs', 'iCloud Drive').replace(/^~\/Library\/CloudStorage\/GoogleDrive-[^/]+\/My Drive/, 'Google Drive');
  return nice;
}

function formatSize(bytes: number | null): string {
  if (bytes === null) return '';
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

/** The same file on other computers: who else has it open, and conflict copies to merge. */
function SharingSection({ sync, onMerged }: { sync: SyncStatus | null; onMerged: () => Promise<void> }) {
  const confirm = useConfirm();
  const toast = useToast();
  const [busy, setBusy] = useState<string | null>(null);

  async function merge(c: SyncConflict) {
    const ok = await confirm({
      title: 'Merge this copy?',
      body: `${c.name} has ${plural(c.changes, 'change')}. Merging applies newer items and permanent deletions from the copy. Keys saves the copy as an archive.`,
      confirmLabel: 'Merge',
    });
    if (!ok) return;
    setBusy(c.path);
    try {
      const { merged, skipped } = await api.mergeConflict(c.path);
      toast(`Merged ${plural(merged, 'change')} from the other copy${skipped ? `. ${plural(skipped, 'unreadable item')} left in the copy for review.` : ''}`);
      await onMerged();
    } catch (err) {
      toast(errorMessage(err), 'error');
    } finally {
      setBusy(null);
    }
  }

  return (
    <Section section="sharing" title="Your other devices" lede="This file is shared through a synced folder. Keys picks up changes from your other computers on its own.">
      <div className="group">
        {sync?.devices.length ? (
          sync.devices.map((d) => (
            <div className="setting-row" key={`${d.name}${d.lastSeenAt}`}>
              <div>
                <div className="setting-label">
                  <span className="sync-dot" aria-hidden="true" /> {d.name}
                </div>
                <div className="setting-desc">
                  {d.platform ? `${d.platform} · ` : ''}open now, last seen {timeAgo(d.lastSeenAt)}
                </div>
              </div>
            </div>
          ))
        ) : (
          <div className="setting-row">
            <div>
              <div className="setting-label">No other computer has it open</div>
              <div className="setting-desc">When one does, it shows here.</div>
            </div>
          </div>
        )}
        {sync?.conflicts.map((c) => (
          <div className="setting-row" key={c.path}>
            <div>
              <div className="setting-label">
                <TriangleAlert size={14} className="text-warn" aria-hidden="true" /> Conflicting copy
              </div>
              <div className="setting-desc">
                {c.name}: {plural(c.changes, 'change')}, saved {timeAgo(c.modifiedAt)}
              </div>
            </div>
            <Button size="sm" variant="outline" loading={busy === c.path} onClick={() => void merge(c)}>
              Merge
            </Button>
          </div>
        ))}
      </div>
    </Section>
  );
}

/** Where the database file lives, and ways to connect, move or create one. */
function StorageSection({ storage, credential, onMoved }: { storage: StorageInfo; credential: Credential; onMoved: () => Promise<void> }) {
  const [mode, setMode] = useState<StorageMode | null>(null);
  const [downloading, setDownloading] = useState(false);
  const toast = useToast();

  async function download() {
    setDownloading(true);
    try {
      const { filename, data } = await api.storageTemplate();
      downloadBytes(filename, 'application/vnd.sqlite3', data);
      toast('Empty database downloaded. Move it anywhere, then connect it');
    } catch (e) {
      toast(errorMessage(e), 'error');
    } finally {
      setDownloading(false);
    }
  }

  return (
    <Section section="storage" title="Database" lede={`Keep the file anywhere: a folder, ${cloudFolders}.`}>
      <div className="storage-file">
        <span className="storage-file-path" title={storage.path}>
          {/* Break long paths only after a slash, never inside a folder or file name. */}
          {shortPath(storage.path)
            .split('/')
            .map((part, i, all) => (
              <Fragment key={i}>
                {part}
                {i < all.length - 1 && (
                  <>
                    /<wbr />
                  </>
                )}
              </Fragment>
            ))}
        </span>
        <span className="storage-file-meta">
          {storage.isDefault ? 'Built-in' : 'Your location'} · {formatSize(storage.size)}
        </span>
      </div>
      <div className="group">
        <div className="setting-row">
          <div>
            <div className="setting-label">Connect a database</div>
            <div className="setting-desc">Open a Keys file you already have.</div>
          </div>
          <Button size="sm" variant="outline" onClick={() => setMode('connect')}>
            Connect
          </Button>
        </div>
        <div className="setting-row">
          <div>
            <div className="setting-label">Move this database</div>
            <div className="setting-desc">Copy everything to a new location and use it there.</div>
          </div>
          <Button size="sm" variant="outline" onClick={() => setMode('move')}>
            Move
          </Button>
        </div>
        <div className="setting-row">
          <div>
            <div className="setting-label">New empty database</div>
            <div className="setting-desc">Download one to place anywhere, then connect it.</div>
          </div>
          <div className="row-buttons">
            {storage.canBrowse && (
              <Button size="sm" variant="outline" onClick={() => setMode('create')}>
                Create
              </Button>
            )}
            <Button size="sm" variant="outline" icon={<FileDown size={14} />} loading={downloading} onClick={() => void download()}>
              Download
            </Button>
          </div>
        </div>
        {!storage.isDefault && (
          <div className="setting-row">
            <div>
              <div className="setting-label">Built-in location</div>
              <div className="setting-desc">Go back to Keys’ default file on this computer.</div>
            </div>
            <Button size="sm" variant="outline" onClick={() => setMode('default')}>
              Use built-in
            </Button>
          </div>
        )}
        <div className="setting-row">
          <div>
            <div className="setting-label">Erase this database</div>
            <div className="setting-desc">Permanently delete everything in this file.</div>
          </div>
          <Button size="sm" variant="danger" onClick={() => setMode('wipe')}>
            Erase
          </Button>
        </div>
      </div>
      <StorageDialog
        mode={mode}
        storage={storage}
        credential={credential}
        onClose={() => setMode(null)}
        onDone={(next) => {
          const moved = mode === 'move';
          setMode(null);
          if (moved) {
            void onMoved();
            toast(`Moved to ${fileName(next.storage.path)}`);
          } else {
            // A different file has its own password: go to its lock (or setup) screen.
            window.dispatchEvent(new Event(LOCK_EVENT));
          }
        }}
      />
    </Section>
  );
}

/**
 * "Open without a PIN or password": this computer keeps the vault key and skips the lock screen.
 * Turning it on asks for the PIN or password once; turning it off forgets the key.
 */
function AutoUnlockRow({ status, onChanged }: { status: VaultStatus; onChanged: (s: VaultStatus) => void }) {
  const toast = useToast();
  const [asking, setAsking] = useState(false);
  const [current, setCurrent] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const credential = status.credential;
  const name = CREDENTIAL_NAMES[credential.type];

  const close = () => {
    setAsking(false);
    setCurrent('');
    setError(null);
  };
  const turnOn = async (e?: FormEvent) => {
    e?.preventDefault();
    if (!current || busy) return;
    setBusy(true);
    setError(null);
    try {
      onChanged(await api.setAutoUnlock(current));
      close();
      toast('Keys now opens on this computer without asking');
    } catch (err) {
      setError(errorMessage(err));
      setCurrent('');
    } finally {
      setBusy(false);
    }
  };
  const turnOff = async () => {
    try {
      onChanged(await api.removeAutoUnlock());
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  };

  return (
    <>
      <div className="setting-row">
        <div>
          <label htmlFor="setting-auto-unlock" className="setting-label">
            Open without a {name}
          </label>
          <div className="setting-desc">Unlocks when you open Keys on this computer. After locking, you can reopen it in one click.</div>
        </div>
        <Switch id="setting-auto-unlock" checked={status.autoUnlock} onChange={(v) => (v ? setAsking(true) : void turnOff())} label={`Open without a ${name}`} />
      </div>
      <Dialog
        open={asking}
        onClose={close}
        size="sm"
        title={`Open without a ${name}?`}
        description={`Anyone using Keys on this computer can reopen it. Copies of the database elsewhere still need your ${name}.`}
        footer={
          <>
            <Button variant="ghost" onClick={close}>
              Cancel
            </Button>
            <Button variant="primary" loading={busy} disabled={!current} onClick={() => void turnOn()}>
              Turn on
            </Button>
          </>
        }
      >
        <form onSubmit={turnOn}>
          <CredentialField credential={credential} id="auto-unlock-current" label={`Your ${name}`} value={current} onChange={setCurrent} hint={error ?? undefined} />
        </form>
      </Dialog>
    </>
  );
}

/** The current credential, in whatever form the vault uses: text or OTP boxes. */
function CredentialField({
  credential,
  id,
  label,
  value,
  onChange,
  hint,
}: {
  credential: Credential;
  id: string;
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: string;
}) {
  if (credential.type === 'pin') {
    return (
      <div className="field">
        <span className="field-label">{label}</span>
        <OtpInput id={id} label={label} length={credential.length} value={value} onChange={onChange} size="md" />
        {hint && <div className="field-hint">{hint}</div>}
      </div>
    );
  }

  return (
    <Field label={label} htmlFor={id} hint={hint}>
      <input id={id} type="password" className="input" autoComplete="current-password" value={value} onChange={(e) => onChange(e.target.value)} />
    </Field>
  );
}

/** Two rows of OTP boxes: a new PIN and its confirmation, with a reveal toggle and a weak-PIN check. */
function NewPinFields({ length, value, again, onValue, onAgain, idPrefix }: { length: number; value: string; again: string; onValue: (v: string) => void; onAgain: (v: string) => void; idPrefix: string }) {
  const [show, setShow] = useState(false);
  const complete = value.length === length;
  const weak = complete && isWeakPin(value);
  const mismatch = again.length === length && again !== value;
  return (
    <div className="stack">
      <div className="field">
        <div className="otp-head">
          <span className="field-label">New PIN</span>
          <button type="button" className="otp-reveal" onClick={() => setShow(!show)} aria-pressed={show}>
            {show ? <EyeOff size={14} /> : <Eye size={14} />}
            {show ? 'Hide' : 'Show'}
          </button>
        </div>
        <OtpInput
          id={`${idPrefix}-new`}
          label={`New ${length}-digit PIN`}
          length={length}
          value={value}
          masked={!show}
          invalid={weak}
          size="md"
          onChange={(v) => {
            onValue(v);
            if (v.length < length) onAgain('');
          }}
          onComplete={(v) => !isWeakPin(v) && requestAnimationFrame(() => document.getElementById(`${idPrefix}-again`)?.focus())}
        />
        {weak && <div className="field-hint field-hint-bad">Too easy to guess. Avoid patterns like 1234, repeats and years.</div>}
      </div>
      <div className="field">
        <span className="field-label">Enter it again</span>
        <OtpInput id={`${idPrefix}-again`} label="Confirm PIN" length={length} value={again} masked={!show} invalid={mismatch} size="md" onChange={onAgain} disabled={!complete || weak} />
        {mismatch && <div className="field-hint field-hint-bad">The two PINs don’t match.</div>}
      </div>
    </div>
  );
}

function PinSection({ pin, credential, onChanged }: { pin: PinStatus | null; credential: Credential; onChanged: () => Promise<void> }) {
  const [open, setOpen] = useState(false);
  const [length, setLength] = useState<'4' | '6'>('6');
  const [value, setValue] = useState('');
  const [again, setAgain] = useState('');
  const [master, setMaster] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const confirm = useConfirm();
  const toast = useToast();

  const reset = () => {
    setValue('');
    setAgain('');
    setMaster('');
    setError(null);
  };

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    setBusy(true);
    try {
      await api.setPin(value, master);
      await onChanged();
      setOpen(false);
      reset();
      toast('PIN unlock is on');
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  async function turnOff() {
    const ok = await confirm({ title: 'Turn off PIN unlock?', body: 'You’ll need your master password every time Keys locks.', confirmLabel: 'Turn off', danger: true });
    if (!ok) return;
    try {
      await api.removePin();
      toast('PIN unlock is off');
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
    await onChanged();
  }

  const n = Number(length);
  const complete = value.length === n && again === value && !isWeakPin(value) && master.length > 0;

  return (
    <Section section="pin"
      title="Unlock with a PIN"
      lede="A quick way back in after Keys auto-locks."
    >
      <div className="group">
        <div className="setting-row">
          <div>
            <div className="setting-label">{pin ? `On with a ${pin.length}-digit PIN` : 'Off'}</div>
            <div className="setting-desc">
              {pin ? (pin.available ? 'Ready the next time Keys locks' : 'Unlock once with your master password to use it again') : 'Use your master password every time'}
            </div>
          </div>
          <div className="row-buttons">
            {pin && (
              <Button size="sm" variant="outline" onClick={turnOff}>
                Turn off
              </Button>
            )}
            <Button size="sm" variant="outline" onClick={() => setOpen(true)}>
              {pin ? 'Change' : 'Set up'}
            </Button>
          </div>
        </div>
      </div>
      <Dialog
        open={open}
        onClose={() => {
          setOpen(false);
          reset();
        }}
        title={pin ? 'Change unlock PIN' : 'Unlock with a PIN'}
        description="It never encrypts anything on disk. After a restart or 5 wrong tries, your master password is needed again."
        bare
      >
        <form className="dialog-form" onSubmit={submit}>
          <div className="dialog-body stack cred-dialog">
            <Segmented
              label="PIN length"
              value={length}
              onChange={(v) => {
                setLength(v);
                setValue('');
                setAgain('');
              }}
              options={[
                { value: '6', label: '6 digits' },
                { value: '4', label: '4 digits' },
              ]}
            />
            {/* Old boxes leave at once and the new ones fade in, so the dialog never doubles in height. */}
            <motion.div key={length} initial={{ opacity: 0 }} animate={{ opacity: 1 }} transition={{ duration: 0.18 }}>
              <NewPinFields idPrefix="quick-pin" length={n} value={value} again={again} onValue={setValue} onAgain={setAgain} />
            </motion.div>
            <CredentialField credential={credential} id="pin-master" label={`Your ${CREDENTIAL_NAMES[credential.type]}`} value={master} onChange={setMaster} />
            {error && (
              <p className="form-error" role="alert">
                {error}
              </p>
            )}
          </div>
          <footer className="dialog-foot">
            <Button
              variant="outline"
              onClick={() => {
                setOpen(false);
                reset();
              }}
            >
              Cancel
            </Button>
            <Button type="submit" variant="primary" loading={busy} disabled={!complete}>
              {pin ? 'Save PIN' : 'Turn on'}
            </Button>
          </footer>
        </form>
      </Dialog>
    </Section>
  );
}

function CategoriesSection({ categories, onChanged }: { categories: Category[]; onChanged: () => Promise<void> }) {
  const { settings, updateSettings } = useSettings();
  const [editing, setEditing] = useState<string | null>(null);
  const [adding, setAdding] = useState(false);
  const [managing, setManaging] = useState(false);
  const [name, setName] = useState('');
  const [newName, setNewName] = useState('');
  const [newColor, setNewColor] = useState<CategoryColor | null>(null);
  const confirm = useConfirm();
  const toast = useToast();

  async function toggle(enabled: boolean) {
    try {
      await updateSettings({ categoriesEnabled: enabled });
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  async function createCategory(e: FormEvent) {
    e.preventDefault();
    const trimmed = newName.trim();
    if (!trimmed) return;
    try {
      const created = await api.createCategory(trimmed);
      if (newColor) await api.colorCategory(created.id, newColor);
      setNewName('');
      setNewColor(null);
      setAdding(false);
      await onChanged();
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  async function rename(e: FormEvent, id: string) {
    e.preventDefault();
    try {
      await api.renameCategory(id, name.trim());
      setEditing(null);
      await onChanged();
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  async function recolor(c: Category, color: CategoryColor | null) {
    try {
      await api.colorCategory(c.id, color);
      await onChanged();
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  async function remove(c: Category) {
    const ok = await confirm({
      title: `Delete the ${c.name} category?`,
      body: 'Items in it are kept and become uncategorised.',
      confirmLabel: 'Delete category',
      danger: true,
    });
    if (!ok) return;
    await api.deleteCategory(c.id).catch((err) => toast(errorMessage(err), 'error'));
    await onChanged();
  }

  return (
    <Section section="categories"
      title="Categories"
      lede="Organise items into folders."
    >
      <div className="group">
        <div className="setting-row">
          <div>
            <label htmlFor="setting-categories-enabled" className="setting-label">
              Enable categories
            </label>
            <div className="setting-desc">Show folders in the sidebar and item editor.</div>
          </div>
          <Switch
            id="setting-categories-enabled"
            checked={settings.categoriesEnabled}
            onChange={(v) => void toggle(v)}
            label="Enable categories"
          />
        </div>

        <div className="setting-row">
          <div>
            <div className="setting-label">Manage categories</div>
            <div className="setting-desc">{plural(categories.length, 'folder')}: rename, recolour, add or delete.</div>
          </div>
          <Button size="sm" variant="outline" onClick={() => setManaging(true)}>
            Manage
          </Button>
        </div>
      </div>
      <Dialog open={managing} onClose={() => { setManaging(false); setAdding(false); setEditing(null); }} title="Categories" description="Click a folder to change its colour." size="sm">
        <div className="group cat-manage">
        <AnimatePresence initial={false}>
          {categories.map((c) => (
            <motion.div key={c.id} className="collapse cat-row-wrap" {...collapse}>
              <div className="setting-row cat-row">
              <ColorMenu
                label={`Folder colour for ${c.name}`}
                value={c.color}
                onChange={(color) => void recolor(c, color)}
                trigger={(props) => (
                  <IconButton label={`Folder colour for ${c.name}`} className="cat-color-btn" {...props}>
                    <FolderIcon color={c.color} />
                  </IconButton>
                )}
              />
              {editing === c.id ? (
                <form className="cat-edit" onSubmit={(e) => rename(e, c.id)}>
                  <input
                    className="input input-sm"
                    autoFocus
                    maxLength={60}
                    aria-label="Category name"
                    value={name}
                    onChange={(e) => setName(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === 'Escape') {
                        e.stopPropagation();
                        setEditing(null);
                      }
                    }}
                  />
                  <IconButton label="Save name" type="submit">
                    <Check size={16} />
                  </IconButton>
                  <IconButton label="Cancel" onClick={() => setEditing(null)}>
                    <X size={16} />
                  </IconButton>
                </form>
              ) : (
                <>
                  <span className="cat-name">{c.name}</span>
                  <IconButton
                    label={`Rename ${c.name}`}
                    onClick={() => {
                      setEditing(c.id);
                      setName(c.name);
                    }}
                  >
                    <Pencil size={15} />
                  </IconButton>
                  <IconButton label={`Delete ${c.name}`} onClick={() => remove(c)}>
                    <Trash2 size={15} />
                  </IconButton>
                </>
              )}
              </div>
            </motion.div>
          ))}
        </AnimatePresence>
          {adding && (
            <div className="setting-row cat-row cat-row-wrap">
              <ColorMenu
                label="Folder colour for the new category"
                value={newColor}
                onChange={setNewColor}
                trigger={(props) => (
                  <IconButton label="Folder colour" className="cat-color-btn" {...props}>
                    <FolderIcon color={newColor} />
                  </IconButton>
                )}
              />
              <form className="cat-edit" onSubmit={createCategory}>
                <input
                  className="input input-sm"
                  autoFocus
                  maxLength={60}
                  placeholder="New category name"
                  aria-label="New category name"
                  value={newName}
                  onChange={(e) => setNewName(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Escape') {
                      e.stopPropagation();
                      setAdding(false);
                      setNewName('');
                    }
                  }}
                />
                <IconButton label="Save category" type="submit" disabled={!newName.trim()}>
                  <Check size={16} />
                </IconButton>
                <IconButton label="Cancel" onClick={() => { setAdding(false); setNewName(''); }}>
                  <X size={16} />
                </IconButton>
              </form>
            </div>
          )}

        {!adding && (
          <button
            type="button"
            className="cat-add-btn"
            onClick={() => setAdding(true)}
          >
            <Plus size={15} />
            <span>Add category</span>
          </button>
        )}
        </div>
      </Dialog>
    </Section>
  );
}

/** A small tile that says how Keys unlocks today; the change itself happens in a dialog. */
function CredentialSection({ credential, onChanged }: { credential: Credential; onChanged: () => Promise<void> }) {
  const [open, setOpen] = useState(false);
  const [session, setSession] = useState(0);
  const name = CREDENTIAL_NAMES[credential.type];
  const title = { password: 'Master password', pin: 'Unlock PIN', none: 'Unlock method' }[credential.type];
  const unprotected = credential.type === 'none';
  return (
    <Section section="credential" title={title}>
      <div className="group">
      <div className="setting-row">
        <div>
          <div className="setting-label">{unprotected ? 'No password or PIN' : credential.type === 'pin' ? `${credential.length}-digit PIN` : `Unlocks with a ${name}`}</div>
          <div className="setting-desc">{unprotected ? 'Anyone with access to Keys or a copy of this database can open it.' : 'Can’t be recovered if you forget it.'}</div>
        </div>
        <Button
          variant="outline"
          size="sm"
          onClick={() => {
            setSession((n) => n + 1);
            setOpen(true);
          }}
        >
          Change
        </Button>
      </div>
      </div>
      <Dialog
        open={open}
        onClose={() => setOpen(false)}
        title="Change unlock method"
        className="dialog-unlock-method"
        bare
      >
        <CredentialForm key={session} credential={credential} onChanged={onChanged} onDone={() => setOpen(false)} />
      </Dialog>
    </Section>
  );
}

function CredentialForm({ credential, onChanged, onDone }: { credential: Credential; onChanged: () => Promise<void>; onDone: () => void }) {
  const [showNew, setShowNew] = useState(false);
  const [current, setCurrent] = useState('');
  const [choice, setChoice] = useState<CredentialChoice>(choiceFromCredential(credential));
  const [next, setNext] = useState('');
  const [again, setAgain] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [formKey, setFormKey] = useState(0);
  const isText = choice.type === 'password';
  const strength = useStrength(isText ? next : '');
  const toast = useToast();
  const currentName = CREDENTIAL_NAMES[credential.type];
  const unprotected = credential.type === 'none';

  const newOk =
    choice.type === 'password'
      ? next.length >= 10 && again === next && (strength?.score ?? 0) >= 3
      : choice.type === 'pin' ? next.length === choice.pinLength && again === next && !isWeakPin(next) : !unprotected;
  const ready = (unprotected || current.length > 0) && newOk;
  const sameMethod = choice.type === credential.type && (credential.type !== 'pin' || credential.length === choice.pinLength);
  const action = choice.type === 'none'
    ? 'Remove password or PIN'
    : sameMethod ? `Change ${currentName}` : `Switch to ${choice.type === 'pin' ? `a ${choice.pinLength}-digit PIN` : 'a master password'}`;

  const choose = (c: CredentialChoice) => {
    setChoice(c);
    setNext('');
    setAgain('');
    setError(null);
  };

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!ready || busy) return;
    setError(null);
    setBusy(true);
    try {
      const res = await api.changePassword(current, next, choice.type);
      setCurrent('');
      setNext('');
      setAgain('');
      setFormKey((k) => k + 1);
      await onChanged();
      onDone();
      toast(res.credential.type === 'none' ? 'Keys now unlocks without a password or PIN' : 'Unlock method updated');
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <form key={formKey} className="dialog-form" onSubmit={submit}>
      <div className="dialog-body stack cred-dialog">
        {!unprotected && <CredentialField credential={credential} id="cp-current" label={`Current ${currentName}`} value={current} onChange={setCurrent} />}
        <div className="field">
          <span className="field-label">Unlock with</span>
          <CredentialPicker value={choice} onChange={choose} />
        </div>
        {/* The old form is replaced in the same frame (no exit animation), so the
            dialog never holds both forms at once; the new one only fades in. */}
          <motion.div
            key={`${choice.type}-${choice.pinLength}`}
            className="stack"
            initial={{ opacity: 0 }}
            animate={{ opacity: 1 }}
            transition={{ duration: 0.18, ease: [0.2, 0, 0, 1] }}
          >
            {isText ? (
              <>
                <div className="field">
                  <div className="otp-head">
                    <label htmlFor="cp-next" className="field-label">
                      New master password
                    </label>
                    <button type="button" className="otp-reveal" onClick={() => setShowNew(!showNew)} aria-pressed={showNew}>
                      {showNew ? <EyeOff size={14} /> : <Eye size={14} />}
                      {showNew ? 'Hide' : 'Show'}
                    </button>
                  </div>
                  <input id="cp-next" type={showNew ? 'text' : 'password'} className="input" autoComplete="new-password" spellCheck={false}  value={next} onChange={(e) => setNext(e.target.value)} />
                  {next && <StrengthMeter result={strength} />}

                </div>
                <Field label="Type it again" htmlFor="cp-again">
                  <input id="cp-again" type={showNew ? 'text' : 'password'} className="input" autoComplete="new-password" spellCheck={false} value={again} onChange={(e) => setAgain(e.target.value)} />
                </Field>
              </>
            ) : choice.type === 'pin' ? (
              <NewPinFields idPrefix="cp-pin" length={choice.pinLength} value={next} again={again} onValue={setNext} onAgain={setAgain} />
            ) : null}
          </motion.div>
        <p className="field-hint">Keys makes a new vault key. Older copies of your database keep their existing unlock method.</p>
        {error && (
          <p className="form-error" role="alert">
            {error}
          </p>
        )}
      </div>
      <footer className="dialog-foot">
        <Button variant="outline" onClick={onDone}>
          Cancel
        </Button>
        <Button type="submit" variant="primary" loading={busy} disabled={!ready}>
          {action}
        </Button>
      </footer>
    </form>
  );
}

const EXPORT_FORMATS: { value: ExportFormat; label: string; description: string; icon: ReactNode }[] = [
  { value: 'encrypted', label: 'Encrypted', description: 'Locked with a password. Restores into Keys.', icon: <FileLock2 size={18} /> },
  { value: 'json', label: 'JSON', description: 'Unencrypted, with every field and note.', icon: <FileDown size={18} /> },
  { value: 'csv', label: 'CSV', description: 'Unencrypted, for browsers and other apps.', icon: <FileSpreadsheet size={18} /> },
];

const FORMAT_VALUES = EXPORT_FORMATS.map((f) => f.value);

/** One tile for backups: export and import, each opening its own dialog. */
/** Browsers whose Keys extension may fill passwords, and connecting a new one. */
function BrowserSection({ initial, connect, onConnectDone }: { initial: BrowserPairing[]; connect: boolean; onConnectDone: () => void }) {
  const [list, setList] = useState<BrowserPairing[]>(initial);
  const [open, setOpen] = useState(false);
  const [code, setCode] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const confirm = useConfirm();
  const toast = useToast();

  const load = () => api.browsers().then(setList, () => {});
  useEffect(() => {
    if (connect) setOpen(true);
  }, [connect]);

  const close = () => {
    setOpen(false);
    setCode('');
    setError(null);
    onConnectDone();
  };

  async function approve(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      const added = await api.approveBrowser(code);
      toast(`Connected ${added.name}`);
      close();
      void load();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  async function remove(b: BrowserPairing) {
    const ok = await confirm({
      title: `Disconnect ${b.name}?`,
      body: 'Its extension won’t be able to fill passwords until you connect it again.',
      confirmLabel: 'Disconnect',
      danger: true,
    });
    if (!ok) return;
    try {
      await api.removeBrowser(b.id);
      toast(`Disconnected ${b.name}`);
      void load();
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
  }

  return (
    <Section section="browser" title="Browser extension" lede="Fill passwords in Chrome, Edge, Brave and other Chromium browsers.">
      <div className="group">
        {list?.map((b) => (
          <div className="setting-row" key={b.id}>
            <div>
              <div className="setting-label">{b.name}</div>
              <div className="setting-desc">{b.lastUsedAt ? `Last used ${timeAgo(b.lastUsedAt)}` : `Connected ${timeAgo(b.createdAt)}`}</div>
            </div>
            <Button size="sm" variant="outline" onClick={() => void remove(b)}>
              Disconnect
            </Button>
          </div>
        ))}
        <div className="setting-row">
          <div>
            <div className="setting-label">{list?.length ? 'Connect another browser' : 'Connect a browser'}</div>
            <div className="setting-desc">The extension reads this database through Keys. Nothing is copied.</div>
          </div>
          <Button size="sm" variant="outline" onClick={() => setOpen(true)}>
            Connect
          </Button>
        </div>
      </div>
      <Dialog open={open} onClose={close} size="sm" bare title="Connect a browser" description="Type the code the Keys extension shows. It changes each time, and works for 3 minutes.">
        <form className="dialog-form" onSubmit={approve}>
          <div className="dialog-body stack">
            <ol className="connect-steps">
              <li>
                In the browser, open <code>chrome://extensions</code>, turn on Developer mode and choose <strong>Load unpacked</strong>. Pick the <code>ext</code> folder inside Keys.
              </li>
              <li>Open the Keys extension and choose <strong>Connect to Keys</strong>.</li>
              <li>Type the code it shows here.</li>
            </ol>
            <div className="field">
              <label htmlFor="browser-code" className="field-label">
                Code
              </label>
              <input
                id="browser-code"
                className="input input-mono connect-code"
                placeholder="ABC123"
                autoComplete="off"
                spellCheck={false}
                value={code}
                // Pasted codes arrive with dots, dashes or spaces: keep just the 6 characters.
                onChange={(e) => setCode(e.target.value.toUpperCase().replace(/[^A-Z0-9]/g, '').slice(0, 6))}
                data-autofocus
              />
            </div>
            {error && (
              <p className="form-error" role="alert">
                {error}
              </p>
            )}
          </div>
          <footer className="dialog-foot">
            <Button variant="outline" onClick={close}>
              Cancel
            </Button>
            <Button type="submit" variant="primary" loading={busy} disabled={code.replace(/[^A-Z0-9]/gi, '').length !== 6}>
              Connect
            </Button>
          </footer>
        </form>
      </Dialog>
    </Section>
  );
}

function BackupSection({ credential, onImported }: { credential: Credential; onImported: () => Promise<void> }) {
  const [open, setOpen] = useState<'export' | 'import' | null>(null);
  const [session, setSession] = useState(0);
  const show = (which: 'export' | 'import') => {
    setSession((n) => n + 1);
    setOpen(which);
  };
  return (
    <Section section="backup" title="Backup">
      <div className="group">
        <div className="setting-row">
          <div>
            <div className="setting-label">Export</div>
            <div className="setting-desc">An encrypted file, or plain JSON or CSV.</div>
          </div>
          <Button size="sm" variant="outline" icon={<FileDown size={14} />} onClick={() => show('export')}>
            Export
          </Button>
        </div>
        <div className="setting-row">
          <div>
            <div className="setting-label">Import</div>
            <div className="setting-desc">From a Keys backup, Bitwarden, or a browser’s CSV.</div>
          </div>
          <Button size="sm" variant="outline" icon={<FileUp size={14} />} onClick={() => show('import')}>
            Import
          </Button>
        </div>
      </div>
      <Dialog open={open === 'export'} onClose={() => setOpen(null)} title="Export a backup" description="Every export asks for your password or PIN again." bare>
        <ExportForm key={`e${session}`} credential={credential} onDone={() => setOpen(null)} />
      </Dialog>
      <Dialog
        open={open === 'import'}
        onClose={() => setOpen(null)}
        title="Import passwords"
        description="Import a Keys backup, Bitwarden JSON, or a CSV. Bitwarden import supports logins and secure notes, uses the first website, and stores two-factor keys in hidden fields."
        bare
      >
        <ImportForm key={`i${session}`} onImported={onImported} onDone={() => setOpen(null)} />
      </Dialog>
    </Section>
  );
}

function ExportForm({ credential, onDone }: { credential: Credential; onDone: () => void }) {
  const [format, setFormat] = useState<ExportFormat>('encrypted');
  const [types, setTypes] = useState<EntryType[]>([...ENTRY_TYPES]);
  const toggleType = (t: EntryType) => setTypes((now) => (now.includes(t) ? now.filter((x) => x !== t) : ENTRY_TYPES.filter((x) => x === t || now.includes(x))));
  const [master, setMaster] = useState('');
  const [exportPassword, setExportPassword] = useState('');
  const [showPass, setShowPass] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const confirm = useConfirm();
  const toast = useToast();
  const needsFilePassword = credential.type !== 'password';

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    if (format !== 'encrypted') {
      const ok = await confirm({
        title: 'Export without encryption?',
        body: 'Every password will be readable in the downloaded file. Delete it as soon as you’re done with it.',
        confirmLabel: 'Export anyway',
        danger: true,
      });
      if (!ok) return;
    }
    setBusy(true);
    try {
      const file = await api.exportVault(format, master, format === 'encrypted' ? exportPassword || undefined : undefined, types.length < ENTRY_TYPES.length ? types : undefined);
      downloadFile(file.filename, file.mime, file.content);
      toast(`Exported ${file.filename}`);
      onDone();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="dialog-form" onSubmit={submit}>
      <div className="dialog-body stack export-dialog">
        <div className="format-grid" role="radiogroup" aria-label="Export format" onKeyDown={radioKeys(FORMAT_VALUES, format, setFormat)}>
          {EXPORT_FORMATS.map((f) => (
            <button key={f.value} type="button" role="radio" aria-checked={format === f.value} tabIndex={radioTabIndex(FORMAT_VALUES, format, f.value)} className="format-card" onClick={() => setFormat(f.value)}>
              <span className="tile-icon">{f.icon}</span>
              <span className="format-label">{f.label}</span>
              <span className="format-desc">{f.description}</span>
            </button>
          ))}
        </div>
        <div className="field">
          <span className="field-label" id="ex-types">
            Include
          </span>
          <div className="export-types" role="group" aria-labelledby="ex-types">
            {ENTRY_TYPES.map((t) => {
              const on = types.includes(t);
              return (
                <button key={t} type="button" className="set-chip" aria-pressed={on} disabled={on && types.length === 1} title={on && types.length === 1 ? 'Choose at least one' : undefined} onClick={() => toggleType(t)}>
                  <span className="set-check" aria-hidden="true">
                    {on && <Check size={12} strokeWidth={3} />}
                  </span>
                  <span className="set-label">{TYPE_LABELS[t].many}</span>
                </button>
              );
            })}
          </div>
        </div>
        {/* Both options share one slot, so switching formats never changes the dialog's height. */}
        <div className="export-slot">
          <div className="export-slot-item" hidden={format !== 'encrypted'}>
            <div className="field">
              <div className="otp-head">
                <label htmlFor="ex-pass" className="field-label">
                  File password
                </label>
                <button type="button" className="otp-reveal" onClick={() => setShowPass(!showPass)} aria-pressed={showPass}>
                  {showPass ? <EyeOff size={14} /> : <Eye size={14} />}
                  {showPass ? 'Hide' : 'Show'}
                </button>
              </div>
              <input
                id="ex-pass"
                type={showPass ? 'text' : 'password'}
                className="input"
                autoComplete="new-password"
                spellCheck={false}
                value={exportPassword}
                onChange={(e) => setExportPassword(e.target.value)}
              />
              <div className="field-hint">{needsFilePassword ? 'Choose a file password with at least 10 characters.' : 'Leave blank to use your master password.'}</div>
            </div>
          </div>
          <p className="export-slot-item export-plain-note" hidden={format === 'encrypted'}>
            <TriangleAlert size={15} aria-hidden="true" />
            Not encrypted: anyone who gets this file can read every password.
          </p>
        </div>
        {credential.type !== 'none' && <CredentialField credential={credential} id="ex-master" label={`Your ${CREDENTIAL_NAMES[credential.type]}`} value={master} onChange={setMaster} />}
        {error && (
          <p className="form-error" role="alert">
            {error}
          </p>
        )}
      </div>
      <footer className="dialog-foot">
        <Button variant="outline" onClick={onDone}>
          Cancel
        </Button>
        <Button
          type="submit"
          variant="primary"
          loading={busy}
          disabled={(credential.type !== 'none' && !master) || (needsFilePassword && format === 'encrypted' && exportPassword.length < 10)}
          icon={<FileDown size={16} />}
        >
          Export
        </Button>
      </footer>
    </form>
  );
}

function ImportForm({ onImported, onDone }: { onImported: () => Promise<void>; onDone: () => void }) {
  const [file, setFile] = useState<File | null>(null);
  const [needsPassword, setNeedsPassword] = useState(false);
  const [password, setPassword] = useState('');
  const [busy, setBusy] = useState(false);
  const [dragging, setDragging] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const toast = useToast();

  const pick = (f: File | null) => {
    setFile(f);
    setNeedsPassword(false);
    setError(null);
  };

  const onDrop = (e: DragEvent) => {
    e.preventDefault();
    setDragging(false);
    pick(e.dataTransfer.files?.[0] ?? null);
  };

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!file) return;
    setError(null);
    setBusy(true);
    try {
      const content = await file.text();
      const res = await api.importVault(content, password || undefined);
      toast(`Imported ${plural(res.imported, 'item')} from ${res.source}` + (res.skipped ? `, skipped ${res.skipped}` : ''));
      if (res.unsupported) toast(`${plural(res.unsupported, 'Bitwarden item')} left out. Keys imports logins and secure notes from Bitwarden.`, 'error');
      await onImported();
      onDone();
    } catch (err) {
      if (err instanceof ApiError && (err.code === 'NEEDS_PASSWORD' || err.code === 'BAD_PASSWORD')) setNeedsPassword(true);
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="dialog-form" onSubmit={submit}>
      <div className="dialog-body stack import-dialog">
        <label
          className="dropzone"
          data-dragging={dragging || undefined}
          data-has-file={file ? true : undefined}
          onDragOver={(e) => {
            e.preventDefault();
            setDragging(true);
          }}
          onDragLeave={() => setDragging(false)}
          onDrop={onDrop}
        >
          <span className="tile-icon">
            <FileUp size={18} />
          </span>
          <AnimatePresence mode="wait" initial={false}>
            <motion.span key={file?.name ?? 'empty'} className="dropzone-text" {...fade}>
              {file ? (
                <>
                  <strong>{file.name}</strong>
                  <span>{(file.size / 1024).toFixed(1)} KB, ready to import</span>
                </>
              ) : (
                <>
                  <strong>Drop a file here</strong>
                  <span>or click to choose one</span>
                </>
              )}
            </motion.span>
          </AnimatePresence>
          <input ref={inputRef} type="file" accept=".json,.csv,application/json,text/csv" className="visually-hidden" onChange={(e) => pick(e.target.files?.[0] ?? null)} />
        </label>
        <AnimatePresence initial={false}>
          {needsPassword && (
            <motion.div className="collapse" {...collapse}>
              <Field label="File password" htmlFor="im-pass">
                <input id="im-pass" type="password" className="input" autoFocus value={password} onChange={(e) => setPassword(e.target.value)} />
              </Field>
            </motion.div>
          )}
        </AnimatePresence>
        {error && (
          <p className="form-error" role="alert">
            {error}
          </p>
        )}
      </div>
      <footer className="dialog-foot">
        <Button variant="outline" onClick={onDone}>
          Cancel
        </Button>
        <Button type="submit" variant="primary" loading={busy} disabled={!file} icon={<FileUp size={16} />}>
          Import
        </Button>
      </footer>
    </form>
  );
}
