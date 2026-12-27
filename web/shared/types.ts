// Types shared between the Node backend and the React client.
import { DEFAULT_GENERATOR_OPTIONS } from './generator.ts';
import type { GeneratorOptions } from './generator.ts';

export type EntryType = 'login' | 'note' | 'apiKey' | 'recovery' | 'card' | 'identity';

/**
 * The types every version knows. The others are saved as a note with a `kind` (vault.ts, sealEntry):
 * apps up to 0.0.2 can't show a list with a type they don't know in it.
 */
export const FIRST_TYPES: readonly EntryType[] = ['login', 'note', 'apiKey', 'recovery'];
export const ENTRY_TYPES: readonly EntryType[] = ['login', 'note', 'apiKey', 'recovery', 'card', 'identity'];

/** A file kept with an item. Its contents are a separate encrypted row. */
export interface Attachment {
  id: string;
  name: string;
  size: number;
  createdAt: number;
}

export const MAX_FILE_BYTES = 10 * 1024 * 1024;
export const MAX_FILES = 10;
export const MAX_WEBSITES = 20;

/** A passkey as the app sees it. The private key never leaves the server except in a backup. */
interface PasskeyInfo {
  credentialId: string;
  rpId: string;
  userName: string;
  userDisplayName: string;
  createdAt: number;
}

export interface Passkey extends PasskeyInfo {
  /** base64url */
  userHandle: string;
  /** PKCS#8, base64. */
  privateKey: string;
}

export interface CustomField {
  id: string;
  label: string;
  value: string;
  hidden: boolean;
}

interface PasswordHistoryItem {
  password: string;
  changedAt: number;
}

interface BreachResult {
  count: number;
  checkedAt: number;
}

/** Everything inside an entry. Stored only as AES-256-GCM ciphertext. */
export interface EntryData {
  type: EntryType;
  title: string;
  /** Login username, API key ID, or the account a set of recovery codes belongs to. */
  username: string;
  /** Login password or API secret. */
  password: string;
  url: string;
  notes: string;
  /** Recovery codes, one per line. */
  codes: string;
  categoryId: string | null;
  favorite: boolean;
  /**
   * Picture for the item: a small PNG data URL; '' means none yet (a login's
   * website icon may be fetched); 'none' means the user chose the letter.
   */
  icon: string;
  customFields: CustomField[];
  /** Two-factor key: an otpauth:// link or the bare base32 secret (see totp.ts). */
  totp: string;
  /** Other websites this login also works on; `url` is the main one. */
  urls: string[];
  /** A card's or identity's fields (see details.ts). */
  details: Record<string, string>;
  /** Managed by their own requests, never by saving the item. */
  attachments: Attachment[];
  passkeys: PasskeyInfo[];
  passwordUpdatedAt: number;
  history: PasswordHistoryItem[];
  breach: BreachResult | null;
  /**
   * The audit's strength rating, remembered so it isn't recomputed on every audit (it's slow).
   * `key` fingerprints the password and the hints it was rated with; a mismatch means re-rate.
   */
  strength?: { key: string; score: number; crackTime: string };
}

export interface Entry extends EntryData {
  id: string;
  createdAt: number;
  updatedAt: number;
  revision: number;
}

/** Fields the client may send when creating or updating an entry. */
export type EntryInput = Pick<
  EntryData,
  'type' | 'title' | 'username' | 'password' | 'url' | 'notes' | 'codes' | 'categoryId' | 'favorite' | 'icon' | 'customFields' | 'totp' | 'urls' | 'details'
>;

/** List view of an entry: no secrets. */
export interface EntrySummary {
  id: string;
  type: EntryType;
  title: string;
  username: string;
  url: string;
  categoryId: string | null;
  favorite: boolean;
  icon: string;
  hasPassword: boolean;
  hasTotp: boolean;
  createdAt: number;
  updatedAt: number;
}

export interface TrashedEntry extends EntrySummary {
  deletedAt: number;
}

/** A browser whose Keys extension is allowed to fill passwords. */
export interface BrowserPairing {
  id: string;
  name: string;
  createdAt: number;
  lastUsedAt: number | null;
}

export interface Category {
  id: string;
  name: string;
  /** One of CATEGORY_COLORS, or null for the plain grey folder. */
  color: CategoryColor | null;
  createdAt: number;
}

/** Folder colours a category can have. */
export const CATEGORY_COLORS = {
  gray: '#737373',
  red: '#dc2626',
  orange: '#ea580c',
  amber: '#d97706',
  yellow: '#ca8a04',
  lime: '#65a30d',
  green: '#16a34a',
  teal: '#0d9488',
  cyan: '#0891b2',
  blue: '#2563eb',
  indigo: '#4f46e5',
  violet: '#7c3aed',
  pink: '#db2777',
  rose: '#e11d48',
} as const;
export type CategoryColor = keyof typeof CATEGORY_COLORS;

