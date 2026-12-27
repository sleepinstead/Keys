import { isValidElement, useCallback, useEffect, useId, useMemo, useRef, useState } from 'react';
import type { ButtonHTMLAttributes, CSSProperties, MouseEvent as ReactMouseEvent, ReactElement, ReactNode, Ref } from 'react';
import { AnimatePresence, motion } from 'motion/react';
import { Button as BaseButton } from '@base-ui/react/button';
import { Dialog as BaseDialog } from '@base-ui/react/dialog';
import { Field as BaseField } from '@base-ui/react/field';
import { Menu as BaseMenu } from '@base-ui/react/menu';
import { Radio } from '@base-ui/react/radio';
import { RadioGroup } from '@base-ui/react/radio-group';
import { Switch as BaseSwitch } from '@base-ui/react/switch';
import { Tooltip as BaseTooltip } from '@base-ui/react/tooltip';
import { Check, Copy, Folder, X } from 'lucide-react';
import { api } from '../api.ts';
import { quick } from '../motion.ts';
import { isMac } from '../util.ts';
import { CATEGORY_COLORS } from '../../shared/types.ts';
import type { CategoryColor, EntryType, StrengthResult } from '../../shared/types.ts';

export { Input } from '@base-ui/react/input';
export { Toggle as ToggleButton } from '@base-ui/react/toggle';
export { RadioGroup };

// ---------------------------------------------------------------- tooltip

export function Tooltip({
  content,
  shortcut,
  side = 'top',
  children,
  disabled,
}: {
  content: ReactNode;
  shortcut?: string;
  side?: 'top' | 'bottom' | 'right';
  children: ReactNode;
  disabled?: boolean;
}) {
  return (
    <BaseTooltip.Root disabled={disabled} disableHoverablePopup>
      <span className="tt-anchor">
        <BaseTooltip.Trigger render={isValidElement(children) ? children : <span>{children}</span>} />
      </span>
      <BaseTooltip.Portal>
        <BaseTooltip.Positioner className="tooltip-positioner" side={side} sideOffset={8} collisionPadding={8}>
          <BaseTooltip.Popup className="tooltip">
            <span>{content}</span>
            {shortcut && <Kbd tone="tooltip">{shortcut}</Kbd>}
          </BaseTooltip.Popup>
        </BaseTooltip.Positioner>
      </BaseTooltip.Portal>
    </BaseTooltip.Root>
  );
}

// ---------------------------------------------------------------- buttons

type Variant = 'primary' | 'secondary' | 'outline' | 'ghost' | 'danger';

export function Button({
  variant = 'outline',
  size,
  icon,
  iconRight,
  loading,
  children,
  className = '',
  disabled,
  ...rest
}: ButtonHTMLAttributes<HTMLButtonElement> & { variant?: Variant; size?: 'sm' | 'lg'; icon?: ReactNode; iconRight?: ReactNode; loading?: boolean }) {
  return (
    <BaseButton
      type="button"
      className={`btn btn-${variant}${size ? ` btn-${size}` : ''} ${className}`.trim()}
      disabled={disabled || loading}
      aria-busy={loading || undefined}
      {...rest}
    >
      {loading ? <Spinner /> : icon}
      {children !== undefined && <span>{children}</span>}
      {iconRight}
    </BaseButton>
  );
}

/** Icon-only button. Its label doubles as the tooltip and the accessible name. */
export function IconButton({
  label,
  shortcut,
  tooltipSide,
  children,
  className = '',
  variant = 'ghost',
  ...rest
}: ButtonHTMLAttributes<HTMLButtonElement> & { ref?: Ref<HTMLButtonElement>; label: string; shortcut?: string; tooltipSide?: 'top' | 'bottom' | 'right'; variant?: 'ghost' | 'outline' }) {
  return (
    <Tooltip content={label} shortcut={shortcut} side={tooltipSide}>
      <BaseButton type="button" className={`icon-btn icon-btn-${variant} ${className}`.trim()} aria-label={label} {...rest}>
        {children}
      </BaseButton>
    </Tooltip>
  );
}

