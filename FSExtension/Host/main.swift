import AppKit

// Minimal host app: it only exists to carry the FSKit extension in Contents/Extensions.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { app.terminate(nil) }
app.run()
