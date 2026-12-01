# Virtual HID: native touch and game controllers on the Mac

Checked 2026-11-22 against Xcode 27.2 (27B52), macOS 27.2 SDK. What Casement would need to give
a Mac real multi-finger touch (macOS 27 touchscreen behaviour) and a virtual DualSense or Xbox
controller from an iPad or iPhone, what exists in the SDK today, and the entitlement request.

## What the SDK has

**No public way to inject touches.** `CGEventType` has mouse, scroll, key, tablet pointer and
tablet proximity events and nothing for touch. macOS 27's touch support is in AppKit as things an
app *receives*:

- `NSScreen.touchCapabilities` → `NSScreen.TouchCapabilities.multiTouch` (`API_AVAILABLE(macos(27.0))`,
  `NSScreen.h`): whether a screen takes touch.
- `NSPanGestureRecognizer.minimumNumberOfTouches` / `maximumNumberOfTouches` (macos 27.0).
- `NSGestureRecognizer.cancellableByScrollGesture` (macos 27.0).
- `NSEvent.touchSwipeNavigationEnabled` (class property, macos 27).

Touches reach those APIs from a digitizer HID device. So the only route for a remote device's
fingers to arrive as touches (so controls and menus grow under them, as on a touch Mac) is a
**virtual HID digitizer**. The same holds for game controllers: Mac games read a controller as a
HID device, so the iPad's controller (or the iPad itself) has to show up as one.

**CoreHID virtual devices** (`CoreHID.framework`, macOS 15+, Swift only), from
`CoreHID.swiftmodule/arm64e-apple-macos.swiftinterface`:

```swift
@available(macOS 15, *)
public actor HIDVirtualDevice {
  public struct Properties: Sendable {
    public init(descriptor: Data, vendorID: UInt32, productID: UInt32? = nil, transport: HIDDeviceTransport? = nil,
                product: String? = nil, manufacturer: String? = nil, modelNumber: String? = nil, versionNumber: UInt64? = nil,
                serialNumber: String? = nil, uniqueID: String? = nil, locationID: UInt64? = nil,
                localizationCode: HIDDeviceLocalizationCode? = nil, extraProperties: [String: AnyObject]? = nil)
  }
  public init?(properties: HIDVirtualDevice.Properties)          // nil without the entitlement
  public func activate(delegate: any HIDVirtualDeviceDelegate)
  public func dispatchInputReport(data: Data, timestamp: SuspendingClock.Instant) async throws
  nonisolated public var hidDevice: IOHIDUserDevice? { get }     // macOS 26+
}

@available(macOS 15, *)
public protocol HIDVirtualDeviceDelegate: Sendable {
  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType,
                        id: HIDReportID?, data: Data) async throws
  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType,
                        id: HIDReportID?, maxSize: Int) async throws -> Data
}
```

`HIDDeviceTransport` has `.virtual`. The C API underneath is `IOHIDUserDeviceCreateWithProperties`
(`IOKit/hidsystem/IOHIDUserDevice.h`), whose header says: "In order to create the device, the
entitlement `com.apple.developer.hid.virtual.device` is required." Apple's DTS has said on the
forums that this is the key for the CoreHID API, that it is *not* a DriverKit entitlement, and that
`com.apple.developer.driverkit.family.hid.virtual.device` is defunct.

**Verified here**: a binary without the entitlement gets `nil` from `HIDVirtualDevice(properties:)`
(no crash, no prompt). `VirtualHIDProbe` (DEBUG host, `--virtual-hid`) creates the touchscreen and
gamepad below at launch and logs `virtual touchscreen: created …` or `refused`, which is the check
to run once the entitlement is in the profile.

## Game controllers: the catch

