import Foundation
import VoiceHubControl

/// The Mac as a speech server: Settings → Local API → Add a device… (#96,
/// design §5, E3–E4c). It opens a pairing window and shows its code until
/// the code is used, ends or is cancelled. This is what the screen shows,
/// decided without SwiftUI so the Linux target tests it.
enum DevicePairing {
    /// One code on screen.
    struct Shown: Equatable {
        let client: String
        let code: String
        let link: String
        let expiresAt: Date
    }

    enum Stage: Equatable {
        /// E4: the code works for `secondsLeft` more seconds.
        case waiting(secondsLeft: Int)
        /// E4b: the code was used; the device has its key.
        case paired
        /// E4c: five minutes passed. Nothing was created.
        case expired
        /// E4c: five wrong codes closed it. Nothing was created.
        case tooManyWrongCodes
        /// Another code took its place (`voice-hub pair` on this Mac, or a
        /// window for another device): this one no longer works.
        case replaced
    }

    /// What the screen shows for `shown`, from the window's status now.
    static func stage(_ shown: Shown, status: PairingWindow.Status, now: Date) -> Stage {
        switch status {
        case .waiting(let pending):
            // The shown expiry went through JSON (whole seconds).
            guard pending.client == shown.client, abs(pending.expiresAt.timeIntervalSince(shown.expiresAt)) < 1 else {
                return .replaced
            }
            return .waiting(secondsLeft: max(0, Int(pending.expiresAt.timeIntervalSince(now).rounded(.up))))
        case .ended(let client, let ending):
            guard client == shown.client else { return .replaced }
            switch ending {
            case .used: return .paired
            case .expired: return .expired
            case .tooManyWrongCodes: return .tooManyWrongCodes
            }
        case .none:
            return now >= shown.expiresAt ? .expired : .replaced
        }
    }

    /// `4:12`.
    static func timeLeft(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let seconds = clamped % 60
        return "\(clamped / 60):" + (seconds < 10 ? "0" : "") + "\(seconds)"
    }

    /// The window `pairing.open` returned, or nil when its answer lacks a part.
    static func shown(from json: JSONValue) -> Shown? {
        guard let pairing = json["pairing"],
              let client = pairing["client"]?.stringValue, let code = pairing["code"]?.stringValue,
              let link = pairing["link"]?.stringValue,
              let expiresAt = ControlTime.date(pairing["expires_at"]?.stringValue) else { return nil }
        return Shown(client: client, code: code, link: link, expiresAt: expiresAt)
    }

    /// Why Show pairing code did not open a window (E3, E3b), in words.
    enum Refusal: Equatable {
        case invalidName
        /// E3b: ask, then open again with `replace`.
        case alreadyPaired(String)
        case noNetwork
        case failed
    }

    static func refusal(_ error: Error, client: String) -> Refusal {
        guard let error = error as? ControlError else { return .failed }
        switch error.code {
        case .confirmationRequired: return .alreadyPaired(client)
        case .unavailable: return .noNetwork
        case .invalidArgument: return .invalidName
        default: return .failed
        }
    }

    static func words(_ refusal: Refusal) -> String {
        switch refusal {
        case .invalidName: return L("Use 1 to 64 letters, digits, dots, dashes or underscores.")
        case .alreadyPaired(let name):
            return L("%@ is already paired. Pair it again? Its current key stops working when the new code is used.", name)
        case .noNetwork:
            return L("Neither Local network nor Tailscale is on, so no device can reach this Mac. Turn one on first.")
        case .failed: return L("Couldn't start pairing. Nothing was created.")
        }
    }
}
