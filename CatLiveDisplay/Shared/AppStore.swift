// Compiled into BOTH targets. The iOS App Store listing — the numeric ID
// otherwise lives only in the landing page (`src/App.tsx`). Centralized here so
// the iOS app can deep-link to its own update page AND the Mac can hand the
// same link to the phone in an `updateRequired` message.

import Foundation

enum AppStore {
    // No store listing exists for CatLive Display yet. Keep the protocol field
    // present for version-skew messages without sending users to CatLive Display.
    static let updateURL = URL(string: "about:blank")!
}
