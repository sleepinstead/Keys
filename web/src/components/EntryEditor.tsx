import { lazy, Suspense, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';

// The icon set is large, so the chooser loads the first time it's opened.
const IconChooser = lazy(() => import('./IconChooser.tsx'));
import type { CSSProperties, FormEvent, KeyboardEvent, MutableRefObject } from 'react';
import { AnimatePresence, motion } from 'motion/react';
import { Menu as BaseMenu } from '@base-ui/react/menu';
import { Eye, EyeOff, Globe, ImageUp, Pencil, Plus, Shapes, Sparkles, Star, Trash2, X } from 'lucide-react';
import { api, ApiError, errorMessage } from '../api.ts';
import { useConfirm, useSettings, useToast } from '../context.tsx';
import { collapse } from '../motion.ts';
import { normalizeIcon } from '../icon.ts';
import { loadSiteIcon, siteIconOrigin, useDraftSiteIcon } from '../siteIcons.ts';
import { CATEGORY_COLORS, MAX_WEBSITES } from '../../shared/types.ts';
import type { Category, CustomField, Entry, EntryInput, EntryType, CategoryColor } from '../../shared/types.ts';
import { detailFields, tidyExpiry } from '../../shared/details.ts';
import { parseTotp } from '../../shared/totp.ts';
import { FIELD_LABELS, hostname, modKey, TYPE_LABELS } from '../util.ts';
import { Generator } from './Generator.tsx';
import { Select } from './Select.tsx';
import { Button, Dialog, Field, IconButton, Input, Kbd, Menu, Monogram, Segmented, Spinner, StrengthMeter, useStrength } from './ui.tsx';
import type { MenuItem } from './ui.tsx';

export interface EditorState {
  entry: Entry | null;
  type: EntryType;
  categoryId: string | null;
  /** Changes every time the editor opens, so each opening starts from a fresh form. */
  session: number;
}

function blank(type: EntryType, categoryId: string | null): EntryInput {
  return { type, title: '', username: '', password: '', url: '', notes: '', codes: '', categoryId, favorite: false, icon: '', customFields: [], totp: '', urls: [], details: {} };
}

/** The item's picture: click it to upload an image, use the website's own icon, or go back to the letter. */
function IconPicker({ icon, title, type, url, onChange }: { icon: string; title: string; type: EntryType; url: string; onChange: (icon: string) => void }) {
  const [choosing, setChoosing] = useState(false);
  const [chooserLoaded, setChooserLoaded] = useState(false);
  const [busy, setBusy] = useState(false);
  const fileInput = useRef<HTMLInputElement>(null);
  const toast = useToast();
  const chooseImage = () => fileInput.current?.click();

  const run = async (get: () => Promise<string>, done: string) => {
    setBusy(true);
    try {
      onChange(await get());
      toast(done);
    } catch (e) {
      toast(e instanceof Error && !(e instanceof ApiError) ? e.message : errorMessage(e), 'error');
    } finally {
      setBusy(false);
    }
  };

  const items: MenuItem[] = [
    ...(type !== 'note' && type !== 'card' && type !== 'identity'
      ? [
          {
            label: 'Website icon',
            icon: <Globe size={15} />,
            onSelect: () =>
              url.trim() ? void run(() => loadSiteIcon(url), 'Website icon added') : toast('Add the website address first, then pick this again.', 'error'),
          },
        ]
      : []),
    { label: 'Choose icon…', icon: <Shapes size={15} />, onSelect: () => {
        setChooserLoaded(true);
        setChoosing(true);
      } },
    { label: 'Upload image…', icon: <ImageUp size={15} />, onSelect: chooseImage },
    // Remove is for pictures only; a colour is cleared with the "no colour" swatch.
    ...(icon && icon !== 'none' && !icon.startsWith('tint:') ? [{ label: 'Remove', icon: <Trash2 size={15} />, danger: true, separatorBefore: true, onSelect: () => onChange('none') }] : []),
  ];

  return (
    <div className="icon-picker">
      <input
        ref={fileInput}
        type="file"
        hidden
        accept="image/png,image/jpeg,image/webp,image/gif,image/svg+xml,image/x-icon"
        onChange={(e) => {
          const file = e.target.files?.[0];
          e.target.value = '';
          if (!file) return;
          setChoosing(false);
          void run(() => normalizeIcon(file), 'Icon added');
        }}
      />
      <Menu
        label="Item icon"
        align="start"
        items={items}
        footer={
          <BaseMenu.RadioGroup
            className="menu-colors"
            aria-label="Letter colour"
            value={icon.startsWith('tint:') ? icon : 'none'}
            onValueChange={(color: string) => onChange(color)}
          >
            {/* Thirteen colours and the reset fill two rows. */}
            {(Object.keys(CATEGORY_COLORS) as CategoryColor[]).filter((c) => c !== 'rose').map((c) => {
              const label = c[0]!.toUpperCase() + c.slice(1);
              return (
                <BaseMenu.RadioItem
                  key={c}
                  render={<button type="button" />}
                  nativeButton
                  closeOnClick
                  value={`tint:${c}`}
                  label={label}
                  aria-label={label}
                  title={label}
                  className="menu-swatch"
                  style={{ '--swatch': CATEGORY_COLORS[c] } as CSSProperties}
                />
              );
            })}
            <BaseMenu.RadioItem
              render={<button type="button" />}
              nativeButton
              closeOnClick
              value="none"
              label="No colour"
              aria-label="No colour"
              title="No colour"
              className="menu-swatch menu-swatch-none"
            />
          </BaseMenu.RadioGroup>
        }
        trigger={(
          <button type="button" className="icon-picker-btn" aria-label={icon && icon !== 'none' ? 'Change icon' : 'Add icon'} disabled={busy}>
            <Monogram title={title || '?'} type={type} size="lg" icon={icon} />
            <span className="icon-picker-badge">{busy ? <Spinner size={11} /> : <Pencil size={11} />}</span>
          </button>
        )}
      />
      {chooserLoaded && (
        <Suspense fallback={null}>
          <IconChooser
            open={choosing}
            onClose={() => setChoosing(false)}
            onPick={(png) => onChange(png)}
            onUpload={chooseImage}
            color={icon.startsWith('tint:') ? CATEGORY_COLORS[icon.slice(5) as CategoryColor] : '#52525b'}
          />
        </Suspense>
      )}
    </div>
  );
}

/** For saving: a slow site doesn't hold it up. Logins get a late icon from the list's own lookup. */
const soon = (icon: Promise<string>) => Promise.race([icon, new Promise<string>((done) => setTimeout(done, 1500, ''))]);

function toInput(e: Entry): EntryInput {
  const { type, title, username, password, url, notes, codes, categoryId, favorite, icon, customFields, totp, urls, details } = e;
  return { type, title, username, password, url, notes, codes, categoryId, favorite, icon, customFields, totp, urls, details };
}

/** Add or edit an item in a dialog. Escape, the close button and the overlay all ask before discarding edits. */
export function EntryEditorDialog({
  state,
  categories,
  onSaved,
  onClose,
}: {
  state: EditorState | null;
  categories: Category[];
  onSaved: (entry: Entry) => void;
  onClose: () => void;
}) {
  // Keep showing the last form while the dialog animates out.
  const last = useRef(state);
  if (state) last.current = state;
  const s = last.current;
  const requestClose = useRef<() => void>(onClose);

  return (
    <Dialog
      open={!!state}
      onClose={() => requestClose.current()}
      size="lg"
      className="dialog-editor"
      bare
      title={s?.entry ? 'Edit item' : 'New item'}
      description={s?.entry ? s.entry.title : 'Everything you enter is encrypted before it’s saved.'}
    >
      {s && <EditorForm key={s.session} state={s} categories={categories} onSaved={onSaved} onClose={onClose} requestClose={requestClose} />}
    </Dialog>
  );
}

/**
 * Recovery codes as one block per code. Enter adds a block, Backspace on an
 * empty block removes it, and pasting several codes splits them into blocks.
 * Stored as before: one code per line.
 */
function CodeBlocks({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const codes = value === '' ? [''] : value.split('\n');
  const refs = useRef<(HTMLInputElement | null)[]>([]);
  // Focus lands in the same commit as the new block, so fast typing never goes to the old one.
  const pendingFocus = useRef<number | null>(null);
  const focusAt = (i: number) => {
    pendingFocus.current = i;
  };
  useLayoutEffect(() => {
    if (pendingFocus.current === null) return;
    refs.current[pendingFocus.current]?.focus();
    pendingFocus.current = null;
  });
  const update = (next: string[]) => onChange(next.join('\n'));

  return (
    <div className="code-blocks">
      <div className="code-grid">
        {codes.map((code, i) => (
          <div key={i} className="code-block">
            <span className="code-index" aria-hidden="true">
              {i + 1}
            </span>
            <input
              ref={(el) => {
                refs.current[i] = el;
              }}
              className="code-input"
              aria-label={`Recovery code ${i + 1}`}
              spellCheck={false}
              autoComplete="off"
              value={code}
              onChange={(e) => update(codes.map((c, j) => (j === i ? e.target.value : c)))}
              onPaste={(e) => {
                const pasted = e.clipboardData.getData('text');
                if (!/[\r\n]/.test(pasted)) return;
                const parts = pasted.split(/\r\n|\r|\n/).map((line) => line.trim()).filter(Boolean);
                if (!parts.length) return;
                e.preventDefault();
                const next = [...codes.slice(0, i), ...(code ? [code] : []), ...parts, ...codes.slice(i + 1)];
                update(next);
                focusAt(i + parts.length - (code ? 0 : 1));
              }}
              onKeyDown={(e) => {
                if (e.key === 'Enter' && !e.metaKey && !e.ctrlKey) {
                  e.preventDefault();
                  update([...codes.slice(0, i + 1), '', ...codes.slice(i + 1)]);
                  focusAt(i + 1);
                } else if (e.key === 'Backspace' && code === '' && codes.length > 1) {
                  e.preventDefault();
                  update(codes.filter((_, j) => j !== i));
                  focusAt(Math.max(0, i - 1));
                }
              }}
            />
            {codes.length > 1 && (
              <button type="button" className="code-remove" aria-label={`Remove code ${i + 1}`} onClick={() => update(codes.filter((_, j) => j !== i))}>
                <X size={13} />
              </button>
            )}
          </div>
        ))}
      </div>
      <Button
        variant="ghost"
        size="sm"
        icon={<Plus size={14} />}
        onClick={() => {
          update([...codes, '']);
          focusAt(codes.length);
        }}
      >
        Add code
      </Button>
    </div>
  );
}

function EditorForm({
  state,
  categories,
  onSaved,
  onClose,
  requestClose,
}: {
  state: EditorState;
  categories: Category[];
  onSaved: (entry: Entry) => void;
  onClose: () => void;
  requestClose: MutableRefObject<() => void>;
}) {
  const { entry } = state;
  const initial = useMemo(() => (entry ? toInput(entry) : blank(state.type, state.categoryId)), [entry, state.type, state.categoryId]);
  const [form, setForm] = useState<EntryInput>(initial);
  const { settings } = useSettings();
  const hideIcons = settings.hideIcons;
  const [showPassword, setShowPassword] = useState(!entry);
  const [generatorOpen, setGeneratorOpen] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [preview, setPreview] = useState<{ origin: string; icon: string } | null>(null);
  const confirm = useConfirm();
  const uid = useId();
  const fid = (name: string) => `${uid}-${name}`;

  const labels = FIELD_LABELS[form.type];
  const fields = detailFields(form.type);
  const hasSite = form.type !== 'note' && !fields.length;
  const hasSecret = form.type === 'login' || form.type === 'apiKey';
  const strength = useStrength(form.type === 'login' ? form.password : '', [form.username, form.title, hostname(form.url)]);
  const dirty = JSON.stringify(form) !== JSON.stringify(initial);
  const iconOrigin = hasSite && !hideIcons[form.type] && !form.icon ? siteIconOrigin(form.url) : '';
  const previewIcon = preview?.origin === iconOrigin ? preview.icon : '';
  const loadDraftIcon = useDraftSiteIcon(iconOrigin, (origin, icon) => setPreview({ origin, icon }));

  const set = <K extends keyof EntryInput>(k: K, v: EntryInput[K]) => setForm((f) => ({ ...f, [k]: v }));
  const setField = (i: number, patch: Partial<CustomField>) => set('customFields', form.customFields.map((f, j) => (j === i ? { ...f, ...patch } : f)));

  async function cancel() {
    if (saving) return;
    if (dirty && !(await confirm({ title: 'Discard changes?', body: 'Your edits to this item haven’t been saved.', confirmLabel: 'Discard', danger: true }))) return;
    onClose();
  }
  useEffect(() => {
    requestClose.current = () => void cancel();
  });

  async function submit(e?: FormEvent) {
    e?.preventDefault();
    if (!form.title.trim() || saving) return;
    setError(null);
    setSaving(true);
    try {
      // Fields the chosen kind doesn't show are cleared, so switching kinds never saves hidden leftovers
      // (a password typed before switching a new item to a secure note, say).
      // Only when the kind changed here: an existing item keeps any imported extras it already had.
      const t = form.type;
      const drop = !entry || entry.type !== t;
      const keep = (shown: boolean, v: string) => (shown || !drop ? v : '');
      const cleaned = {
        ...form,
        icon: form.icon || previewIcon || (iconOrigin ? await soon(loadDraftIcon(iconOrigin)) : ''),
        username: keep(hasSite, form.username),
        password: keep(t === 'login' || t === 'apiKey', form.password),
        url: keep(hasSite, form.url),
        notes: keep(t === 'note' || Boolean(entry?.notes), form.notes),
        codes: keep(t === 'recovery', form.codes.split('\n').map((c) => c.trim()).filter(Boolean).join('\n')),
        totp: keep(t === 'login', form.totp.trim()),
        urls: t === 'login' || !drop ? form.urls.map((u) => u.trim()).filter(Boolean) : [],
        details: fields.length ? { ...form.details, ...(form.details.expiry ? { expiry: tidyExpiry(form.details.expiry) } : {}) } : {},
        // Secure notes have no extra fields: a new note doesn't keep ones hidden by switching its kind.
        customFields: drop && t === 'note' ? [] : form.customFields.filter((f) => f.label.trim() || f.value),
      };
      onSaved(entry ? await api.updateEntry(entry.id, cleaned, entry.revision) : await api.createEntry(cleaned));
    } catch (err) {
      setError(errorMessage(err));
      setSaving(false);
    }
  }

  const onKeyDown = (e: KeyboardEvent) => {
    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      void submit();
    }
  };

  return (
    <form className="dialog-form" onSubmit={submit} onKeyDown={onKeyDown}>
      <div className="dialog-body editor" inert={saving}>
        {!entry && (
          <Segmented
            label="Item type"
            block
            value={form.type}
            onChange={(t) => set('type', t)}
            options={(Object.keys(TYPE_LABELS) as EntryType[]).map((t) => ({ value: t, label: TYPE_LABELS[t].one }))}
          />
        )}

        <div className="editor-identity">
          {!hideIcons[form.type] && (
            <IconPicker icon={form.icon || previewIcon} title={form.title} type={form.type} url={form.url} onChange={(icon) => set('icon', icon)} />
          )}
          <Field label="Name" htmlFor={fid('title')}>
            <Input
              id={fid('title')}
              className="input input-lg"
              required
              maxLength={200}
              // Focused by the dialog one frame after it opens, so the dialog paints first (no hitch).
              data-autofocus
              autoComplete="off"
              placeholder={form.type === 'login' ? 'e.g. GitHub' : form.type === 'apiKey' ? 'e.g. Stripe live key' : form.type === 'note' ? 'e.g. Wi-Fi details' : form.type === 'card' ? 'e.g. Everyday card' : form.type === 'identity' ? 'e.g. Home address' : 'e.g. Google account'}
              value={form.title}
              onChange={(e) => set('title', e.target.value)}
            />
          </Field>
          <IconButton
            label={form.favorite ? 'Remove from favorites' : 'Add to favorites'}
            className="editor-fav"
            aria-pressed={form.favorite}
            onClick={() => set('favorite', !form.favorite)}
          >
            <Star size={18} className={form.favorite ? 'is-fav' : undefined} />
          </IconButton>
        </div>

        {/* Keyed by type: the new fields fade in, the old ones leave at once, so switching never overlaps. */}
        <motion.section key={form.type} className="editor-section" initial={{ opacity: 0, y: 4 }} animate={{ opacity: 1, y: 0 }} transition={{ duration: 0.18, ease: [0.2, 0, 0, 1] }}>
          <h3 className="editor-section-title">Details</h3>

          {fields.length > 0 && (
            <div className="field-pair">
              {fields.map((f) => (
                <Field key={f.key} label={f.label} htmlFor={fid(`d-${f.key}`)}>
                  <div className={f.secret ? 'input-icon' : undefined}>
                    <Input
                      id={fid(`d-${f.key}`)}
                      className={`input${f.mono ? ' input-mono' : ''}`}
                      type={f.secret && !showPassword ? 'password' : 'text'}
                      autoComplete="off"
                      spellCheck={false}
                      maxLength={300}
                      placeholder={f.placeholder}
                      value={form.details[f.key] ?? ''}
                      onChange={(e) => set('details', { ...form.details, [f.key]: e.target.value })}
                    />
                    {f.secret && (
                      <IconButton label={showPassword ? `Hide ${f.label.toLowerCase()}` : `Show ${f.label.toLowerCase()}`} className="input-icon-trail" onClick={() => setShowPassword(!showPassword)}>
                        {showPassword ? <EyeOff size={16} /> : <Eye size={16} />}
                      </IconButton>
                    )}
                  </div>
                </Field>
              ))}
            </div>
          )}

          {hasSite && (
            <div className="field-pair">
              <Field label={labels.username} htmlFor={fid('username')}>
                <Input
                  id={fid('username')}
                  className="input"
                  autoComplete="off"
                  spellCheck={false}
                  maxLength={512}
                  placeholder={form.type === 'login' ? 'Email or username' : form.type === 'apiKey' ? 'Optional' : 'Email or username'}
                  value={form.username}
                  onChange={(e) => set('username', e.target.value)}
                />
              </Field>
              <Field label={labels.url} htmlFor={fid('url')}>
                <Input id={fid('url')} className="input" inputMode="url" autoComplete="off" spellCheck={false} placeholder="example.com" value={form.url} onChange={(e) => set('url', e.target.value)} />
              </Field>
            </div>
          )}

          {form.type === 'login' && (form.url || form.urls.length > 0) && (
            <div className="more-sites">
              {form.urls.map((u, i) => (
                <div key={i} className="more-site">
                  <input
                    className="input"
                    aria-label={`Website ${i + 2}`}
                    inputMode="url"
                    autoComplete="off"
                    spellCheck={false}
                    placeholder="another-site.com"
                    autoFocus={!u}
                    value={u}
                    onChange={(e) => set('urls', form.urls.map((x, j) => (j === i ? e.target.value : x)))}
                  />
                  <IconButton label={`Remove website ${i + 2}`} onClick={() => set('urls', form.urls.filter((_, j) => j !== i))}>
                    <X size={16} />
                  </IconButton>
                </div>
              ))}
              {form.urls.length < MAX_WEBSITES && (
                <Button variant="ghost" size="sm" icon={<Plus size={14} />} onClick={() => set('urls', [...form.urls, ''])}>
                  Add website
                </Button>
              )}
            </div>
          )}

          {hasSecret && (
            <div className="field">
              <label className="field-label" htmlFor={fid('password')}>
                {labels.password}
              </label>
              <div className="input-group">
                <div className="input-icon">
                  <input
                    id={fid('password')}
                    className="input input-mono"
                    type={showPassword ? 'text' : 'password'}
                    autoComplete="new-password"
                    spellCheck={false}
                    maxLength={4096}
                    value={form.password}
                    onChange={(e) => set('password', e.target.value)}
                  />
                  <IconButton label={showPassword ? `Hide ${labels.password.toLowerCase()}` : `Show ${labels.password.toLowerCase()}`} className="input-icon-trail" onClick={() => setShowPassword(!showPassword)}>
                    {showPassword ? <EyeOff size={16} /> : <Eye size={16} />}
                  </IconButton>
                </div>
                <Button variant={generatorOpen ? 'secondary' : 'outline'} icon={<Sparkles size={15} />} onClick={() => setGeneratorOpen(!generatorOpen)} aria-expanded={generatorOpen}>
                  Generate
                </Button>
              </div>
              {form.type === 'login' && form.password && !generatorOpen && <StrengthMeter result={strength} />}
              <AnimatePresence initial={false}>
                {generatorOpen && (
                  <motion.div className="collapse" {...collapse}>
                    <div className="editor-generator">
                      <Generator
                        compact
                        onUse={(pw) => {
                          set('password', pw);
                          setShowPassword(true);
                          setGeneratorOpen(false);
                        }}
                      />
                    </div>
                  </motion.div>
                )}
              </AnimatePresence>
              {entry && entry.password && form.password !== entry.password && <p className="field-hint">The old one is kept in this item’s password history.</p>}
            </div>
          )}

          {form.type === 'login' && (
            <Field
              label="Two-factor key"
              htmlFor={fid('totp')}
              hint={form.totp.trim() && !parseTotp(form.totp) ? <span className="text-danger">Keys can’t read this. Paste the setup key or the otpauth:// link the site shows.</span> : undefined}
            >
              <Input
                id={fid('totp')}
                className="input input-mono"
                type={showPassword ? 'text' : 'password'}
                autoComplete="off"
                spellCheck={false}
                maxLength={2048}
                placeholder="Setup key from the site"
                value={form.totp}
                onChange={(e) => set('totp', e.target.value)}
              />
            </Field>
          )}

          {form.type === 'recovery' && (
            <div className="field">
              <span className="field-label">Recovery codes</span>
              <CodeBlocks value={form.codes} onChange={(v) => set('codes', v)} />
            </div>
          )}

          {/* Secure notes have a text body. Other kinds only show it when they already have notes
              (from an import, say), so those are never hidden or lost. */}
          {(form.type === 'note' || state.entry?.notes) && (
            <Field label={labels.notes} htmlFor={fid('notes')}>
              <Input
                render={<textarea rows={form.type === 'note' ? 10 : 4} />}
                id={fid('notes')}
                className="input"
                placeholder="Write anything. It’s encrypted like everything else."
                value={form.notes}
                onChange={(e) => set('notes', e.target.value)}
              />
            </Field>
          )}
        </motion.section>

        {settings.categoriesEnabled && (
          <section className="editor-section">
            <h3 className="editor-section-title">Organise</h3>
            <Field label="Category" htmlFor={fid('category')}>
              <Select
                id={fid('category')}
                className="select-block"
                value={form.categoryId ?? ''}
                onChange={(v) => set('categoryId', v || null)}
                options={[{ value: '', label: 'None' }, ...categories.map((c) => ({ value: c.id, label: c.name }))]}
              />
            </Field>
          </section>
        )}

        {form.type !== 'note' && (
          <section className="editor-section">
            <h3 className="editor-section-title">Extra fields</h3>
            {form.customFields.length > 0 && (
              <div className="custom-fields">
                {form.customFields.map((f, i) => (
                  <div key={f.id} className="custom-field">
                    <input className="input" placeholder="Label" aria-label={`Field ${i + 1} label`} value={f.label} onChange={(e) => setField(i, { label: e.target.value })} />
                    <input
                      className={`input${f.hidden ? ' input-mono' : ''}`}
                      placeholder="Value"
                      aria-label={`Field ${i + 1} value`}
                      type={f.hidden ? 'password' : 'text'}
                      autoComplete="off"
                      value={f.value}
                      onChange={(e) => setField(i, { value: e.target.value })}
                    />
                    <IconButton label={f.hidden ? 'Show value' : 'Hide value'} onClick={() => setField(i, { hidden: !f.hidden })} aria-pressed={f.hidden}>
                      {f.hidden ? <EyeOff size={16} /> : <Eye size={16} />}
                    </IconButton>
                    <IconButton label="Remove field" onClick={() => set('customFields', form.customFields.filter((_, j) => j !== i))}>
                      <X size={16} />
                    </IconButton>
                  </div>
                ))}
              </div>
            )}
            <div>
              <Button
                variant="ghost"
                size="sm"
                icon={<Plus size={14} />}
                onClick={() => set('customFields', [...form.customFields, { id: crypto.randomUUID(), label: '', value: '', hidden: false }])}
              >
                Add field
              </Button>
            </div>
          </section>
        )}

        {error && (
          <p className="form-error" role="alert">
            {error}
          </p>
        )}
      </div>

      <footer className="dialog-foot">
        <span className="dialog-hint">
          <Kbd>{`${modKey}↵`}</Kbd> to save
        </span>
        <Button variant="outline" disabled={saving} onClick={() => void cancel()}>
          Cancel
        </Button>
        <Button type="submit" variant="primary" loading={saving} disabled={!form.title.trim()}>
          {entry ? 'Save changes' : 'Save item'}
        </Button>
      </footer>
    </form>
  );
}
