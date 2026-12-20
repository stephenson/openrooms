import CoreMediaIO
import Foundation

let providerSource = RoomCameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