export function Spinner({ size = 16 }: { size?: number }) {
  return (
    <svg className="spinner" width={size} height={size} viewBox="0 0 24 24" aria-hidden="true">
      <circle cx="12" cy="12" r="9" fill="none" stroke="currentColor" strokeOpacity="0.2" strokeWidth="3" />
      <path d="M21 12a9 9 0 0 0-9-9" fill="none" stroke="currentColor" strokeWidth="3" strokeLinecap="round" />
    </svg>
  );
}

/** Splits "⌘⇧L" or "CtrlK" into ["⌘", "⇧", "L"] so each key gets a little room. */
function keyParts(combo: string): string[] {
  const parts: string[] = [];
  let rest = combo;
  for (let m = rest.match(/^(⌘|⇧|⌥|⌃|Ctrl\+?|Shift\+?|Alt\+?)/); m && rest.length > m[1]!.length; m = rest.match(/^(⌘|⇧|⌥|⌃|Ctrl\+?|Shift\+?|Alt\+?)/)) {
    const key = m[1]!.replace('+', '');
    // Windows names modifier keys in words.
    parts.push(isMac ? key : key === '⇧' ? 'Shift' : key === '⌥' ? 'Alt' : key);
    rest = rest.slice(m[1]!.length);
  }
  if (rest) parts.push(rest);
  return parts;
}

/** A keyboard shortcut: one soft, filled key cap holding the whole combination. */
export function Kbd({ children, tone }: { children: ReactNode; tone?: 'tooltip' }) {
  return (
    <kbd className="kbd" data-tone={tone}>
      {typeof children === 'string' ? keyParts(children).map((k, i) => <span key={i}>{k}</span>) : children}
    </kbd>
  );
}

/** Copy button that briefly shows a check once the copy lands. */
export function CopyButton({ label, onCopy }: { label: string; onCopy: () => Promise<boolean> }) {
  const [done, setDone] = useState(false);
  const timer = useRef<number | undefined>(undefined);
  useEffect(() => () => window.clearTimeout(timer.current), []);
  return (
    <IconButton
      label={done ? 'Copied' : label}
      className={done ? 'is-done' : undefined}
      onClick={async () => {
        if (await onCopy()) {
          setDone(true);
          window.clearTimeout(timer.current);
          timer.current = window.setTimeout(() => setDone(false), 1500);
        }
      }}
    >
      {done ? <Check size={16} strokeWidth={2.4} /> : <Copy size={16} />}
    </IconButton>
  );
}

// -------------------------------------------------------------- identity

/** A category's folder: plain grey, or filled with its colour. */
export function FolderIcon({ color, size = 16 }: { color?: CategoryColor | null; size?: number }) {
  if (!color) return <Folder size={size} />;
  const hex = CATEGORY_COLORS[color];
  return <Folder size={size} className="folder-tinted" color={hex} fill={hex} fillOpacity={0.2} />;
}

/** Neutral tile with the item's first letter, or its picture when it has one. Every kind starts with the letter. */
export function Monogram({ title, size = 'md', icon }: { title: string; type: EntryType; size?: 'sm' | 'md' | 'lg'; icon?: string }) {
  const letter = (title.match(/[\p{L}\p{N}]/u)?.[0] ?? '?').toUpperCase();
  const tint = icon?.startsWith('tint:') ? (icon.slice(5) as CategoryColor) : null;
  const isImage = !!icon && icon !== 'none' && !tint;
  return (
    <span
      className={`mono mono-${size}${isImage ? ' mono-has-img' : ''}${tint ? ' mono-tint' : ''}`}
      style={tint ? ({ '--tone': CATEGORY_COLORS[tint] } as CSSProperties) : undefined}
      aria-hidden="true"
    >
      {isImage ? <img className="mono-img" src={icon} alt="" draggable={false} /> : <span className="mono-letter">{letter}</span>}
    </span>
  );
}

// ---------------------------------------------------------------- secrets

/** Monospace secret; digits and symbols are slightly muted so look-alikes are easier to tell apart. */
export function SecretText({ value, className = '' }: { value: string; className?: string }) {
  return (
    <span className={`secret ${className}`.trim()}>
      {/* Coloured characters for the eye; the plain value for screen readers (aria-label on a span isn't read). */}
      <span aria-hidden="true">
        {[...value].map((ch, i) => (
          <span key={i} className={/[0-9]/.test(ch) ? 'ch-digit' : /[\p{L}]/u.test(ch) ? undefined : 'ch-symbol'}>
            {ch}
          </span>
        ))}
      </span>
      <span className="visually-hidden">{value}</span>
    </span>
  );
}

