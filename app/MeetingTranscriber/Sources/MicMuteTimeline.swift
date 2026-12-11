import Foundation

/// Observations are on the raw microphone file clock, before micDelaySeconds.
/// Absence, stale samples and unsupported controls never imply unmuted.
struct MicMuteTimeline: Codable, Sendable {
    enum State: String, Codable, Sendable { case muted, unmuted, unknown }
    struct Observation: Codable, Sendable {
        let timeSeconds: Double
        let state: State
    }

    let schemaVersion: Int
    let clock: String
    let bundleID: String
    let observations: [Observation]

    init(bundleID: String, observations: [Observation] = []) {
        schemaVersion = 1
        clock = "microphone-seconds"
        self.bundleID = bundleID
        self.observations = observations
    }

    static func state(
        bundleID: String, role: String, identifier: String, value: String, description: String = ""
    ) -> State {
        if bundleID == "ru.yandex.desktop.telemost",
           identifier.hasSuffix("MainConferenceView.ControlPanelWidget.microphoneButton") {
            switch role {
            case "AXCheckBox":
                return value == "0" ? .unmuted : value == "1" ? .muted : .unknown
            case "AXButton":
                // New Telemost uses a plain button without AXValue. Its label
                // describes the next action, not the current microphone state.
                let titleState = telemostButtonState(action: value)
                let descriptionState = telemostButtonState(action: description)
                if titleState == .unknown { return descriptionState }
                if descriptionState == .unknown || descriptionState == titleState { return titleState }
                return .unknown
            default:
                return .unknown
            }
        }
        if bundleID == "us.zoom.xos", role == "AXMenuItem", identifier == "onMuteAudio:" {
            switch value {
            case "Mute audio", "Выключить звук": return .unmuted
            case "Unmute audio", "Включить звук": return .muted
            default: return .unknown
            }
        }
        return .unknown
    }

    private static func telemostButtonState(action: String) -> State {
        switch action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "turn off microphone", "выключить микрофон", "mute": return .unmuted
        case "turn on microphone", "включить микрофон", "unmute": return .muted
        default: return .unknown
        }
    }
}
