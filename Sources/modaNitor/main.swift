import AppKit
import ModaDesign

ModaTheme.registerBrandFont()

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated { AppController(monitor: Monitor(defaults: .standard, logURL: Monitor.logURL, historyURL: Monitor.historyURL)) }
application.delegate = controller
application.run()
