# Install Phone Rooms on macOS 15 or newer

If this download contains `PhoneRooms-Test.pkg`, it is a build for inspection only. It is not notarized and cannot activate the camera extension. For meetings, get the **PhoneRooms-Mac** download containing `PhoneRooms.pkg`. Do not bypass Gatekeeper.

1. Quit Phone Rooms and your meeting apps. Install the included `gstreamer-1.0-1.28.10-universal.pkg` first. You need administrator access.
2. Install `PhoneRooms.pkg`. It puts Phone Rooms in Applications and Room Audio in the system audio plug-ins folder. Restart the Mac so Core Audio loads the driver.
3. Open Phone Rooms from Applications. Allow local network and microphone access. Approve the camera under System Settings > General > Login Items & Extensions.
4. Ask your administrator for the room's trusted certificate. If the room uses a self-signed certificate, verify its SHA-256 fingerprint against the Pi before trusting it for the room hostname. Never copy the Pi's private key.
5. Choose the room in the menu bar, enter the code on the TV and select a sharing mode. In your meeting app, select Phone.inc Room Camera and Room Audio for both input and output. Keep your usual speakers and microphone as the Mac system defaults.

Disconnect in Phone Rooms when you leave. In Conference and Devices only, the room microphone and camera can keep transmitting to your Mac after you mute or close the meeting app.
