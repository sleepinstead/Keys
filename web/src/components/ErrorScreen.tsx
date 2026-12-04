import { Component, useState } from 'react';
import type { ReactNode } from 'react';
import { ChevronDown, Monitor, RefreshCw, Server, Terminal, TriangleAlert, Unplug } from 'lucide-react';
import { AppMark, Button } from './ui.tsx';

/** Full-page failure card, styled like the "can't open your database" screen. */
export function ErrorScreen({
  icon,
  title,
  message,
  detail,
  action,
  onAction,
}: {
  icon: ReactNode;
  title: string;
  message: string;
  detail?: string;
  action: string;
  onAction: () => void | Promise<void>;
}) {
  const [busy, setBusy] = useState(false);
  const run = async () => {
    setBusy(true);
    try {
      await onAction();
    } finally {
      setBusy(false);
    }
  };
  return (
    <main className="screen lock">
      <div className="lock-center">
        <section className="lock-card storage-missing" role="alertdialog" aria-labelledby="error-title" aria-describedby="error-message">
          <span className="storage-missing-icon" aria-hidden="true">
            {icon}
          </span>
          <h1 id="error-title" className="lock-title">
            {title}
          </h1>
          <p id="error-message" className="lock-lede">
            {message}
          </p>
          {detail && <code className="storage-missing-path">{detail}</code>}
          <div className="storage-missing-actions">
            <Button variant="primary" className="btn-block" loading={busy} onClick={() => void run()}>
              {action}
            </Button>
          </div>
        </section>
      </div>
    </main>
  );
}

export function ConnectionError({ detail, onRetry }: { detail: string; onRetry: () => Promise<boolean> }) {
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);

  const retry = async () => {
    setBusy(true);
    setFailed(false);
    try {
      setFailed(!(await onRetry()));
    } finally {
      setBusy(false);
    }
  };

  return (
    <main className="connection-page">
      <section className="connection-card" aria-labelledby="connection-title">
        <header className="connection-head">
          <div className="connection-brand">
            <AppMark size="sm" />
            <span className="wordmark">Keys</span>
          </div>
          <span className="connection-state" data-checking={busy || undefined}>
            {busy ? 'Checking connection' : 'Disconnected'}
          </span>
        </header>

        <div className="connection-body">
          <div className="connection-copy">
            <h1 id="connection-title">Can’t reach Keys</h1>
            <p>Make sure the Keys server is running on this computer, then try again.</p>
            <Button variant="primary" size="lg" className="connection-retry" icon={<RefreshCw size={16} />} loading={busy} onClick={() => void retry()}>
              {busy ? 'Connecting…' : 'Try again'}
            </Button>
            <span className="visually-hidden" role="status">{busy ? 'Checking the connection to Keys.' : failed ? 'The Keys server is still unreachable.' : ''}</span>
          </div>

          <div className="connection-diagram" aria-hidden="true">
            <div className="connection-node">
              <span className="connection-node-icon"><Monitor size={28} strokeWidth={1.6} /></span>
              <span>Browser</span>
            </div>
            <span className="connection-link"><Unplug size={16} strokeWidth={1.8} /></span>
            <div className="connection-node">
              <span className="connection-node-icon"><Server size={28} strokeWidth={1.6} /></span>
              <span>Keys server</span>
            </div>
          </div>
        </div>

        <details className="connection-details">
          <summary>
            <Terminal size={16} aria-hidden="true" />
            Connection details
            <ChevronDown size={16} className="connection-details-chevron" aria-hidden="true" />
          </summary>
          <code>{detail}</code>
        </details>
      </section>
    </main>
  );
}

/** Replaces a blank page if the interface itself crashes. */
export class ErrorBoundary extends Component<{ children: ReactNode }, { error: Error | null }> {
  state = { error: null as Error | null };

  static getDerivedStateFromError(error: Error) {
    return { error };
  }

  render() {
    if (!this.state.error) return this.props.children;
    return (
      <ErrorScreen
        icon={<TriangleAlert size={22} />}
        title="Something went wrong"
        message="Keys ran into a problem showing this page. Reloading usually fixes it."
        detail={this.state.error.message}
        action="Reload Keys"
        onAction={() => window.location.reload()}
      />
    );
  }
}
