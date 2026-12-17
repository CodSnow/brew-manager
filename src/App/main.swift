import Cocoa

let application = NSApplication.shared
let delegate = AppDelegate()

let args = CommandLine.arguments
if let index = args.firstIndex(of: "--screenshot"), index + 1 < args.count {
    delegate.screenshotPath = args[index + 1]
}
if let index = args.firstIndex(of: "--script"), index + 1 < args.count {
    delegate.screenshotScript = args[index + 1]
}

if args.contains("--dark") {
    application.appearance = NSAppearance(named: .darkAqua)
}

application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
