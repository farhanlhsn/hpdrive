# hpdrive

Show an Android phone in the macOS Finder over USB as an ordinary drive. You can drag and drop, copy, move, rename and delete files on it.

It talks **MTP** (the "File transfer" USB mode) directly, so it does **not** need USB debugging or adb. That matters on phones where banking apps refuse to run while developer options are on.

- No dependencies: no libusb, no macFUSE, no kernel extension, no admin rights
- Small binary, about 13 MB memory, 0% CPU while no phone is plugged in
- The phone appears in Finder about a second after you allow access, and disappears when unplugged
- About 35 MB/s both ways on USB 2 (Galaxy A53), and memory stays flat during multi-gigabyte copies
- A menu bar icon shows the phone's state, with Open in Finder, Eject, Check for Updates and the log
- Notifications tell you when to tap **Allow** on the phone and when it is ready
- Photos taken or files deleted on the phone show up in Finder within a second (MTP events)

## How it works

```
Android phone ──USB (MTP)──▶ hpdrive ──WebDAV on 127.0.0.1──▶ macOS webdavfs ──▶ Finder
```

1. **MTP client** (`Sources/MTP.swift`). It implements MTP/PTP from scratch on Apple's `IOUSBHost` framework, using bulk transfers on the phone's MTP interface. It lists folders with `GetObjectPropList`, reads with Android's `GetPartialObject64`, and writes large files in pieces with Android's edit extension. Because of the piecewise reads and writes, one big transfer doesn't block browsing.
2. **Path layer** (`Sources/PhoneFS.swift`). It maps paths to MTP handles and keeps a short-lived cache of folder listings. macOS metadata files (`._*`, `.DS_Store`) stay in memory and are never written to the phone.
3. **WebDAV server** (`Sources/DAV.swift`). A small server that listens only on loopback. It refuses requests that carry an `Origin` header or a foreign `Host` header, which blocks access from web pages and DNS rebinding.
4. **Menu bar and notifications** (`Sources/StatusUI.swift`).
5. **Daemon** (`Sources/main.swift`). It waits for IOKit notifications about a USB interface named `MTP`. iPhones and cameras use PTP, so it leaves them alone. When a phone arrives, it opens a session and waits until access is allowed on the phone. It then mounts the volume with `mount_webdav` and force-unmounts it when the phone is unplugged.

## Download and install

1. Download `hpdrive-x.y.z.dmg` from the [latest release](https://github.com/farhanlhsn/hpdrive/releases/latest).
2. Open the disk image and drag **hpdrive** into **Applications**.
3. Open hpdrive from Applications. It installs its background service, then confirms with a message.
4. Plug in the phone, unlock it, choose **File transfer**, and tap **Allow** when asked about access to phone data. The phone shows up in Finder's sidebar under *Locations*.

The app is not notarized by Apple. The first time you open it, macOS may say it cannot verify the developer. Open **System Settings → Privacy & Security**, scroll down, click **Open Anyway**, then open hpdrive again.

To uninstall, open hpdrive again and click **Uninstall**, then move it to the Trash.

Requirements: macOS 13 or later, on Apple Silicon or Intel, and an Android phone in **File transfer** USB mode.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/farhanlhsn/hpdrive.git
cd hpdrive
make install
```

This builds the binary, installs it to `~/.local/share/hpdrive/`, links `~/.local/bin/hpdrive`, and adds a LaunchAgent (`local.hpdrive`) that starts it at login. The app and `make install` use the same LaunchAgent, so installing one replaces the other.

`make dmg VERSION=1.2.3` builds the universal app and disk image into `.build/release/`.

## Commands

With the app, the command-line tool is `/Applications/hpdrive.app/Contents/MacOS/hpdrive`.

| Command | What it does |
| --- | --- |
| `hpdrive status` | Shows whether a phone is connected and where it is mounted |
| `hpdrive mount` | Mounts the connected phone again, for example after you ejected it in Finder |
| `make run` | Runs in the foreground with request logging (stop the LaunchAgent first) |
| `hpdrive install` / `hpdrive uninstall` | Adds or removes the login service without the dialog |
| `make uninstall` | Removes the binary and the LaunchAgent |

The log is written to `~/Library/Logs/hpdrive.log`.

## Notes and limits

- Only one phone at a time.
- Copied files get the current date on the phone: macOS's WebDAV client never sends the original modification date.
- Seeking in a large file (for example scrubbing a video) first downloads the file up to that point, because macOS's WebDAV client reads whole files.
- If you choose **Quit** in the menu bar, hpdrive stays off until the next login or until you open it again.
- WebDAV volumes have no Trash, so deleted files are removed immediately. Finder warns you before it deletes.
- Opening a folder with thousands of photos takes a moment the first time. Finder's icon previews download every visible image. If that feels slow, turn off *Show icon preview* in View → Show View Options.
- The volume declares `.metadata_never_index`, so Spotlight does not crawl the phone over USB.
- Moving files between two storages (internal storage and an SD card) is not supported in one step. Copy, then delete.
- Tested with a Samsung Galaxy A53 on macOS 27. Other Android phones use the same MTP stack and should work, but have not been tested.

## License

MIT