// --------------------------------------------------------------- strength

export function useStrength(password: string, userInputs: string[] = [], delay = 140): StrengthResult | null {
  const inputsKey = userInputs.join('\u0000');
  const revision = useMemo(() => Symbol(), [password, inputsKey]);
  const [rated, setRated] = useState<{ revision: symbol; result: StrengthResult } | null>(null);
  useEffect(() => {
    if (!password) return;
    let cancelled = false;
    const t = window.setTimeout(() => {
      api
        .strength(password, inputsKey ? inputsKey.split('\u0000') : [])
        .then((result) => !cancelled && setRated({ revision, result }))
        .catch(() => {});
    }, delay);
    return () => {
      cancelled = true;
      window.clearTimeout(t);
    };
  }, [password, inputsKey, delay, revision]);
  return rated?.revision === revision ? rated.result : null;
}

export const STRENGTH_WORDS = ['Very weak', 'Weak', 'Fair', 'Strong', 'Very strong'];
export const STRENGTH_TONE: readonly ('bad' | 'warn' | 'good')[] = ['bad', 'bad', 'warn', 'good', 'good'];

/** Four segments that fill with the zxcvbn score. */
export function StrengthMeter({ result }: { result: StrengthResult | null }) {
  const score = result?.score ?? -1;
  const tone = score < 0 ? 'none' : STRENGTH_TONE[score];
  const filled = score < 0 ? 0 : Math.max(1, score);
  return (
    <div className="strength" data-tone={tone}>
      <div
        className="strength-bar"
        role="meter"
        aria-label="Password strength"
        aria-valuemin={0}
        aria-valuemax={4}
        aria-valuenow={Math.max(0, score)}
        aria-valuetext={score >= 0 ? STRENGTH_WORDS[score] : 'Not rated'}
      >
        {[1, 2, 3, 4].map((i) => (
          <span key={i} data-on={i <= filled || undefined} />
        ))}
      </div>
      <div className="strength-text">
        {result ? (
          <>
            <strong>{STRENGTH_WORDS[result.score]}</strong>
            <span>Takes {result.crackTime} to crack</span>
          </>
        ) : (
          <span>&nbsp;</span>
        )}
      </div>
    </div>
  );
}

// ----------------------------------------------------------------- inputs

export function Field({ label, hint, children, htmlFor }: { label: string; hint?: ReactNode; children: ReactNode; htmlFor?: string }) {
  return (
    <BaseField.Root className="field">
      <BaseField.Label className="field-label" htmlFor={htmlFor}>{label}</BaseField.Label>
      {children}
      {hint && <BaseField.Description className="field-hint">{hint}</BaseField.Description>}
    </BaseField.Root>
  );
}

export function Switch({ checked, onChange, label, id, disabled }: { checked: boolean; onChange: (v: boolean) => void; label?: string; id?: string; disabled?: boolean }) {
  return (
    <BaseSwitch.Root
      render={<button type="button" />}
      nativeButton
      id={id}
      checked={checked}
      onCheckedChange={onChange}
      aria-label={label}
      className="switch"
      disabled={disabled}
    >
      <BaseSwitch.Thumb className="switch-knob" />
    </BaseSwitch.Root>
  );
}

// ------------------------------------------------------------ radio groups

export function RadioOption<T>(props: Omit<Radio.Root.Props<T>, 'render' | 'nativeButton'>) {
  return <Radio.Root<T> {...props} nativeButton render={<button type="button" />} />;
}

/** Tabs-style segmented control; the white pill slides to the chosen option. */
export function Segmented<T extends string>({
  options,
  value,
  onChange,
  label,
  size,
  block,
}: {
  options: { value: T; label: ReactNode }[];
  value: T;
  onChange: (v: T) => void;
  label: string;
  size?: 'sm';
  block?: boolean;
}) {
  const id = useId();
  return (
    <RadioGroup className={`segmented${size ? ` segmented-${size}` : ''}${block ? ' segmented-block' : ''}`} aria-label={label} value={value} onValueChange={onChange}>
      {options.map((o) => (
        <RadioOption key={o.value} value={o.value}>
          {value === o.value && <motion.span layoutId={`seg-${id}`} className="segmented-pill" transition={quick} />}
          <span className="segmented-label">{o.label}</span>
        </RadioOption>
      ))}
    </RadioGroup>
  );
}

