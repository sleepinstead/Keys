import { useState } from 'react';
import type { FormEvent } from 'react';
import { createPortal } from 'react-dom';
import { Eye, EyeOff, Printer } from 'lucide-react';
import { api, errorMessage } from '../api.ts';
import { useConfirm, useCopy, useToast } from '../context.tsx';
import type { Credential, VaultStatus } from '../../shared/types.ts';
import { formatDate } from '../util.ts';
import { CREDENTIAL_NAMES } from './credential.tsx';
import { CredentialField } from './CredentialField.tsx';
import { Button, CopyButton, Dialog, Field, Input, StrengthMeter, useStrength } from './ui.tsx';

interface Kit {
  recoveryKey: string;
  path: string;
  createdAt: number;
}

/** The sheet of paper: hidden on screen, the only thing that prints. */
function KitSheet({ kit, pin }: { kit: Kit; pin: boolean }) {
  return createPortal(
    <div className="kit-sheet" aria-hidden="true">
      <h1>Keys emergency kit</h1>
      <p>This recovery key opens your vault if you forget your password or PIN. Keep this page somewhere safe, away from your computer.</p>
      <h2>Recovery key</h2>
      <p className="kit-key">{kit.recoveryKey}</p>
      <h2>Your database</h2>
      <p>{kit.path}</p>
      <h2>To use it</h2>
      <ol>
        <li>Open Keys and choose “Forgot your {pin ? 'PIN' : 'password'}?” on the lock screen.</li>
        <li>Type the recovery key above.</li>
        <li>Choose a new master password, then make a new kit: this key works once.</li>
      </ol>
      <p>
        Made {formatDate(kit.createdAt)}. Anyone with this page and your database can open your vault. Changing your password or PIN ends this kit.
      </p>
    </div>,
    document.body,
  );
}

/** Settings row: make, replace or remove the emergency kit. */
export function RecoveryKitRow({ credential, on, onChanged }: { credential: Credential; on: boolean; onChanged: () => Promise<void> }) {
  const [open, setOpen] = useState(false);
  const [current, setCurrent] = useState('');
  const [kit, setKit] = useState<Kit | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const confirm = useConfirm();
  const toast = useToast();
  const copy = useCopy();

  const close = () => {
    if (busy) return; // the key is shown once, and the earlier one has already stopped working
    setOpen(false);
    setCurrent('');
    setKit(null);
    setError(null);
  };
  async function create(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      setKit(await api.createRecoveryKit(current));
      setCurrent('');
      await onChanged();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }
  async function remove() {
    const ok = await confirm({ title: 'Remove the emergency kit?', body: 'The recovery key you printed stops working.', confirmLabel: 'Remove kit', danger: true });
    if (!ok) return;
    try {
      await api.removeRecoveryKit();
      toast('Emergency kit removed');
    } catch (err) {
      toast(errorMessage(err), 'error');
    }
    await onChanged();
  }

  return (
    <div className="setting-row">
      <div>
        <div className="setting-label">Emergency kit</div>
        <div className="setting-desc">{on ? 'Your recovery key can open this vault.' : `A printed key that opens your vault if you forget your ${CREDENTIAL_NAMES[credential.type]}.`}</div>
      </div>
      <div className="row-buttons">
        {on && (
          <Button size="sm" variant="outline" onClick={() => void remove()}>
            Remove
          </Button>
        )}
        <Button size="sm" variant="outline" onClick={() => setOpen(true)}>
          {on ? 'New kit' : 'Create'}
        </Button>
      </div>
      <Dialog
        open={open}
        onClose={close}
        size="sm"
        bare
        title={kit ? 'Your recovery key' : 'Emergency kit'}
        description={
          kit
            ? 'Print it or write it down now. Keys doesn’t keep it, so it can’t be shown again.'
            : `Keys makes a recovery key for you to print.${on ? ' Your earlier kit stops working.' : ''} Anyone with it and your database can open your vault.`
        }
      >
        <form className="dialog-form" onSubmit={create}>
          <div className="dialog-body stack">
            {kit ? (
              <>
                <div className="kit-key-box">
                  <span className="kit-key">{kit.recoveryKey}</span>
                  <CopyButton label="Copy recovery key" onCopy={() => copy(kit.recoveryKey, 'recovery key')} />
                </div>
                <KitSheet kit={kit} pin={credential.type === 'pin'} />
              </>
            ) : (
              <CredentialField credential={credential} id="kit-current" label={`Your ${CREDENTIAL_NAMES[credential.type]}`} value={current} onChange={setCurrent} />
            )}
            {error && (
              <p className="form-error" role="alert">
                {error}
              </p>
            )}
          </div>
          <footer className="dialog-foot">
            <Button variant="outline" onClick={close}>
              {kit ? 'Done' : 'Cancel'}
            </Button>
            {kit ? (
              <Button variant="primary" icon={<Printer size={15} />} onClick={() => window.print()}>
                Print
              </Button>
            ) : (
              <Button type="submit" variant="primary" loading={busy} disabled={!current}>
                Create kit
              </Button>
            )}
          </footer>
        </form>
      </Dialog>
    </div>
  );
}

