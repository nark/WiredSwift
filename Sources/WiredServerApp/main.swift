import Foundation
import WiredServerAppLib

if #available(macOS 14.0, *) {
    WiredServerApplication.main()
} else {
    fputs("WiredServerApp requires macOS 14.0 or newer.\n", stderr)
}
