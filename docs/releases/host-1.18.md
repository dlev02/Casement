# Casement Host 1.18

Host 1.18 is for both Mac and Windows. Your Mac can now open single windows on your other devices
and share one window with someone in a browser. A PC finds its picture again after a sign-in or
passkey prompt, and long sessions on a Mac stay steady. It pairs with Casement 1.6 on iPhone, iPad,
Mac and Apple Vision Pro ([Casement 1.6 notes](1.6.md)). What came in 1.17 is in the
[Host 1.17 notes](host-1.17.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.18-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zips, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## One Mac window, wherever you need it (Mac)

- With Casement 1.6, choose **Open a Window…** for a paired Mac and pick just the window you want:
  a build log, a browser, a document. It opens on its own on your other Mac, iPad, iPhone or Vision
  Pro, while the rest of the desktop stays private and a full session can stay open elsewhere.
- **App Audio** plays sound from that window's app only. Copy and paste move only when you ask, and
  files dropped on the window go to the Mac's receive folder.
- When the Mac is asleep or locked, the device says so and asks you to wake or unlock it, instead
  of showing a blank window. An idle window follows the Mac's display sleep setting.

## Share a window with a guest (Mac)

- **Share a Window…** in Casement Host's menu makes a link anyone can open in a browser, for an hour,
  a day or a week. It needs an HTTPS sharing server you run and trust
  ([setup](../../GuestRelay/README.md)); Casement doesn't host one.
- Guests always start in **View Only**. Compare the six-digit code with them before choosing
  **Allow Clicks…**; they can then press buttons and links in that window, and nothing else. A click
  that doesn't match what the guest saw is ignored.

## A PC that finds its picture again (Windows)

- After a sign-in, an administrator prompt or switching users, Casement Host reopens the right
  picture on its own, and Fit Display puts your PC's original resolution back when you leave.
- Some windows, such as certain passkey prompts, hide themselves from screen capture. The device
  now explains this and offers **Esc** to cancel the prompt, even on an iPad with no keyboard.
- Sound starting up no longer holds up the picture or your typing.

## Long sessions stay steady (Mac)

- Casement Host could crash after a long session because the video encoder's callbacks nested a
  little deeper with every frame. They now stay at the same depth however long you stay connected.
- The check that spots a frozen session now works in release builds too, so a stuck session ends
  and gives your display back instead of hanging on.
- Ending a session waits for the display to be tidied up before a new one starts, and a burst of
  window resizes is sent as one.

## Smaller things

- Long dictations transcribed on the Mac keep going past the old limit, and a transcript cut short
  is flagged so you can check it.
- Unlocking with Face ID notices a lock or sign-in screen sooner on both Mac and PC.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
