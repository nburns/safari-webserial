# Troubleshooting

**WebSerial is not listed in Safari → Settings → Extensions.**

- Open WebSerial from Applications once, then quit and reopen Safari.
- Safari only lists extensions whose app is intact and accepted by Gatekeeper. These commands should report `accepted` / `source=Notarized Developer ID` and one registration whose path is in `/Applications`:

  ```sh
  spctl --assess -vv --type execute /Applications/WebSerial.app
  pluginkit -m -v -i io.burns.WebSerialExtension
  ```

- If pluginkit lists an old copy (another disk image, a build folder, the Trash), delete that copy and run `pluginkit -a /Applications/WebSerial.app/Contents/PlugIns/WebSerialExtension.appex`.
- Do not use Safari's "Allow Unsigned Extensions": release builds never need it.

**The site says Web Serial is not supported, or `navigator.serial` is undefined.**

- The extension is not allowed on that site. Click the WebSerial toolbar button, or open **Settings → Extensions → WebSerial for Safari → Edit Websites**, and allow the site.
- Reload the page afterwards: the extension injects `navigator.serial` when the page starts loading.

**Connect does nothing, or the chooser is empty.**

- The chooser lives in the toolbar popup. If the toolbar is hidden or WebSerial was removed from it, add it back with **View → Customize Toolbar**.
- The device list shows serial devices macOS sees. Check that the device appears as `/dev/cu.*` in Terminal (`ls /dev/cu.*`); some USB-serial chips need a vendor driver.
- Cross-origin iframes cannot use the API (the spec's `'self'` default). The page must call `requestPort()` from a click or key press.

**"Access denied" or a port that is already open.**

- The device is open in another browser, another tab, or a program such as a serial monitor, `screen` or the Arduino IDE. Only one holder at a time; close the other one.

**A site that used to work no longer sees its device.**

- Session grants end when Safari quits; choose the device again, or choose "remember" in the chooser.
- Grants are per device (USB vendor, product and serial number). A board that re-enumerates with a different product ID, like an Arduino bootloader, needs its own grant.
- The popup's site list shows and revokes every grant.

**The first request after a while takes a few seconds.**

- The background service is started by macOS on demand and exits about a minute after Safari quits, when nothing needs it ([ADR 0014](decisions/0014-zero-idle-agent.md)).
- The first request afterwards starts it again, normally in well under a second. If it was stopped very recently, launchd can hold the restart for up to 10 seconds.
- If WebSerial was turned off in **System Settings → General → Login Items & Extensions**, nothing can start it. Opening the app shows an alert that says so.

**After updating or moving WebSerial, a site behaves like the old version.**

- Open WebSerial once from Applications. That re-registers the background service from the new copy.
- Then quit Safari completely and reopen it. Safari keeps the extension's scripts it loaded at launch.
- Delete any other copy of WebSerial.app (a disk image, Downloads), so Safari cannot load the extension from it.
