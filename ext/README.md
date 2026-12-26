# Keys browser extension

Fills your logins, two-factor codes, cards and addresses on websites, saves and uses passkeys, and offers to save new logins, for Chrome, Edge, Brave and other Chromium browsers (Chrome 120+). It talks to Keys on this computer ([Keys for Mac](../mac) or the [`web`](../web) server) at 127.0.0.1:5174 and keeps no passwords itself.

- **In a page:** click a field and pick from the menu under it. Works in sign-in forms embedded from another site too.
- **Shortcut:** Ctrl+Shift+L (Cmd+Shift+L on a Mac) fills the site's login. Change it at `chrome://extensions/shortcuts`.
- **Right-click a field:** fill a login, fill a card or address, or use a new password.
- **Passkeys:** when a site asks for one, Keys offers its own first; "Use something else" hands over to the browser. Only in the page itself, not in embedded frames.
- **Cards and addresses** fill on https pages only.

Try it: open `chrome://extensions`, turn on **Developer mode**, **Load unpacked** and pick this folder. Every request is signed with the pairing key, which never leaves the extension, and Keys proves itself in each answer before the extension sends a password.
