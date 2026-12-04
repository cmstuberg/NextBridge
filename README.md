# NextBridge

Your [Nextcloud](https://nextcloud.com) files on a PowerPC Mac running Mac OS X 10.4 or
10.5 (G3, G4 and G5): browse them, sync Mac folders, share links, mount Nextcloud as a
disk, and pass the clipboard between Macs.

NextBridge lives in the menu bar (a plain cloud, no Dock icon). It never needs a web
browser on the Mac: you sign in once with your phone, and everything else is native.

- **Browse Nextcloud…:** a Finder-like window onto all of Nextcloud. Open, download,
  upload (drag files in), make folders, rename, delete, and make share links (the link
  goes on your clipboard). Photo
  folders show Nextcloud's previews of each photo; select one and press the space bar for
  a larger view. Deleted Files lists what's in Nextcloud's trash, with Restore.
- **Synced folders:** keep a Mac folder (Documents, say) and a Nextcloud folder the same,
  in place: no special folder to move things into. Each folder is either *Two-way* or
  *Send to Nextcloud only* (files you delete on the Mac stay in Nextcloud). Syncing runs
  in the background, even when the menu-bar app isn't open; big deletes ask first.
- **Quick uploads:** drop files on the menu-bar cloud (or use Upload Files…) and they go
  up to a folder you choose; the menu lists them under Recent Uploads.
- **Nextcloud disk:** mount all of Nextcloud as a disk in the Finder, readable and
  writable, for apps that want to work on files in place (Lightroom 2 works with it).
  Files you open are kept on the Mac up to a size you set. The Mac's own `._` and
  `.DS_Store` files stay on the Mac.
- **Nextcloud in the Finder** (off until you turn it on): all of Nextcloud as a Finder
  folder of placeholders that take no space. Double-click one to download and open it.
  Right-click for Download Now, Free Up Space, Share Link… and Show in NextBridge.
- **Clipboard:** menu › Clipboard › Send Clipboard puts what you've copied (text, styled
  text or a picture) in a "NextBridge Clipboard" folder as a plain file your phone can
  open. On another Mac the same submenu lists the newest items; choose one to put it on
  that Mac's clipboard. Nothing watches your clipboard or checks the server: only what
  you send goes up, and the list is fetched only when you open the menu. Items a password
  manager marks as private are refused.
- **At home:** if your Nextcloud is on your home network (Nextcloud AIO, say), NextBridge
  can talk to it directly there, which is much faster than going out to the internet and
  back. It checks it's really your server first, and goes back to the internet when
  you're away. This direct connection is plain HTTP, so only use it on a network you trust.
- **Notifications** through Growl if you have it (each kind can be turned off), or in the
  menu if you don't.
- **Updates** through Sparkle (menu › Check for Updates…).

## Download

Get the latest `NextBridge-<version>.zip` from
**[Releases](https://github.com/cmstuberg/NextBridge/releases/latest)**, unzip it and drag
NextBridge to Applications. After that it updates itself (menu › Check for Updates…).

## Setting up

1. Drag NextBridge to Applications and open it. Preferences opens on the first run.
2. Type your Nextcloud's address (for example `https://cloud.example.com`). NextBridge
   shows a QR code and a link: scan it with your phone (or open the link on any
   computer), sign in to Nextcloud there, and grant access. NextBridge gets its own app
   password, kept in your Keychain; Sign Out revokes it.
3. The first time the background sync uses the Keychain, the Mac asks whether
   `nextbridge` may: click **Always Allow**. (NextBridge isn't code-signed, so the Mac asks
   again after each update.)
4. Add folders to sync in Preferences › Folders, or just use Browse Nextcloud….

For the home-network connection: Preferences › Account › At home, type the address and
port of your Nextcloud on your home network (with Nextcloud AIO, the machine's address
and port 11000, e.g. `192.168.7.10:11000`), and click Use.

## On Mac OS X 10.4

Everything works on Tiger. One difference: the background sync finds changes by
scanning your folders (on 10.5 the system tells it what changed), so on a slow Mac
changes can take a little longer to go up.

## What it keeps where

- `~/Library/Application Support/NextBridge`: settings, the sync state of each folder,
  and the engine (`nextbridge`) that does all the talking to Nextcloud.
- `~/Library/LaunchAgents/io.github.cmstuberg.NextBridge.agent.plist`: the background
  sync, installed when you add a synced folder or turn on the Finder view.
- `~/Library/Caches/NextBridge`: photo previews (trimmed at 200 MB), the disk's copies of
  files, and clipboard working files.
- Your Keychain: the app password.

## Building

On a PowerPC Mac with Xcode 3.1 (gcc-4.0 and the 10.4u SDK): build the TLS stack
(`tls/build.sh`), then `make -C expat`, `make -C dav`, `make -C growl`, `make -C sparkle` and
`make -C nextbridge` (nextbridge/build/NextBridge.app). In `nextbridge/`:

    make test                 # every test below (live, against a Nextcloud test account)
    make enginetest           # the engine: sign-in, listing, share links, previews
    make synctest             # the sync, situation by situation
    make agenttest            # the background sync and synced folders
    make drivetest            # the Nextcloud disk, including a real mount
    make uitest               # the app itself, driven in the GUI session

The live tests take an account file (`CONF=...`, see `test/`) and refuse any Nextcloud
user but one named `claude`, so point them at a test account.

## Licence

NextBridge is MIT licensed. Copyright (c) 2026 Chris Stuberg. It includes Growl.framework
(BSD-3-Clause, The Growl Project), Sparkle (MIT), OpenSSL (Apache 2.0), curl (curl
licence), zlib (zlib licence), Expat (MIT) and Project Nayuki's QR Code generator (MIT).
Their licences are in `NextBridge.app/Contents/Resources/Licenses`. NextBridge isn't
affiliated with Nextcloud GmbH.
