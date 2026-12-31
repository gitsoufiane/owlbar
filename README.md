# 🦉 Owlbar

A tiny macOS menu bar status owl: CPU, RAM, disk and GPU at a glance, and it keeps your Mac awake.

## Features

- Four compact columns: CPU, RAM, disk and GPU use in percent, updated every second.
- High values change colour:

  | Value | Orange | Red |
  |---|---|---|
  | CPU, RAM, GPU | from 70% | from 90% |
  | Disk | from 85% | from 95% |

- **Keep Mac Awake:** stops the display and the Mac from sleeping when idle. An owl shows in the menu bar while it is on. It is off again after the app restarts.
- **Fan:** shows live RPM and switches between **Automatic** and **Full Power**. A cyan fan icon shows in the menu bar while Full Power is on. Full Power reverts to Automatic when the Mac sleeps or Owlbar quits.
- **Top CPU** and **Top Memory:** the five processes of your user that use the most. Click one to quit or force quit it. Apps show their icon. CPU is percent of one core, so it can be above 100%, and the lists refresh about every 2 seconds.
- **Start at Login**.

Click the values in the menu bar to open the menu.

## Requirements

- A Mac with Apple silicon
- macOS 14 or later
- Xcode or its command line tools, to build

Tested only on an M4 Pro with macOS 27.

## Install

```bash
brew install gitsoufiane/tap/owlbar
owlbar
```

`owlbar` copies the app to `/Applications` and starts it. Homebrew builds it on your Mac, so Xcode or its command line tools are needed. Homebrew may ask you to trust the tap.

## Updates

Owlbar asks GitHub once a day for a newer release. The menu then shows **Update to x.y.z**; nothing is installed until you click it. The click runs `brew update` and `brew upgrade`, then restarts the app.

## Build from source

```bash
git clone https://github.com/gitsoufiane/owlbar.git
cd owlbar
bash SwiftStats/build.sh
cp -R SwiftStats/Owlbar.app /Applications/
open /Applications/Owlbar.app
```

The build script also runs a self-test. The test needs live CPU, RAM, disk and GPU readings.

## Notes

- Fan control requires root access on macOS. The first time you choose **Full Power**, Owlbar asks for your admin password once to install a small helper at `/Library/PrivilegedHelperTools/local.soufiane.owlbar.fan` with a `/etc/sudoers.d/owlbar-fan` rule restricted to `full` and `auto`. You can remove both from **Fan → Uninstall Fan Helper…**.
- On M3/M4 Macs, the helper uses the SMC `Ftst` unlock key if macOS keeps automatic control locked, and restores Automatic when Owlbar exits, crashes, or the Mac sleeps.
- GPU use comes from an undocumented macOS value. A macOS update can change it, and Owlbar then shows `--%`.
- RAM is app memory, wired and compressed, like "Memory Used" in Activity Monitor.
- Disk is the used space on your data volume.
- The app is signed only for local use, so build it yourself.
