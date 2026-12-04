import { useEffect, useMemo, useState } from 'react';
import type { ReactNode } from 'react';
import { Autocomplete } from '@base-ui/react/autocomplete';
import { CornerDownLeft, Lock, Search, SlidersHorizontal, ShieldCheck, Sparkles } from 'lucide-react';
import type { EntrySummary, EntryType } from '../../shared/types.ts';
import { hostname, TYPE_LABELS } from '../util.ts';
import { useSettings } from '../context.tsx';
import { TYPE_ICONS } from './Sidebar.tsx';
import { Dialog, Kbd, Monogram } from './ui.tsx';

export interface PaletteActions {
  openItem: (id: string) => void;
  create: (type: EntryType) => void;
  generator: () => void;
  audit: () => void;
  settings: () => void;
  lock: () => void;
}

interface Result {
  id: string;
  group: 'Items' | 'Actions';
  label: string;
  sub?: string;
  icon: ReactNode;
  run: () => void;
}

function score(hay: string, q: string): number {
  const h = hay.toLowerCase();
  if (h.startsWith(q)) return 3;
  if (h.split(/[\s.@_-]/).some((w) => w.startsWith(q))) return 2;
  return h.includes(q) ? 1 : 0;
}

export function CommandPalette({
  open,
  onClose,
  entries,
  actions,
}: {
  open: boolean;
  onClose: () => void;
  entries: EntrySummary[];
  actions: PaletteActions;
}) {
  const [query, setQuery] = useState('');
  const { settings: { hideIcons } } = useSettings();

  useEffect(() => {
    if (open) setQuery('');
  }, [open]);

  const results = useMemo<Result[]>(() => {
    if (!open) return []; // nothing to show: don't work through every item while closed
    const q = query.trim().toLowerCase();
    const commands: Result[] = [
      ...(Object.keys(TYPE_LABELS) as EntryType[]).map((t) => ({
        id: `new-${t}`,
        group: 'Actions' as const,
        label: `New ${TYPE_LABELS[t].inline}`,
        icon: TYPE_ICONS[t],
        run: () => actions.create(t),
      })),
      { id: 'gen', group: 'Actions', label: 'Generate a password', icon: <Sparkles size={16} />, run: actions.generator },
      { id: 'audit', group: 'Actions', label: 'Run security audit', icon: <ShieldCheck size={16} />, run: actions.audit },
      { id: 'settings', group: 'Actions', label: 'Open settings', icon: <SlidersHorizontal size={16} />, run: actions.settings },
      { id: 'lock', group: 'Actions', label: 'Lock now', icon: <Lock size={16} />, run: actions.lock },
    ];
    const items: Result[] = entries
      .map((e) => ({ e, s: q ? Math.max(score(e.title, q) * 2, score(e.username, q), score(hostname(e.url), q)) : 1 }))
      .filter((x) => x.s > 0)
      .sort((a, b) => b.s - a.s || (q ? a.e.title.length - b.e.title.length : 0) || b.e.updatedAt - a.e.updatedAt)
      .slice(0, q ? 8 : 5)
      .map(({ e }) => ({
        id: e.id,
        group: 'Items' as const,
        label: e.title,
        sub: e.username || hostname(e.url) || TYPE_LABELS[e.type].one,
        icon: hideIcons[e.type] ? null : <Monogram title={e.title} type={e.type} size="sm" icon={e.icon} />,
        run: () => actions.openItem(e.id),
      }));
    const cmds = q ? commands.filter((c) => score(c.label, q) > 0) : commands;
    return [...items, ...cmds];
  }, [open, query, entries, actions, hideIcons]);

  return (
    <Dialog open={open} onClose={onClose} title="Search and commands" placement="palette" className="palette" bare>
      <Autocomplete.Root<Result>
        inline
        open
        items={results}
        filter={null}
        value={query}
        onValueChange={setQuery}
        itemToStringValue={(result) => result.label}
        autoHighlight="always"
        keepHighlight
      >
        <div className="palette-search">
          <Search size={17} aria-hidden="true" />
          <Autocomplete.Input
            data-autofocus
            className="palette-input"
            aria-label="Search items and commands"
            placeholder="Search items or type a command"
            spellCheck={false}
            autoComplete="off"
          />
          <button type="button" className="palette-close" onClick={onClose} aria-label="Close search">
            <Kbd>Esc</Kbd>
          </button>
        </div>
        <Autocomplete.Empty className="palette-empty">No items or commands match “{query}”.</Autocomplete.Empty>
        <Autocomplete.List className="palette-list">
          {(['Items', 'Actions'] as const).map((group) => {
            const rows = results.filter((result) => result.group === group);
            return rows.length > 0 && (
              <Autocomplete.Group key={group}>
                <Autocomplete.GroupLabel className="palette-group">{group === 'Items' && !query ? 'Recent' : group}</Autocomplete.GroupLabel>
                {rows.map((result) => (
                  <Autocomplete.Item
                    key={result.id}
                    value={result}
                    className="palette-row"
                    onClick={() => {
                      onClose();
                      result.run();
                    }}
                  >
                    {result.icon && <span className="palette-icon" aria-hidden="true">{result.icon}</span>}
                    <span className="palette-text">
                      <span className="palette-label">{result.label}</span>
                      {result.sub && <span className="palette-sub">{result.sub}</span>}
                    </span>
                    <CornerDownLeft size={15} className="palette-enter" aria-hidden="true" />
                  </Autocomplete.Item>
                ))}
              </Autocomplete.Group>
            );
          })}
        </Autocomplete.List>
        <div className="palette-foot">
          <span>
            <Kbd>↑</Kbd>
            <Kbd>↓</Kbd> to move
          </span>
          <span>
            <Kbd>↵</Kbd> to open
          </span>
        </div>
      </Autocomplete.Root>
    </Dialog>
  );
}
