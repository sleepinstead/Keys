# Keys

Keys is a password manager that runs on your own computer, in your browser. Your passwords are encrypted and kept in one file that you control. There's no account to create and no cloud service in the middle.

![Keys main screen](pictures/web.png)

## What it does

- **Keeps four kinds of items:** logins, secure notes, API keys and recovery codes. Sort them into categories and star your favorites.
- **Generates passwords**, passphrases and PINs.
- **Checks your passwords.** The security audit finds weak, old and breached passwords, and shows exactly which logins share the same one.
- **Breach checks are optional** and use Have I Been Pwned. Your passwords never leave your computer.
- **Unlocks your way:** a master password, a PIN, or no password or PIN. A password vault also supports an optional quick-unlock PIN.
- **Has a safety net.** Deleted items go to Recently deleted first, and each item remembers its last 20 passwords.
- **Imports and exports.** Bring everything over from 1Password, Bitwarden, LastPass or KeePass, or logins from Chrome, Firefox or Safari. Export an encrypted backup, JSON or CSV.
- **Feels quick.** Right-click any item for shortcuts, press `⌘K` to search, `N` for a new item and `⌘⇧L` to lock.
- **Light and dark themes**, or follow your system.

To have Keys running all the time and opening like an app (Mac or Windows), and to connect the browser extension, see [SETUP.md](SETUP.md).

## Versions

Each folder is a complete project of its own: `cd` into it and use its npm commands.

| Folder | What it is | Start here |
| --- | --- | --- |
| [web](web) | Keys in the browser, served by Node on your computer | `npm run setup`, `npm run build`, `npm start` |
| [ext](ext) | Browser extension for Chrome, Edge, Brave… | load the folder in `chrome://extensions` |

The extension has no vault of its own: it asks Keys, which runs on the same computer.

## Where your data lives

Everything is in one SQLite file. By default it's `Keys.sqlite` in your app data folder (`~/Library/Application Support/Keys` on macOS, `%APPDATA%\Keys` on Windows).

You can move it from **Settings → Database** to any folder, iCloud Drive, Google Drive or a USB drive. In a cloud folder, open it on one device at a time.

To back up, make an encrypted export, or copy the file while Keys is stopped.

## Browser extension

Keys has an extension for Chrome, Edge, Brave and other Chromium browsers. It fills your logins on websites and asks before saving a new or changed password. It keeps no copy of your passwords: it asks Keys, and only while Keys is unlocked.

![Autofill menu on a login page](pictures/extension.png)

1. Open `chrome://extensions` and turn on **Developer mode**.
2. Drag the [ext](ext) folder onto the page.
3. Click the Keys icon, choose **Connect to Keys**, and paste the code into **Settings → Browser extension**.

A login only fills on its own website, and only after you click it. The extension needs Chrome 120 or newer.

## Security in short

- A random vault key encrypts every item, including titles and usernames. A master password or PIN protects that key.
- The key lives only in memory while Keys is unlocked. Keys locks itself after 5 minutes idle by default.
- Wrong guesses lock you out for longer each time.
- Keys' built-in server only answers your own computer.

A few things to know:

- **A forgotten master password can't be recovered.** Keep an encrypted export somewhere safe.
- **A PIN is much weaker than a password.** Anyone with a copy of your file can try every PIN and open it within hours (4 digits) or days (6 digits). Keys warns you when you choose one.
- **With no password or PIN, anyone with access to Keys or a copy of your database can open it.** You can select this option during setup or change it in Settings. Encrypted backups still require a separate file password.
- **Changing the master password or PIN also changes the vault key,** so an old copy of the file and the old password can't open anything saved afterwards.
- **Keys can't protect you from malware** on your own computer.

## Privacy

Keys sends nothing about you or your vault to other networked systems. It only connects out for: breach checks (Have I Been Pwned, which only ever receives the first 5 characters of a password's SHA-1 hash), and fetching a website's icon (that website).

## License

[MIT](LICENSE)