/** Lock screen: open with the kit's key and choose a new master password. */
export function RecoveryDialog({ open, onClose, onRecovered }: { open: boolean; onClose: () => void; onRecovered: (s: VaultStatus) => void }) {
  const [recoveryKey, setRecoveryKey] = useState('');
  const [next, setNext] = useState('');
  const [again, setAgain] = useState('');
  const [show, setShow] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const strength = useStrength(open ? next : '');
  const ready = recoveryKey.replace(/[^a-z0-9]/gi, '').length === 32 && next.length >= 10 && again === next && (strength?.score ?? 0) >= 3;

  const close = () => {
    setRecoveryKey('');
    setNext('');
    setAgain('');
    setError(null);
    onClose();
  };
  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!ready || busy) return;
    setBusy(true);
    setError(null);
    try {
      const status = await api.unlockRecovery(recoveryKey, next);
      close();
      onRecovered(status);
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open={open} onClose={close} size="sm" bare title="Use your emergency kit" description="Type the recovery key from your kit, then choose a new master password.">
      <form className="dialog-form" onSubmit={submit}>
        <div className="dialog-body stack">
          <Field label="Recovery key" htmlFor="kit-key">
            <Input
              id="kit-key"
              className="input input-mono"
              autoComplete="off"
              autoCapitalize="characters"
              spellCheck={false}
              data-autofocus
              value={recoveryKey}
              onChange={(e) => setRecoveryKey(e.target.value)}
            />
          </Field>
          <div className="field">
            <div className="otp-head">
              <label htmlFor="kit-next" className="field-label">
                New master password
              </label>
              <button type="button" className="otp-reveal" onClick={() => setShow(!show)} aria-pressed={show}>
                {show ? <EyeOff size={14} /> : <Eye size={14} />}
                {show ? 'Hide' : 'Show'}
              </button>
            </div>
            <input id="kit-next" type={show ? 'text' : 'password'} className="input" autoComplete="new-password" spellCheck={false} value={next} onChange={(e) => setNext(e.target.value)} />
            {next && <StrengthMeter result={strength} />}
          </div>
          <Field label="Type it again" htmlFor="kit-again">
            <Input id="kit-again" type={show ? 'text' : 'password'} className="input" autoComplete="new-password" spellCheck={false} value={again} onChange={(e) => setAgain(e.target.value)} />
          </Field>
          <p className="field-hint">At least 10 characters, rated Strong or better.</p>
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
          <Button type="submit" variant="primary" loading={busy} disabled={!ready}>
            Open vault
          </Button>
        </footer>
      </form>
    </Dialog>
  );
}
