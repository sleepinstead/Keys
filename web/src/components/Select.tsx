import { Select as BaseSelect } from '@base-ui/react/select';
import { Check, ChevronDown } from 'lucide-react';

export interface SelectOption<T extends string | number> {
  value: T;
  label: string;
}

export function Select<T extends string | number>({
  id,
  value,
  options,
  onChange,
  label,
  className = '',
}: {
  id?: string;
  value: T;
  options: SelectOption<T>[];
  onChange: (value: T) => void;
  /** Accessible name when there's no visible label associated with id. */
  label?: string;
  className?: string;
}) {
  const selected = options.find((option) => option.value === value) ?? options[0];

  return (
    <BaseSelect.Root<T>
      value={selected?.value ?? null}
      items={options}
      onValueChange={(next) => { if (next !== null) onChange(next); }}
      modal={false}
    >
      <BaseSelect.Trigger id={id} className={`select select-trigger ${className}`.trim()} aria-label={label}>
        <BaseSelect.Value className="select-value" />
        <BaseSelect.Icon render={<ChevronDown size={14} className="select-chevron" />} />
      </BaseSelect.Trigger>
      <BaseSelect.Portal>
        <BaseSelect.Positioner className="select-positioner" align="start" sideOffset={6} collisionPadding={8} alignItemWithTrigger={false}>
          <BaseSelect.Popup className="select-menu">
            <BaseSelect.List className="select-list">
              {options.map((option) => (
                <BaseSelect.Item key={option.value} value={option.value} label={option.label} className="select-option">
                  <span className="select-check" aria-hidden="true">
                    <BaseSelect.ItemIndicator><Check size={14} strokeWidth={2.4} /></BaseSelect.ItemIndicator>
                  </span>
                  <BaseSelect.ItemText>{option.label}</BaseSelect.ItemText>
                </BaseSelect.Item>
              ))}
            </BaseSelect.List>
          </BaseSelect.Popup>
        </BaseSelect.Positioner>
      </BaseSelect.Portal>
    </BaseSelect.Root>
  );
}