export function EmptyState({ icon, title, children }: { icon?: ReactNode; title: string; children?: ReactNode }) {
  return (
    <div className="empty">
      {icon && <div className="empty-icon">{icon}</div>}
      <h3>{title}</h3>
      {children}
    </div>
  );
}

/**
 * What a popup shows. Its owner forgets the item (or the step) the moment it closes, so while it fades
 * out it keeps what it last showed open.
 */
function useHeld<T>(open: boolean, value: T): T {
  const held = useRef(value);
  if (open) held.current = value;
  return held.current;
}

// ------------------------------------------------------------------- menu

export interface MenuItem {
  label: string;
  icon?: ReactNode;
  onSelect: () => void;
  danger?: boolean;
  checked?: boolean;
  shortcut?: string;
  separatorBefore?: boolean;
  /** Shown but not choosable, e.g. removing the last copy of an account. */
  disabled?: boolean;
}

function MenuButtons({ items }: { items: MenuItem[] }) {
  const buttons = items.map((item, index) => {
    const props = {
      render: <button type="button" />,
      nativeButton: true,
      className: item.danger ? 'is-danger' : undefined,
      disabled: item.disabled,
      label: item.label,
      onClick: item.onSelect,
    };
    const contents = (
      <>
        {item.icon && <span className="menu-icon" aria-hidden="true">{item.icon}</span>}
        <span className="menu-label">{item.label}</span>
        {item.shortcut && <Kbd>{item.shortcut}</Kbd>}
        {item.checked && <Check size={15} className="menu-check" aria-hidden="true" />}
      </>
    );
    return (
      <div key={`${index}-${item.label}`}>
        {item.separatorBefore && <BaseMenu.Separator className="menu-sep" />}
        {item.checked === undefined
          ? <BaseMenu.Item {...props}>{contents}</BaseMenu.Item>
          : <BaseMenu.RadioItem {...props} value={item.label} closeOnClick>{contents}</BaseMenu.RadioItem>}
      </div>
    );
  });

  return items.some((item) => item.checked !== undefined)
    ? <BaseMenu.RadioGroup value={items.find((item) => item.checked)?.label ?? ''}>{buttons}</BaseMenu.RadioGroup>
    : <>{buttons}</>;
}

/**
 * Right-click (or the keyboard's menu key) on a row opens a menu for that row.
 * Returns the open menu, a handler for `onContextMenu`, and a closer.
 */
export function useContextMenu<T>() {
  const [menu, setMenu] = useState<{ x: number; y: number; target: T; row: HTMLElement } | null>(null);
  const open = useCallback((e: ReactMouseEvent<HTMLElement>, target: T) => {
    e.preventDefault();
    const r = e.currentTarget.getBoundingClientRect();
    const keyboard = e.clientX === 0 && e.clientY === 0; // the menu key reports no pointer position
    setMenu({ x: keyboard ? r.left + 16 : e.clientX, y: keyboard ? r.bottom : e.clientY, target, row: e.currentTarget });
  }, []);
  const close = useCallback(() => setMenu(null), []);
  return { menu, open, close };
}

export function ContextMenu({ onClose, ...now }: { at: { x: number; y: number } | null; items: MenuItem[]; label: string; onClose: () => void; returnTo?: HTMLElement | null }) {
  const open = now.at !== null;
  const { at, items, label, returnTo } = useHeld(open, now);
  const anchor = useMemo(() => at ? {
    contextElement: returnTo ?? undefined,
    getBoundingClientRect: () => new DOMRect(at.x, at.y, 0, 0),
  } : null, [at, returnTo]);

  return (
    <BaseMenu.Root open={open} onOpenChange={(open) => { if (!open) onClose(); }} modal={false}>
      <BaseMenu.Portal>
        <BaseMenu.Positioner className="menu-positioner" anchor={anchor} align="start" collisionPadding={8}>
          <BaseMenu.Popup aria-label={label} className="menu menu-context" finalFocus={() => returnTo ?? false}>
            <MenuButtons items={items} />
          </BaseMenu.Popup>
        </BaseMenu.Positioner>
      </BaseMenu.Portal>
    </BaseMenu.Root>
  );
}

