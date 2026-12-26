/** The fields of cards and identities, in the order they're shown. Same list as mac/server/src/types.rs. */
export interface DetailField {
  key: string;
  label: string;
  /** Shown as dots until revealed, and cleared from the clipboard after copying. */
  secret?: boolean;
  mono?: boolean;
  placeholder?: string;
}

export const CARD_FIELDS: readonly DetailField[] = [
  { key: 'holder', label: 'Name on card' },
  { key: 'number', label: 'Card number', secret: true, mono: true },
  { key: 'expiry', label: 'Expires', mono: true, placeholder: 'MM/YY' },
  { key: 'cvv', label: 'Security code', secret: true, mono: true },
  { key: 'pin', label: 'PIN', secret: true, mono: true },
];

export const IDENTITY_FIELDS: readonly DetailField[] = [
  { key: 'firstName', label: 'First name' },
  { key: 'lastName', label: 'Last name' },
  { key: 'email', label: 'Email' },
  { key: 'phone', label: 'Phone' },
  { key: 'company', label: 'Company' },
  { key: 'address', label: 'Address' },
  { key: 'address2', label: 'Address line 2' },
  { key: 'city', label: 'City' },
  { key: 'state', label: 'State or region' },
  { key: 'postcode', label: 'Postcode' },
  { key: 'country', label: 'Country' },
  { key: 'birthday', label: 'Birthday', placeholder: 'YYYY-MM-DD' },
];

export const detailFields = (type: string): readonly DetailField[] => (type === 'card' ? CARD_FIELDS : type === 'identity' ? IDENTITY_FIELDS : []);

export function cardBrand(number: string): string {
  const n = number.replace(/\D/g, '');
  if (/^4/.test(n)) return 'Visa';
  if (/^(5[1-5]|2(22[1-9]|2[3-9]|[3-6]|7[01]|720))/.test(n)) return 'Mastercard';
  if (/^3[47]/.test(n)) return 'American Express';
  if (/^(6011|65|64[4-9])/.test(n)) return 'Discover';
  if (/^35/.test(n)) return 'JCB';
  if (/^3(0[0-5]|[689])/.test(n)) return 'Diners Club';
  return '';
}

/** What the list shows under the title: a card's last digits, a person's name or email. */
export function detailSubtitle(type: string, d: Record<string, string>): string {
  if (type === 'card') {
    const digits = (d.number ?? '').replace(/\D/g, '');
    return digits.length >= 4 ? `${cardBrand(digits)} •••• ${digits.slice(-4)}`.trim() : (d.holder ?? '');
  }
  if (type === 'identity') return [d.firstName, d.lastName].filter(Boolean).join(' ') || (d.email ?? '');
  return '';
}

/** "1/2028", "01 / 28" and "2028-01" all become MM/YY; anything else is left as typed. */
export function tidyExpiry(raw: string): string {
  const t = raw.trim();
  const a = /^(\d{1,2})\s*[/.\- ]\s*(\d{4}|\d{2})$/.exec(t) ?? /^(\d{2})(\d{4}|\d{2})$/.exec(t);
  const b = /^(\d{4})\s*[/.\-]\s*(\d{1,2})$/.exec(t);
  const [m, y] = a ? [a[1]!, a[2]!] : b ? [b[2]!, b[1]!] : ['', ''];
  return Number(m) >= 1 && Number(m) <= 12 ? `${m.padStart(2, '0')}/${y.slice(-2)}` : t;
}