GameController.framework (`GCController.controllers()`, what most Mac games use) recognises
controllers it knows (`GCDualSenseGamepad`, `GCDualShockGamepad`, Xbox, MFi) by vendor and product
ID and their own report formats. A developer reported on the Apple forums (thread 859037, Aug 2026)
that a CoreHID virtual gamepad with a Game Pad descriptor is read fine by apps that read HID
directly (SDL, Steam, emulators), while GameController reports no controllers; that question has no
answer from Apple yet. So:

- A **generic HID gamepad** (Casement's own vendor ID, `VirtualHIDProbe.gamepadDescriptor`) reaches
  SDL/Steam-style games and is honest about what it is.
- Appearing to GameController as a **DualSense or Xbox controller** would mean presenting Sony's
  (0x054C/0x0CE6) or Microsoft's IDs and their report formats, i.e. impersonating their hardware.
  Don't do that without Drew deciding it, and expect App Review to ask.

## Plan, once the entitlement is granted

Wire (capability-gated like `stylusEvent`; golden vectors on both sides):

- `HostCapabilities.touch: Bool?` and `touchEvent` (binary, kind 126): up to 10 contacts, each
  `id u8 | phase u8 | x f32 | y f32 | majorRadius f32`, in display points. The client sends it for
  fingers in Direct Touch mode instead of the tap/pan translation when the host offers it.
- `HostCapabilities.gamepads: Bool?` and `gamepadState` (binary, kind 127): `slot u8 | buttons u32 |
  leftX/leftY/rightX/rightY i16 | leftTrigger/rightTrigger u8 | dpad u8`, sent on change and at
  60 Hz while anything is held. The client reads the iPad's own controllers with `GCController`
  (`.extendedGamepad`), which already covers DualSense, Xbox and MFi pads on iPadOS.

Host (behind `HostEnvironment`, with a synthetic adapter that only counts reports):

- `VirtualTouchscreen`: one `HIDVirtualDevice` per session with the digitizer descriptor
  (`VirtualHIDProbe.touchscreenDescriptor`: report 1, five contacts of tip switch, contact ID,
  X, Y in 0…32767, then contact count), placed over the streamed display; contacts scale from
  display points to 0…32767 of that display. Needs a device check of how macOS 27 maps a virtual
  digitizer to a screen (likely by matching size, else the main display).
- `VirtualGamepad`: one device per controller slot, created when the client first sends that slot
  and released with the session (released devices disappear from the system at once).
- Released on teardown and on `releaseAll`, like held keys.

Signing: the key is in `VantageHost/VantageHost-VirtualHID.entitlements`, applied only with a
Developer ID profile that grants it (Casement Host's provisioning profile in
[releases.md](../guide/releases.md)); never in `VantageHost.entitlements`.

## The entitlement request

Where: developer.apple.com → Certificates, Identifiers & Profiles → Identifiers →
`me.drewlevinson.casement.host` → **Capability Requests** → **HID Virtual Device**
(`com.apple.developer.hid.virtual.device`). Others report waits of months, so send it early.

- Team: 7BVMD7TA97
- Bundle ID: `me.drewlevinson.casement.host` (Casement Host for Mac, Developer ID, outside the App Store)
- Entitlement: `com.apple.developer.hid.virtual.device`

Suggested justification:

> Casement is a remote-desktop app: Casement Host runs on the user's own Mac and is controlled from
> their own iPad or iPhone over their private network (Tailscale, or their local network). Today it
> posts pointer, scroll, keyboard and Apple Pencil tablet events with CGEvent. We'd like to use
> CoreHID's HIDVirtualDevice for two input types CGEvent can't represent:
>
> 1. A virtual multi-touch digitizer, so fingers on the iPad arrive on the Mac as real touches,
>    with macOS 27's touch behaviour, instead of being translated into mouse clicks.
> 2. A virtual gamepad, so a game controller paired with the iPad drives games on the Mac.
>
> Devices are created only while a paired, authenticated device is connected, carry Casement's own
> identity (not another vendor's), are released when the session ends, and are only fed input from
> that device. Casement Host already requires the user's Accessibility grant to post events.

## Results on this Mac (2026-11-29)

Checked on macOS 27.2 with a Debug host re-signed with the Developer ID identity and the
"Casement Host Developer ID" profile (`scripts/sign-host-with-profile.sh`), as a synthetic host on
a test port, with nothing sent to the touchscreen.

- **The entitlement works.** `HIDVirtualDevice(properties:)` returned devices; `hidutil list` showed
  each as an `IOHIDUserDevice` with an `AppleUserHIDEventService` (driver `AppleUserHIDEventDriver`)
  under it, transport Virtual. No prompt of any kind, no TCC grant. They vanished when the process
  quit. A release-signed copy claiming the entitlement without the profile embedded was killed at launch (exit 137).
- **Virtual mouse and keyboard** (now used by sessions, Virtual HID in
  [input.md](../guide/input.md)): their events reached a test window as hardware events (source
  state 1, pid 0). CGEvent field 87 carries the registry ID of the event service that produced an
  event, which is how the curtain lets them through. A device's reports are dropped silently until
  macOS has made and opened its event service (28–31 ms here, but clicks sent 0.6 s after creation
  were once lost), so the host waits for that.
- **Native touch: macOS accepts a virtual touchscreen tied to a display.** The probe's touchscreen
  (`touchscreenDescriptor`, five contacts) was created three times:
  - without `displayUUID`: WindowServer logged `handle_digitizer_added: digitizer service has no
    usable displayUUID property; treating as no digitizer added`, as reported elsewhere;
  - with `extraProperties: ["displayUUID": <the main display's UUID string>]`: BackBoard listed the
    service with that `displayUUID`, created a `BKDirectTouchState` (`touchScreen; accessory;
    builtIn: NO; displayIntegrated: YES`) and WindowServer logged `handle_digitizer_added: digitizer
    added for display`; removing the device logged `digitizer removed for display`;
  - with a CFUUID instead of the string: also "added for display", though BackBoard logs the value
    as not serializable; use the string.

  So `displayUUID` set at creation through CoreHID's `extraProperties` does stick, and no private
  feature flag stopped it. What isn't settled: `NSScreen.touchCapabilities` read `.multiTouch` for
  the main display **before** any device existed, because that display was an iPad in Sidecar
  (27.x passes Sidecar touch through), so AppKit's answer didn't distinguish anything here; and no
  touch report was sent, because it would have landed on the desktop in use. Next step, when a
  screen nobody is using is available (a virtual display with a throwaway window): send one contact
  down/up and see whether the window gets a touch, then measure the same on a Mac whose only screen
  is its built-in one. If touches arrive, the plan above (wire `touchEvent`, `VirtualTouchscreen`)
  is buildable.

## Touches delivered (2026-11-30)

`--touch-experiment` (DEBUG host, `TouchExperiment.swift`; sign a copy with
`scripts/sign-host-with-profile.sh` first) makes a 1280 × 800 virtual display through the helper, puts
a titled test window on it at the highest window level, ties a touchscreen (`touchscreenDescriptor`,
`displayUUID` of that display) to it, sends contacts as reports, and logs what the window gets and its
frame after each step. Run on macOS 27.2 with the lid closed (so the test display became the main
one), three times:

- **The touchscreen works.** `NSScreen.touchCapabilities` went from 0 to `.multiTouch` once it
  existed; BackBoard logged `digitizer attached` and every contact (`contact 0 presence: touching`,
  `touchstats` down/up per gesture). The pointer never moved: touches are separate from the mouse.
- **macOS's own touch handling applies to ordinary windows:** a one-finger drag on the title bar moved
  the window (+191, −95 for a +200, −100 drag), a drag from the right edge resized it (600 → 740 wide),
  a one-finger swipe in the content reached the view's `NSPanGestureRecognizer` as a direct touch, a
  tap reached its `NSClickGestureRecognizer`, and a tap on the green window button zoomed the window.
  A window made before the touchscreen existed behaved the same, so a session's touchscreen works on
  windows already open.
- **Not seen:** the window buttons growing (neither on a 0.7 s hold, pictured mid-hold, nor on a tap,
  which acted at once); `NSPressGestureRecognizer` never fired on 1.2 s holds; the first tap after the
  window appeared did nothing (later ones worked). WindowServer marks the touchscreen `authenticated: NO`
  (`BKDirectTouchState`), which may be what withholds the enlarged controls; unproven.
- **Something above a window takes its touches.** In the first run the window was at the normal level
  and nothing reached it: BackBoard routed the touches to other contexts (`touchstats` destinations with
  no process). At the highest level everything arrived. Some window in front, perhaps an invisible one
  that a mouse passes through, caught them; which one wasn't found. Worth finding before shipping.

So the plan above (`touchEvent`, `VirtualTouchscreen`) is buildable and brings real touch behaviour
(title bar drags, edge resizing, touch scrolling, gesture recognizers) to Macs on macOS 27.

Fourth run (same day; the experiment now runs a normal-level part, then two fingers above everything):

- **What sat in front:** Notification Center's window covers the whole display at layer 23 (alpha 1)
  while banners are up, above every normal window. With it there, a title bar drag at the normal level
  still moved the window this time, and the tap that failed was the first one (see above), so it
  catches touches only some of the time (run 1, when a banner was new, it caught all of them). Watch
  for it when touches go missing; the experiment lists the windows above the test window at each point.
- **Two fingers work:** a pinch reached `NSMagnificationGestureRecognizer` (magnification 2.18 for
  80 → 280 pt apart), two fingers moving together reached the pan recognizer, and lifting one contact
  alone (listed with its tip clear in the report that lifts it, the other still down) then the other
  left nothing stuck (`touchstats` down 11, up 11). A quarter-turn rotation arrived as a small
  magnification, not at the rotation recognizer (AppKit lets one recognizer win at a time).
- Three fingers weren't sent: they would have triggered Mission Control or Spaces on the desktop in use.


## Built: Mac Touchscreen (2026-11-30)

The plan above shipped as `touchEvent` (kind 126, per-finger phases rather than the 10-contact
radius layout sketched earlier), `VirtualTouchscreen` and the client's Mac Touchscreen switch
(Mac Touchscreen in [input.md](../guide/input.md)). The descriptor gained HID's Confidence bit
(`VirtualTouchscreen.descriptor`, which the probe and the experiment now use). Fifth experiment run,
with that descriptor (lid closed):

- Everything from run four still holds: `touchCapabilities` 0 → multiTouch, title bar drag, pinch
  (magnification 2.18), two-finger pan, lifting one contact of two.
- **Confidence is ignored:** a tap lifted with confidence clear still fired the click recognizer.
  macOS 27.2 has no way found to cancel a touch, so the client holds back fingers in iOS's
  system-swipe strip instead.
- A 1.2 s still hold fired no click (a hold is not a tap), and no `rightMouseDown` in a view with
  direct-touch recognizers, as TN3212 says.
- **The curtain's kind of window doesn't block touches:** a shielding-level window that ignores the
  mouse, over the test window, let a tap and a swipe through to it.

Then end to end, an iPad simulator over loopback to a profile-signed Debug host (`--touch-test`)
streaming the real desktop, touches only inside a throwaway window at the highest level: the
second tap reached its click recognizer at the right point (the first was ignored again), a pinch
reached magnification, a title bar drag moved the window (−76 pt for −87), a left-edge drag resized
it (600 → 645 wide), and a hold on a plain view gave nothing. In **Finder**, a 1.5 s hold on an empty
window's background opened its context menu (Ask Siri, New Folder, Get Info, View…), and a tap on
its close button closed it: macOS turns a held finger into a secondary click where the app has no
touch recognizer of its own, so Casement adds no right-click of its own. When the streamed display
changed mid-test, the host made a touchscreen for the new one by itself. Safari's hold isn't checked.
