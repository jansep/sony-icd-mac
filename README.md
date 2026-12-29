# sonyicd

List and copy recordings from a **Sony ICD-PX720** ("Sony IC Recorder (PX)", USB `054c:0387`) on macOS.
The recorder never appears as a USB drive; it speaks a Sony vendor protocol that only the
Windows "Digital Voice Editor" understood. This is a user-space driver for that protocol.

## Why this exists

Sony only ever provided software for Windows ("Digital Voice Editor") to get recordings off
these IC recorders, and that software has been discontinued. There was never a Mac version.
On a Mac the recorder doesn't show up as a drive, so the recordings were simply out of reach.

This project fills that gap. It lets you use a Sony ICD recorder with a Mac: connect it, see
what's on it, listen to the recordings and copy them to your computer. No Windows needed.

Tested with the **ICD-PX720**. Other Sony recorders that show up as "Sony IC Recorder (PX)"
(USB ID `054c:0387`) use the same driver on Windows and will probably work too; reports welcome.

## Requirements

- macOS 14 or later, on an Apple silicon **or Intel** Mac
- To build the app: Apple's command line tools (`xcode-select --install`). Full Xcode is not
  needed, and neither is Homebrew: the build script downloads libusb's source (checksum-pinned)
  and builds it in.
- For the command-line tool: [uv](https://docs.astral.sh/uv/) and libusb from
  [Homebrew](https://brew.sh) (`brew install libusb`)

## Mac app

Build and install it (into `~/Applications/IC Recorder.app`):

```sh
git clone https://github.com/jansep/sony-icd-mac.git && cd sony-icd-mac
./macapp/build.sh
open ~/Applications/"IC Recorder.app"
```

The app is a universal binary (Apple silicon + Intel) with libusb linked in, so a built copy
runs on any Mac with macOS 14 or later. The first build takes a minute longer while libusb
compiles; later builds reuse it from `macapp/.deps`.

Open it and plug in the recorder: it connects by itself, lists the recordings per folder, downloads
them (one, a selection, or all) with progress, and previews any recording in the built-in player,
either from the downloaded file or streamed straight off the recorder with seeking. Downloads go
to `~/Music/IC Recorder` (changeable in the toolbar). The app and the background agent share a
lock (`~/Library/Caches/sonyicd.lock`), so the agent waits while the app is open.

## Command line

```sh
uv run sonyicd info              # model + folders
uv run sonyicd ls                # recordings with date, length, size
uv run sonyicd get A/2           # copy one (or 'A' for a folder, nothing for all)
uv run sonyicd sync              # copy everything not yet copied
uv run sonyicd install-agent     # auto-copy every time the recorder is plugged in
uv run sonyicd uninstall-agent
```

Files go to `~/Music/IC Recorder/<folder>/<title>.mp3` (`--dest` to change), dated with the
recording time. The recorder stores plain MP3 (44.1 kHz mono, 48 kbps here), so no conversion
is done. `sync` skips files already copied, and writes to `.part` first, so an unplug mid-copy
never leaves a truncated `.mp3`.

The agent (`~/Library/LaunchAgents/local.sonyicd.autosync.plist`, log in
`~/Library/Logs/sonyicd.log`) polls USB every 2 s, and on plug-in configures the device,
copies new recordings and posts a macOS notification.

### Why not a kernel driver?

A KEXT needs reduced system security on Apple silicon, and a DriverKit driver needs a USB
entitlement that Apple grants only to registered developers. Neither is needed: libusb can
talk to the device from user space, as long as the device is put into configuration 1.

## Protocol (reverse engineered)

Sources: `DVESetup_EN.exe` → `ICDPX/PXDriver.exe` → `ICDUSB3.sys` (the KMDF driver whose INF
matches `PID_0387`), `System/ICDUSB3.dll`, `System/IcdComm4.dll`,
`DefaultComponent/IcdNStor3.dll`.

**The key gotcha:** macOS leaves this vendor-class device *unconfigured*
(`GET_CONFIGURATION` = 0). Windows' driver selects configuration 1. Unconfigured, the
device accepts some requests but answers garbage, overflows, stalls and drops out of
PC LINK after ~15 s. `set_configuration(1)` fixes all of it.

Transport: vendor control requests to the interface, `wValue=0xABAB`, `wIndex=0`.

| request | dir | length | meaning |
|---|---|---|---|
| `0x01` | IN | 4 | status: `00 00` ready; `0F 81 LL LL` reply of LL bytes waiting |
| `0x80` | OUT | cmd len | command block |
| `0x81` | IN | LL | reply block |

Data phases use bulk IN `0x81`. Sequence: wait ready → send → wait `0F 81` → read reply.
Reply byte 0 is `09` (done) or `0F` (bulk phase follows, then a second reply).

Command block: `00 E0 00 08 00 46 AB AB 00 00 00 00 | opcode | ...`, unused bytes `FF`,
bytes `0x10–0x17` zero for blocks ≥ 0x18, big-endian fields.

| command | block | notes |
|---|---|---|
| `94` GetDeviceInfo | 0x10 | |
| `09` + sub `0001` | 0x18 | identifier: model at reply+0x24, id at +0x54 |
| `09` + sub `0003` | 0x18 | target status |
| `09` + sub `2000` | 0x18 | folders: count BE16 @0x20, 0x40-byte entries @0x24 (BE16 msg count, name) |
| `09` + sub `1000\|f` | 0x18 | message table of folder f: size BE32 @0x10, then bulk IN, then reply |
| `11` GetVoiceData | 0x28 | folder BE16 @0x0E, message BE16 @0x10, first unit BE32 @0x14, last unit BE32 @0x18, byte count BE64 @0x20 |

Status byte: reply+0x0F for `09` queries, reply+0x0D otherwise; 0 = OK.

Message table (0xE600 bytes per folder, up to 99 messages):

| offset | content |
|---|---|
| `0x000` | 99 × 4 bytes: BE16 first-extent index per message |
| `0x200`, `0x400` | 99 × (BE16, BE16) |
| `0x600` | 2 × 99 BE32 |
| `0xA00` | byte map `(folder-1)*100 + (msg-1)` → info record |
| `0xE00` | 256 extents × 16 bytes: BE64 start, BE64 end (bit 63 = last extent), inclusive flash byte addresses |
| `0x1E00` | 100 info records × 0x200: title @+0x04, codec BE16 @+0x182, date @+0x1C4 (BE16 year, month, day, h, m, s), "SONY ICD-PX" @+0x1CC |

Voice data is read in 1 KiB units numbered from 1 across the message's extents; trim the
first unit by `start % 1024` and the stream to `end - start + 1` bytes per extent.

## Disclaimer

This is an independent project, not affiliated with or endorsed by Sony. "Sony" and "IC
Recorder" are trademarks of Sony Group Corporation. No Sony software is included: the protocol
was worked out for interoperability, so owners can get their own recordings off their devices.
The app only reads from the recorder; it never writes, deletes or changes anything on it.

## License

MIT, see [LICENSE](LICENSE).
