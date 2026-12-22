# Changelog

All notable changes to ShareMount. Every release is also listed with its notes on the
[releases page](https://github.com/SH1FT-W/sharemount/releases).

## 26.12.5 (2026-12-22)

### Fixed
- A full `smb://` address pasted into the *Share* field is split into server, share and user, like in the *Server*
  field.
- The copied `sudo rmdir` command is quoted safely, also for share names with quotes or `$`.
- The password hint in the share editor is no longer cut off.
- **The list of shares can no longer be overwritten unread.** If `shares.json` could not be read at launch (iCloud
  Drive had not delivered it yet, or it was damaged), the menu showed no shares, and adding one replaced the whole
  list on every Mac. ShareMount now says that the list cannot be read and refuses changes until it can. A change made
  on another Mac seconds earlier is taken over first instead of being overwritten.
- **Disconnect no longer cuts off open files.** If files on the share are open, it stays connected and the menu says so,
  with *Disconnect Anyway* for when you mean it. Before, the unmount was forced right away. If the server is gone,
  the share is still released without asking.
- Changing the user or *Connect as guest* of a connected share now reconnects it with the new login. Before, the old
  login stayed in use until the next reconnect.
- Clicking *Disconnect* twice could connect the share again.

## 26.12.4 (2026-12-20)

### Fixed
- **Auto-connect off no longer means "never".** A share with *Connect automatically* turned off did nothing when
  you clicked it in the menu, and *Connect Now* was greyed out, so it could only be mounted in the Finder. A click
  now connects it; ShareMount still never connects it by itself and does not reconnect it after a drop.

### Changed
- VoiceOver names the network name fields in the share editor, and *Connect automatically* explains what *off* means.

## 26.12.3 (2026-12-20)

### Added
- **Guest access.** *Connect as guest* in the share editor connects without a user name or password, for shares
  that allow guests. Guest shares mounted in the Finder are imported as guest shares, and an `smb://guest@…`
  address turns the option on.
- **Reorder with the keyboard.** Select a share in the Shares settings and press ⌥⌘↑ or ⌥⌘↓ (or use the new arrow
  buttons). VoiceOver offers *Move Up* and *Move Down* on every share.

### Changed
- **Quieter after a network change.** When a mount fails right after waking up or switching networks, ShareMount
  tries again after 10 seconds (up to twice) without marking it as a problem in the log, instead of waiting
  30 seconds or longer.

## 26.12.2 (2026-12-20)

### Added
- **Add Share… in the empty menu.** Right after the first launch the menu offers *Add Share…*, which opens the
  share editor directly instead of only pointing at Settings.

### Changed
- VoiceOver reads the connection status of every share in the Shares settings, not only when something is wrong.

### Fixed
- **"Invalid address" after a network drop.** When the network went away in the middle of a mount, macOS answered
  with a generic error that ShareMount showed as *Invalid address*, although the address was fine and the share
  connected on the next attempt. It now says *Connection failed*; *Invalid address* is kept for addresses that
  really cannot be used.
- Login errors that macOS reports with its own codes (password must be changed, account restricted, no shares for
  this user, unsupported login method or SMB version) are now described in words instead of a bare error number.

## 26.12.1 (2026-12-03)

### Fixed
- **Release notes in the update window.** Notes edited on github.com (saved with Windows line endings) showed
  raw list dashes and turned the whole text bold, and `##` headings appeared as raw text. Headings are now bold
  lines and lists show bullets, in the update window as well as in the update notification.

## 26.11.2 (2026-11-13)

### Fixed
- **Shares missing after a restart.** If the Mac started faster than iCloud Drive could deliver
  `shares.json` (for example after a crash), ShareMount began with no shares and never read the file
  again until it was relaunched. It now keeps trying every 10 seconds and picks the shares up as soon
  as the file is readable.

## 26.11.1 (2026-11-05)

### Added
- **Only on certain networks.** A share can be limited to a list of networks (for example "Home network").
  Elsewhere it is not connected automatically and shows *Away, paused* instead of an error; a click on the
  share still connects. Networks are recognised by the MAC address of their router, without Location
  Services, on Wi-Fi and Ethernet alike. *Add Current Network* captures the network you are on, *Known*
  reuses networks from other shares.
- **Wake on LAN.** Optional MAC address per server. If the server does not answer, ShareMount sends a magic
  packet, waits up to 60 seconds and then connects as usual. At most one packet every 5 minutes per server
  (a click on the share sends one right away). Needs a network rule: the packet only goes out while the Mac
  is on one of the share's networks; without networks set, the share editor shows a hint next to the MAC field.
- Self tests for the network rules, the neighbour table parser and the magic packet.

### Changed
- **Signed updates.** Releases are signed with Ed25519, and the update button installs a release only if its
  signature matches the key built into the app. This release is the first one signed; it still installs from
  older versions as usual.
- Release tags and titles are the bare version, without "v".

### Notes
- `shares.json` gains the optional fields `networks` and `wakeMAC`. Older versions ignore them, and drop them
  when they save the list, so update all Macs that share the list via iCloud Drive.
