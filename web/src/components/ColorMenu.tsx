import { useRef, useState } from 'react';
import type { CSSProperties, ReactElement } from 'react';
import { Popover } from '@base-ui/react/popover';
import { Radio } from '@base-ui/react/radio';
import { RadioGroup } from '@base-ui/react/radio-group';
import { CATEGORY_COLORS } from '../../shared/types.ts';
import type { CategoryColor } from '../../shared/types.ts';

const COLORS = Object.keys(CATEGORY_COLORS) as CategoryColor[];
const name = (c: CategoryColor) => c[0]!.toUpperCase() + c.slice(1);

export function ColorMenu({ value, onChange, label, trigger }: {
  value: CategoryColor | null;
  onChange: (color: CategoryColor | null) => void;
  label: string;
  trigger: ReactElement;
}) {
  const [open, setOpen] = useState(false);
  const panel = useRef<HTMLDivElement>(null);

  return (
    <Popover.Root open={open} onOpenChange={setOpen}>
      <span className="color-menu-anchor">
        <Popover.Trigger render={trigger} />
      </span>
      <Popover.Portal>
        <Popover.Positioner className="color-menu-positioner" align="start" sideOffset={6} collisionPadding={8}>
          <Popover.Popup
            ref={panel}
            className="color-menu"
            aria-label={label}
            initialFocus={() => panel.current?.querySelector<HTMLElement>('[role="radio"][tabindex="0"]')}
          >
            <div className="color-menu-head">
              <span>Folder colour</span>
              <Popover.Close render={<button type="button" className="text-btn" />} onClick={() => onChange(null)} aria-pressed={value === null}>
                None
              </Popover.Close>
            </div>
            <RadioGroup<CategoryColor | null> className="color-menu-grid" aria-label={label} value={value} onValueChange={onChange}>
              {COLORS.map((c) => (
                <Radio.Root
                  key={c}
                  render={<button type="button" />}
                  nativeButton
                  value={c}
                  aria-label={name(c)}
                  title={name(c)}
                  className="color-menu-swatch"
                  style={{ '--swatch': CATEGORY_COLORS[c] } as CSSProperties}
                  onClick={() => setOpen(false)}
                />
              ))}
            </RadioGroup>
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}
