# ClawPad: the MSI Claw's controller in macOS, as on Windows

On Windows the Claw's controller is an XInput (Xbox 360) gamepad (USB `0db0:1901`). macOS has no XInput driver, so
the controller is invisible there. **ClawPad.kext** reads its XInput reports and publishes an Xbox 360 wired
controller HID device (`045e:028e`) in the format and under the class name of
[360Controller](https://github.com/360Controller/360Controller). With that:

- **SDL games, Steam, emulators** (RetroArch, Dolphin, PCSX2, …) see an Xbox 360 controller with the Windows button
  layout, and rumble works (SDL sends 360Controller's rumble report).
- **Any HID client** (browsers' Gamepad API, OpenEmu) sees a standard game pad.
- The controller stays in **XInput mode**, the mode Windows uses: nothing to switch back before booting Windows.
- Not covered: games that only use Apple's GameController framework (Apple Arcade style); it does not accept
  Xbox 360 controllers. Gyro and the rear M keys are not mapped.

**clawpad** switches the controller's firmware mode from macOS, with the commands MSI Center uses (protocol from
Linux `drivers/hid/hid-msi.c`):

```sh
clawpad            # show the mode
clawpad desktop    # sticks/buttons drive the mouse and keyboard (like the Claw's desktop mode on Windows)
clawpad xinput     # back to the gamepad
clawpad toggle     # desktop <-> xinput; bind it to a Shortcuts action or a hot key if you like
```

macOS asks for **Input Monitoring** permission for Terminal the first time. The controller reconnects after a switch.

**At boot**, ClawPad.kext also sets the controller's mode from the boot-arg `clawpadmode=desktop|xinput`
(`ClawPadMode`, same command), once per boot, so a later `clawpad` switch stays. The `wujie-lnl` EFI sets `desktop` in its `safe` mode, so the sticks and buttons drive
the pointer in the macOS installer without a keyboard, and `xinput` in `display`/`accel`. If the controller is still a
mouse when you next boot Windows (after a `safe` boot), switch it back in MSI Center or boot macOS once in `display`.

`claw-wujie-gfx.sh install` puts `clawpad` in `/usr/local/bin`. ClawPad.kext is in the EFI (`wujie-lnl`), loaded in
every mode. Do not install 360Controller next to it: both use the class name
`Xbox360ControllerClass`.

Build (macOS, CI does this in `.github/workflows/wujie-lnl.yml`): `make -C clawpad SDK=$PWD/MacKernelSDK`.
Untested on hardware. Licence: GPL-2.0-or-later (the report descriptor is 360Controller's).