export function Menu({
  trigger,
  items,
  align = 'end',
  label,
  heading,
  footer,
}: {
  trigger: ReactElement;
  items: MenuItem[];
  align?: 'start' | 'end';
  label: string;
  heading?: string;
  footer?: ReactNode;
}) {
  return (
    <BaseMenu.Root modal={false}>
      <BaseMenu.Trigger render={trigger} />
      <BaseMenu.Portal>
        <BaseMenu.Positioner className="menu-positioner" align={align} sideOffset={6} collisionPadding={8}>
          <BaseMenu.Popup aria-label={label} className="menu">
            {heading && <div className="menu-heading" aria-hidden="true">{heading}</div>}
            <MenuButtons items={items} />
            {footer}
          </BaseMenu.Popup>
        </BaseMenu.Positioner>
      </BaseMenu.Portal>
    </BaseMenu.Root>
  );
}

// ----------------------------------------------------------------- dialog

/**
 * Modal dialog: dims the app, traps focus, closes on Escape or a click outside
 * (both go through `onClose`, so callers can confirm before discarding work).
 */
export function Dialog({
  open,
  onClose,
  returnFocus,
  ...now
}: {
  open: boolean;
  onClose: () => void;
  title: ReactNode;
  description?: ReactNode;
  children?: ReactNode;
  footer?: ReactNode;
  size?: 'sm' | 'md' | 'lg';
  hideClose?: boolean;
  /** Render children as-is (for content that brings its own body and footer, like a form). */
  bare?: boolean;
  className?: string;
  placement?: 'center' | 'right' | 'palette';
  returnFocus?: () => HTMLElement | null;
}) {
  const panel = useRef<HTMLDivElement>(null);
  const { title, description, children, footer, size = 'md', hideClose, bare, className = '', placement = 'center' } = useHeld(open, now);

  return (
    <BaseDialog.Root open={open} onOpenChange={(next) => { if (!next) onClose(); }}>
      <BaseDialog.Portal className={placement === 'palette' ? 'palette-layer' : placement === 'right' ? 'dialog-layer dialog-layer-right' : 'dialog-layer'}>
        <BaseDialog.Backdrop className="dialog-overlay" />
        <BaseDialog.Popup
          ref={panel}
          className={`dialog dialog-${size} ${className}`.trim()}
          initialFocus={(interaction) => {
            const popup = panel.current;
            if (!popup || interaction === 'touch') return popup ?? true;
            const preferred = popup.querySelector<HTMLElement>('[data-autofocus], [autofocus]');
            if (preferred && preferred.getClientRects().length) return preferred;
            const controls = popup.querySelectorAll<HTMLElement>(
              'input:not([type="hidden"]):not(:disabled), textarea:not(:disabled), select:not(:disabled), button:not([data-dialog-close]):not(:disabled)',
            );
            return [...controls].find((control) => control.tabIndex >= 0 && control.getClientRects().length && !control.closest('[inert]')) ?? popup;
          }}
          finalFocus={returnFocus}
        >
          {placement === 'palette' ? <BaseDialog.Title className="visually-hidden">{title}</BaseDialog.Title> : (
            <header className="dialog-head">
              <div>
                <BaseDialog.Title>{title}</BaseDialog.Title>
                {description && <BaseDialog.Description className="dialog-desc">{description}</BaseDialog.Description>}
              </div>
              {!hideClose && (
                <BaseDialog.Close render={<IconButton label="Close" shortcut="Esc" data-dialog-close />}>
                  <X size={17} />
                </BaseDialog.Close>
              )}
            </header>
          )}
          {bare ? children : children !== undefined && <div className="dialog-body">{children}</div>}
          {footer && <footer className="dialog-foot">{footer}</footer>}
        </BaseDialog.Popup>
      </BaseDialog.Portal>
    </BaseDialog.Root>
  );
}

// -------------------------------------------------------------- OTP input

/**
 * Numeric one-digit-per-box input, like a verification-code field. One real input sits on
 * top (transparent) so typing, paste, autofill, backspace and screen readers all just work;
 * the boxes are a picture of its value. Six-digit codes show as two groups of three.
 */
