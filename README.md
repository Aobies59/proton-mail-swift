# Proton Mail Swift

An unofficial, native macOS client for Proton Mail, written in SwiftUI. It works with **free** Proton accounts.

## How it works without a paid plan

Proton's official Bridge (IMAP/SMTP) only works on paid plans, but Proton's REST API, which the web client uses, is open to every account. This app talks to that API directly, like other third-party clients do:

- **[hydroxide](https://github.com/emersion/hydroxide)** and **[proton-cli](https://github.com/roman-16/proton-cli)** both log in with SRP and send the generic app version `x-pm-appversion: Other`. Proton accepts that header from third-party clients. This app does the same, with an honest User-Agent. It never pretends to be an official Proton app.
- All end-to-end crypto runs locally with Proton's own open-source libraries: **go-srp** (login proofs and key passphrase) and **gopenpgp** (OpenPGP). They are compiled into a small C static library (`crypto/`). That is the same approach Proton's own iOS app uses. Everything else (API client, models, UI) is Swift.

## Features

**Account**
- SRP login (your password never leaves the Mac)
- TOTP two-factor authentication
- Two-password (mailbox password) accounts
- Human verification (CAPTCHA or email code) through Proton's own verification page
- Session and key passphrase stored in the Keychain
- Automatic token refresh
- Sign out

**Mailbox**
- Inbox, Drafts, Scheduled, Sent, Starred, Archive, Spam, Trash, All mail and Snoozed
- Custom folders (nested) and coloured labels, with unread counts
- Create, edit and delete folders and labels
- Conversation view or single-message view
- Pagination by infinite scroll
- Search over subject, sender and recipients
- Filters: unread only, has attachments, sort order
- Multi-select with bulk actions
- Drag messages onto folders or labels
- Live updates through Proton's event stream
- New-mail notifications and a Dock badge. Closing the window keeps the app running in the menu bar (unread count, newest mail, quick actions), so notifications keep coming; clicking one opens that mail. Optional open at login, starting in the menu bar.

**Reading**
- Decryption of Proton-internal, external and PGP/MIME messages
- HTML rendered with JavaScript disabled
- Remote images and trackers blocked by default, with a "Load" button and a global setting
- Inline (`cid:`) images
- Confirmation before opening any link
- Attachments: open or download (decrypted locally)
- Encryption indicator, phishing warning, full headers, view source, print

**Actions**
- Read/unread, star, archive, trash, spam, move to folder, add or remove labels
- Permanent delete; empty trash or spam

**Writing**
- Rich-text editor: bold, italic, underline, strikethrough, lists, indent, alignment, size, links, quotes
- Reply, Reply all and Forward. Forward re-attaches the original files.
- Choose the sender address; per-address signature
- Cc/Bcc and contact autocomplete
- Attachments by button or drag-and-drop
- Drafts: manual save, auto-save on close, editing existing drafts
- Scheduled send
- Proton recipients get end-to-end encrypted mail; everyone else gets it over TLS, as from the web client

**Other**
- Contacts window
- Settings: conversation mode, remote content, mark-as-read, notifications, poll interval; address display names and signatures
- `mailto:` handler
- Keyboard shortcuts: ⌘N new message, ⌘R check for new mail, ⌥⌘R reply, ⇧⌘R reply all, ⇧⌘F, ⇧⌘U, ⇧⌘L, ⌃⌘A, ⌘⌫, ⌘1…9, plus single keys in the main window: Esc closes the open mail, J / K next / previous mail, D archive (and open the next), S read / unread

## Status

Tested with a real free account: login (including human verification), reading mail, the offline cache, keyboard controls, menu bar mode and notifications. Sending and attachment upload have not been tested with a real account yet.

## Not implemented (yet)

- Password-protected messages to external recipients, and message expiration
- PGP encryption to external recipients' own keys (they get the message in clear, over TLS)
- Security-key (FIDO2) two-factor auth. You need an authenticator app (TOTP).
- Full-text search of message bodies. The web client builds a local encrypted index for that.
- Creating or editing contacts, filters, auto-reply, snooze, undo send
- Proton Calendar and Drive

## Build

Requirements: macOS 14+, Xcode command-line tools (Swift 5.9+), Go 1.21+.

```bash
./build.sh
```

```bash
open "build/Proton Mail Swift.app"
```

`build.sh` builds the Go crypto core, then the Swift app, then a `.app` bundle. It signs the bundle with your Apple Development certificate if one is found, otherwise ad-hoc. Signing with a certificate keeps Keychain access across rebuilds.

The app is installed to `/Applications/Proton Mail Swift.app`. If it is running, `build.sh` quits it first and starts the new copy afterwards. To build without installing, run `INSTALL_DIR= ./build.sh` (the bundle is then only in `build/`); to install elsewhere, set `INSTALL_DIR` to that folder.

The app icon is Apple Mail's own icon. `build.sh` copies it from this Mac's Mail app at build time, so Apple's artwork is never stored in this repo or published with it.

Crypto tests, including a live check that SRP accepts Proton's signed modulus:

```bash
cd crypto && LIVE=1 go test -v .
```

## Disclaimer

This is not an official Proton product. It uses the same public API as Proton's web client, and Proton may change that API at any time.

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md). You can use, change and share this project for any noncommercial purpose. Commercial use is not allowed.
