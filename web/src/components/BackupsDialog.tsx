import { useEffect, useState } from 'react';
import type { FormEvent } from 'react';
import { ArrowLeft, HardDriveDownload } from 'lucide-react';
import { api, errorMessage } from '../api.ts';
import { useToast } from '../context.tsx';
import type { AutoBackup, Credential } from '../../shared/types.ts';
import { formatSize, timeAgo } from '../util.ts';
import { CREDENTIAL_NAMES } from './credential.tsx';
import { CredentialField } from './CredentialField.tsx';
import { Button, Dialog, Spinner } from './ui.tsx';

const when = (t: number) => new Date(t).toLocaleString(undefined, { day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' });

/** The copies Keys made by itself: go back to one, or make one now. */
export function BackupsDialog({ open, credential, onClose, onRestored }: {
  open: boolean;
  /** Null when the database can't be opened, so there's nothing to confirm with. */
  credential: Credential | null;
  onClose: () => void;
  onRestored: () => void;
}) {
  const [list, setList] = useState<AutoBackup[] | null>(null);
  const [chosen, setChosen] = useState<AutoBackup | null>(null);
  const [current, setCurrent] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const toast = useToast();
  const asks = credential !== null && credential.type !== 'none';

  useEffect(() => {
    if (!open) return;
    setChosen(null);
    setCurrent('');
    setError(null);
    api.backups().then(setList, (err) => setError(errorMessage(err)));
  }, [open]);

  async function run(work: () => Promise<void>) {
    setBusy(true);
    setError(null);
    try {
      await work();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }
  const restore = (e: FormEvent) => {
    e.preventDefault();
    if (!chosen) return;
    void run(async () => {
      await api.restoreBackup(chosen.name, asks ? current : undefined);
      onRestored();
    });
  };

  return (
    <Dialog
      open={open}
      onClose={onClose}
      size="sm"
      bare
      title={chosen ? 'Restore this backup?' : 'Automatic backups'}
      description={
        chosen
          ? `Your items go back to how they were on ${when(chosen.createdAt)}. Keys locks, and opens with the password or PIN it had then.${credential ? ' What you have now is backed up first.' : ''}`
          : 'Encrypted copies kept on this computer. Keys makes one a day when something changed, and keeps the last 7.'
      }
    >
      <form className="dialog-form" onSubmit={restore}>
        <div className="dialog-body stack">
          {chosen ? (
            asks && <CredentialField credential={credential} id="backup-current" label={`Your ${CREDENTIAL_NAMES[credential.type]}`} value={current} onChange={setCurrent} />
          ) : !list ? (
            !error && <Spinner />
          ) : list.length === 0 ? (
            <p className="field-hint">No backups yet.</p>
          ) : (
            <div className="group">
              {list.map((b) => (
                <div className="setting-row" key={b.name}>
                  <div>
                    <div className="setting-label">{when(b.createdAt)}</div>
                    <div className="setting-desc">
                      {timeAgo(b.createdAt)} · {formatSize(b.size)}
                    </div>
                  </div>
                  <Button size="sm" variant="outline" onClick={() => setChosen(b)}>
                    Restore
                  </Button>
                </div>
              ))}
            </div>
          )}
          {error && (
            <p className="form-error" role="alert">
              {error}
            </p>
          )}
        </div>
        <footer className="dialog-foot">
          {chosen ? (
            <>
              <Button
                variant="outline"
                icon={<ArrowLeft size={15} />}
                onClick={() => {
                  setChosen(null);
                  setCurrent('');
                  setError(null);
                }}
              >
                Back
              </Button>
              <Button type="submit" variant="primary" loading={busy} disabled={asks && !current}>
                Restore
              </Button>
            </>
          ) : (
            <>
              <Button variant="outline" onClick={onClose}>
                Close
              </Button>
              {credential && (
                <Button
                  variant="primary"
                  loading={busy}
                  icon={<HardDriveDownload size={15} />}
                  onClick={() =>
                    void run(async () => {
                      setList(await api.backUpNow());
                      toast('Backup saved');
                    })
                  }
                >
                  Back up now
                </Button>
              )}
            </>
          )}
        </footer>
      </form>
    </Dialog>
  );
}