export function OtpInput({
  id,
  length,
  value,
  onChange,
  onComplete,
  label,
  masked = true,
  invalid = false,
  success = false,
  disabled = false,
  autoFocus = false,
  size = 'lg',
  describedBy,
}: {
  success?: boolean;
  id: string;
  length: number;
  value: string;
  onChange: (v: string) => void;
  onComplete?: (v: string) => void;
  label: string;
  masked?: boolean;
  invalid?: boolean;
  disabled?: boolean;
  autoFocus?: boolean;
  size?: 'lg' | 'md';
  describedBy?: string;
}) {
  const input = useRef<HTMLInputElement>(null);
  const [focused, setFocused] = useState(false);
  useEffect(() => {
    if (autoFocus && !disabled) input.current?.focus();
  }, [autoFocus, disabled]);
  const groupAt = length === 6 ? 3 : -1;
  // A new failure replays the shake even if the previous one is still marked invalid.
  const [shakes, setShakes] = useState(0);
  useEffect(() => {
    if (invalid) setShakes((n) => n + 1);
  }, [invalid]);
  // A wrong PIN is checked with the field disabled, which drops focus: take it back for the retry.
  useEffect(() => {
    if (invalid && !disabled) input.current?.focus();
  }, [invalid, disabled]);

  return (
    <div className={`otp otp-${size}`} data-length={length} data-shake={shakes % 2} data-invalid={invalid || undefined} data-success={success || undefined} data-disabled={(disabled && !success) || undefined} onClick={() => input.current?.focus()}>
      <label htmlFor={id} className="visually-hidden">
        {label}
      </label>
      <input
        ref={input}
        id={id}
        className="otp-input"
        type={masked ? 'password' : 'text'}
        inputMode="numeric"
        pattern="[0-9]*"
        autoComplete="off"
        maxLength={length}
        value={value}
        disabled={disabled}
        aria-invalid={invalid || undefined}
        aria-describedby={describedBy}
        onFocus={() => setFocused(true)}
        onBlur={() => setFocused(false)}
        onChange={(e) => {
          const next = e.target.value.replace(/\D/g, '').slice(0, length);
          onChange(next);
          if (next.length === length) onComplete?.(next);
        }}
        onSelect={(e) => {
          const el = e.currentTarget;
          if (el.selectionStart !== el.value.length) el.setSelectionRange(el.value.length, el.value.length);
        }}
      />
      {Array.from({ length }, (_, i) => {
        const ch = value[i];
        const current = focused && i === Math.min(value.length, length - 1) && (ch === undefined || value.length === length);
        return (
          <span key={i} className="otp-slot">
            {i === groupAt && <span className="otp-sep" aria-hidden="true" />}
            <span
              className="otp-cell"
              data-filled={ch !== undefined || undefined}
              data-current={current || undefined}
              style={{ '--i': i } as CSSProperties}
              aria-hidden="true"
            >
              <AnimatePresence initial={false}>
                {ch !== undefined && (
                  <motion.span
                    key={masked ? 'dot' : `d${ch}`}
                    className={masked ? 'otp-dot' : 'otp-digit'}
                    initial={{ scale: 0.2, opacity: 0, y: masked ? 0 : 6 }}
                    animate={{ scale: 1, opacity: 1, y: 0 }}
                    exit={{ scale: 0.4, opacity: 0, transition: { duration: 0.1 } }}
                    transition={{ type: 'spring', stiffness: 700, damping: 28, mass: 0.6 }}
                  >
                    {masked ? null : ch}
                  </motion.span>
                )}
              </AnimatePresence>
              {current && ch === undefined && <span className="otp-caret" />}
            </span>
          </span>
        );
      })}
    </div>
  );
}

/**
 * Ref for a page's fixed title bar: keeps `--page-head-h` on its scrolling pane in step with the
 * bar's height, so side panels can stay put just below it while the list scrolls.
 */
export function stickyHead(el: HTMLElement | null) {
  const pane = el?.closest<HTMLElement>('.page-pane');
  if (!el || !pane) return;
  const sync = () => pane.style.setProperty('--page-head-h', `${el.offsetHeight}px`);
  sync();
  const watch = new ResizeObserver(sync);
  watch.observe(el);
  return () => watch.disconnect();
}
