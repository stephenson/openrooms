# Install OpenRooms on macOS 15 or newer

Download `OpenRooms-macOS-vX.Y.Z.pkg` from the [latest release](https://github.com/stephenson/openrooms/releases/latest). The installer includes the media runtime, camera extension and audio driver. `OpenRooms-Test.pkg` is for development only. It is not notarized and cannot activate the camera extension. Do not bypass Gatekeeper.

1. Quit OpenRooms and your meeting apps. You need administrator access.
2. Open the package and follow the installer. Restart the Mac so Core Audio loads the driver.
3. Open OpenRooms from Applications. Allow local network and microphone access. Approve the camera under System Settings > General > Login Items & Extensions.
4. Choose the room in the menu bar, enter the six digits on the TV and select a sharing mode. If asked, compare all five groups of the room ID on the Mac and TV. Choose **IDs match** only if they match exactly. Cancel if the ID is missing or different.
5. In your meeting app, select OpenRooms Camera and OpenRooms Audio for both input and output. Keep your usual speakers and microphone as the Mac system defaults.

Disconnect in OpenRooms when you leave. In Conference and Devices only, the room microphone and camera can keep transmitting to your Mac after you mute or close the meeting app.

## Updates

If you have 0.1.0, install the first release with Sparkle manually. After that, OpenRooms checks GitHub automatically while the app is running and disconnected. Choose **Update Available…** in the menu bar to review an update, or **Check for Updates…** to check now.

Quit your meeting apps before selecting **Install Update**. macOS asks for administrator authorization because the package includes the audio driver. Restart your Mac after installation to load the updated driver.