export interface Settings {
  /** Idle minutes before the vault locks itself. */
  autoLockMinutes: number;
  /** Seconds before copied secrets are wiped from the clipboard. 0 disables. */
  clipboardClearSeconds: number;
  /** Passwords older than this are flagged as outdated. */
  outdatedDays: number;
  /** Opt-in: allow k-anonymity lookups against Have I Been Pwned. */
  breachCheckEnabled: boolean;
  /** Lock as soon as the Keys tab is hidden for this many seconds. 0 disables. */
  lockOnHiddenSeconds: number;
  /** Mac app: lock when the Mac sleeps or its screen locks. */
  lockOnSleep: boolean;
  /** Last-used password generator options. */
  generator: GeneratorOptions;
  /** Colour theme. Not secret, so it's also shown on the lock screen. */
  appearance: Appearance;
  /**
   * Item kinds shown as plain text rows, without an icon. Hiding login icons
   * also stops website icons being fetched.
   */
  hideIcons: Record<EntryType, boolean>;
  /** Whether categories are enabled in the vault. */
  categoriesEnabled: boolean;
  /** The sidebar is folded down to a rail of icons. */
}

export type Appearance = 'system' | 'light' | 'dark';
export type SettingsPatch = Partial<Omit<Settings, 'hideIcons'>> & { hideIcons?: Partial<Settings['hideIcons']> };

export const DEFAULT_SETTINGS: Settings = {
  autoLockMinutes: 5,
  clipboardClearSeconds: 30,
  outdatedDays: 365,
  breachCheckEnabled: false,
  lockOnHiddenSeconds: 0,
  lockOnSleep: true,
  generator: DEFAULT_GENERATOR_OPTIONS,
  appearance: 'system',
  hideIcons: { login: false, note: true, apiKey: true, recovery: true, card: true, identity: true },
  categoriesEnabled: true,
};

/** Where the SQLite database lives. Not secret: the lock screen shows it. */
export interface StorageInfo {
  path: string;
  /** True for the built-in location inside the app folder. */
  isDefault: boolean;
  /** False when the file can't be opened (missing, not yet synced, no permission). */
  available: boolean;
  error: string | null;
  size: number | null;
  /** The server can open a native file dialog (macOS and Windows). */
  canBrowse: boolean;
}

/** A copy of the database Keys made by itself, on this computer. */
export interface AutoBackup {
  name: string;
  createdAt: number;
  size: number;
}

/** Another computer with the same database file open (through a synced folder). */
export interface OtherDevice {
  name: string;
  platform: string;
  lastSeenAt: number;
}

/** A copy of the database the sync app made when two computers saved at once. */
export interface SyncConflict {
  path: string;
  name: string;
  modifiedAt: number;
  /** Items in it that are new or newer than here. */
  changes: number;
}

/** What the app polls for: whether the data changed elsewhere, who else has it open, and conflicts. */
export interface SyncStatus {
  revision: string;
  devices: OtherDevice[];
  conflicts: SyncConflict[];
}

export interface VaultStatus {
  storage: StorageInfo;
  initialized: boolean;
  unlocked: boolean;
  /** Epoch ms until which unlock attempts are refused. */
  lockoutUntil: number | null;
  /** Epoch ms at which the session auto-locks if idle. */
  expiresAt: number | null;
  settings: Settings | null;
  appearance: Appearance;
  /** PIN quick unlock, when set up. */
  pin: PinStatus | null;
  credential: Credential;
  /** This computer opens the vault without asking for the PIN or password. */
  autoUnlock: boolean;
  /** A recovery key from an emergency kit opens this vault. */
  recoveryKit: boolean;
}

/** How the vault opens: with a master password, a PIN, or no credential. */
export type Credential = { type: 'password' } | { type: 'pin'; length: 4 | 6 } | { type: 'none' };
export type CredentialType = Credential['type'];
export const MASTER_PIN_LENGTHS = [4, 6] as const;

/** PINs have little entropy, so they get the heavy KDF and stricter export rules. */
export const isShortCredential = (c: Credential) => c.type === 'pin';

export interface PinStatus {
  length: number;
  /** False after a server restart or too many wrong PINs, until the master password is used. */
  available: boolean;
  attemptsLeft: number;
}

export interface StrengthResult {
  score: 0 | 1 | 2 | 3 | 4;
  guessesLog10: number;
  crackTime: string;
  warning: string | null;
  suggestions: string[];
}

export type AuditIssue = 'weak' | 'reused' | 'outdated' | 'breached';

export interface AuditItem {
  id: string;
  title: string;
  icon: string;
  username: string;
  url: string;
  score: number;
  crackTime: string;
  ageDays: number;
  reuseCount: number;
  breachCount: number | null;
  breachCheckedAt: number | null;
  issues: AuditIssue[];
}

export interface AuditReport {
  generatedAt: number;
  health: number;
  totals: {
    logins: number;
    weak: number;
    reused: number;
    outdated: number;
    breached: number;
    unchecked: number;
    /** Extra copies that could be removed, not counting the one kept in each group. */
    duplicates: number;
  };
  items: AuditItem[];
  reusedGroups: string[][];
  /** Logins with the same site, username and password: usually the same account imported twice. */
  duplicateGroups: DuplicateGroup[];
  breachCheckEnabled: boolean;
}

export interface DuplicateGroup {
  username: string;
  site: string;
  /** Newest first; the first is the suggested one to keep. */
  items: { id: string; title: string; updatedAt: number; /** Has details or password history the newest copy doesn't. */ extra: boolean }[];
}

export type ExportFormat = 'encrypted' | 'json' | 'csv';

export interface ExportResult {
  filename: string;
  mime: string;
  content: string;
}

export interface ImportResult {
  imported: number;
  skipped: number;
  categoriesCreated: number;
  source: string;
  unsupported?: number;
  /** Names of the items left out because something in them is too long or not valid. */
  rejected?: string[];
}

export interface ApiError {
  error: string;
  code?: string;
}
