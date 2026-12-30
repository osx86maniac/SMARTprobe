# SMARTprobe

An experiment: reads SMART data from a disk behind a USB-SATA bridge when macOS cannot bring the
disk up. It takes the bridge away from macOS's disk driver and sends its own commands, with short
timeouts, and logs what happened to each.

**Status (2026-12-30): read a healthy Seagate Portable (0bc2:2344) in full, matching what USBSmart
reads. Not yet tried on a bridge that macOS cannot bring up, which is what it is for.**

The Seagate normally runs in UAS mode. It ignored commands after a plain switch to Bulk-Only and
answered only once the tool had restarted the USB device, about 30 seconds in.

## Get it

Download the ready-made program (Intel and Apple silicon, built for macOS 13 or later):

    curl -LO https://github.com/osx86maniac/SMARTprobe/releases/latest/download/smartprobe-macos.zip
    unzip smartprobe-macos.zip

It is not signed with an Apple developer certificate or notarized, so macOS blocks a copy downloaded
with a browser. You run it as root, so if you would rather not trust a download, read the source and
build it yourself with `make` (needs Xcode's command line tools).

## Use

    ./smartprobe list
    sudo ./smartprobe read 152d:2338

For a bridge that hangs soon after it is plugged in, start this first and then plug it in:

    sudo ./smartprobe read 152d:2338 --wait

Pages and a log go to a new folder, readable only by you, with the names USBSmart uses. If USBSmart
is installed, its `usbsmart --decode` then prints the report. The pages and the report contain the
drive's serial number.

## Safety

- The only commands it can send to the drive are eight ATA reads (IDENTIFY and SMART) and REQUEST
  SENSE. They are listed in `bot.m`; anything else is refused before it reaches USB.
- It stops if a volume from that device is mounted, or if it cannot tell. Eject first.
- It needs root to take the device, and gives root up before it writes files or starts the decoder.
- Two hangs or USB errors and it stops. If the very first command is what hangs, it also restarts the
  USB device once and tries a third time. The bridge goes back to macOS when it ends.

## Limits

- Bulk-Only Transport and the first disk of a bridge only. No NVMe bridges.
- It may not help with a bridge that hangs whatever it is sent. The log still shows where it hung.

`make test` runs the protocol checks. No hardware is needed.
