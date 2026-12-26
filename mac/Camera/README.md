# OpenRooms Camera

The host feeds 1920×1080 BGRA frames into the Core Media I/O extension. It accepts one producer at a time and displays an idle slate when disconnected or when the last frame is more than one second old. The Mac scales the default 720p source to fit. For native 1080p, follow the [receiver instructions](../../README.md#try-higher-resolution).

## Sign both targets

Use the same Apple team for both targets. Enable System Extension on the `dk.stephenson.openrooms` App ID and App Groups on both `dk.stephenson.openrooms` and `dk.stephenson.openrooms.camera`. Use the same `$(TeamIdentifierPrefix)dk.stephenson.openrooms` group on both. Its value must prefix the extension’s Mach service name. XcodeGen embeds the extension under `OpenRooms.app/Contents/Library/SystemExtensions/`. Increment `CURRENT_PROJECT_VERSION` for upgrades. Use Apple Development signing on a registered test Mac or Developer ID signing and notarization for distribution.

## Activate on each Mac

1. Move the signed `OpenRooms.app` to `/Applications` before launching it. macOS refuses to activate system extensions from other locations.
2. Approve the camera extension under System Settings > General > Login Items & Extensions. Check `systemextensionsctl list` for `dk.stephenson.openrooms.camera` marked `[activated enabled]`.
3. Select **OpenRooms Camera** in Photo Booth. Confirm the slate appears, pair with a room in Devices only mode, check the live picture and disconnect. Verify the slate returns. If activation was pending when pairing started, reconnect after approval.

For diagnostics run `log stream --predicate 'subsystem BEGINSWITH "dk.stephenson.openrooms"'`. To remove the extension, delete the app from `/Applications` using Finder and follow the macOS prompts.
