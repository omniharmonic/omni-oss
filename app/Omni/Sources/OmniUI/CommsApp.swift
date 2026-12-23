import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Is the Comms app here to open a `comms://` link? "Open in Comms" is offered only then.
/// iOS answers from `LSApplicationQueriesSchemes` (Support/Info.plist lists `comms`); the Mac
/// asks Launch Services which app, if any, opens the link.
@MainActor
enum CommsApp {
    static func canOpen(_ link: URL) -> Bool {
        guard link.scheme?.lowercased() == "comms" else { return false }
        #if canImport(UIKit)
        return UIApplication.shared.canOpenURL(link)
        #elseif canImport(AppKit)
        return NSWorkspace.shared.urlForApplication(toOpen: link) != nil
        #else
        return false
        #endif
    }
}
