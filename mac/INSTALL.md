# Install Phone Rooms on macOS 15 or newer

Download `OpenRooms-macOS-vX.Y.Z.pkg` from the [latest release](https://github.com/stephenson/openrooms/releases/latest). The installer includes the media runtime, camera extension and audio driver. `PhoneRooms-Test.pkg` is for development only. It is not notarized and cannot activate the camera extension. Do not bypass Gatekeeper.

1. Quit Phone Rooms and your meeting apps. You need administrator access.
2. Open the package and follow the installer. Restart the Mac so Core Audio loads the driver.
3. Open Phone Rooms from Applications. Allow local network and microphone access. Approve the camera under System Settings > General > Login Items & Extensions.
4. Choose the room in the menu bar, enter the six digits on the TV and select a sharing mode. If asked, compare all five groups of the room ID on the Mac and TV. Choose **IDs match** only if they match exactly. Cancel if the ID is missing or different.
5. In your meeting app, select Phone.inc Room Camera and Room Audio for both input and output. Keep your usual speakers and microphone as the Mac system defaults.

Disconnect in Phone Rooms when you leave. In Conference and Devices only, the room microphone and camera can keep transmitting to your Mac after you mute or close the meeting app.
