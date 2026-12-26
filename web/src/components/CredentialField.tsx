import type { Credential } from '../../shared/types.ts';
import { Field, Input, OtpInput } from './ui.tsx';

/** The current credential, in whatever form the vault uses: text or OTP boxes. */
export function CredentialField({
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
      <Input id={id} type="password" className="input" autoComplete="current-password" value={value} onChange={(e) => onChange(e.target.value)} />
    </Field>
  );
}
