import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import OSLog
import os

/// All mutable state and AX references belong to one serial queue. stop() drains
/// that queue; the audio callback never waits on UI automation. No AX writes.
final class MicMuteObserver: @unchecked Sendable {
    private enum UnknownReason: String {
        case accessibilityDenied, applicationUnavailable, windowUnavailable
        case searchLimit, controlMissing, controlUnreadable, controlsConflict, pollTimeout
    }

    private struct ControlReading {
        var state: MicMuteTimeline.State = .unknown
        var control: AXUIElement?
        var reason: UnknownReason?
    }

    private static let telemost = "ru.yandex.desktop.telemost"
    private static let logger = Logger(subsystem: "com.meetingtranscriber", category: "MicMuteObserver")
    private let queue = DispatchQueue(label: "app.meetingtranscriber.mute")
    private let pid: pid_t
    private let bundleID: String
    private var timer: (any DispatchSourceTimer)?
    private var samples: [MicMuteTimeline.Observation] = []
    private let latest = OSAllocatedUnfairLock<MicMuteTimeline.Observation?>(initialState: nil)

    var currentState: MicMuteTimeline.State? {
        guard bundleID == Self.telemost || bundleID == "us.zoom.xos" else { return nil }
        return latest.withLock { sample in
            guard let sample, Self.now() - sample.timeSeconds <= 0.75 else { return .unknown }
            return sample.state
        }
    }

    private var unknownCounts: [UnknownReason: Int] = [:]
    private var telemostControl: (window: AXUIElement, control: AXUIElement, foundAt: Double)?

    init(pid: pid_t, bundleID: String) {
        self.pid = pid
        self.bundleID = bundleID
    }

    func start() {
        queue.sync {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(20))
            source.setEventHandler { [weak self] in self?.poll() }
            timer = source
            source.resume()
        }
    }

    func stop(microphoneOrigin: Double?) -> MicMuteTimeline {
        queue.sync {
            timer?.cancel()
            timer = nil
            telemostControl = nil
            if !unknownCounts.isEmpty {
                let counts = unknownCounts.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: " ")
                Self.logger.info("Mute observations \(self.bundleID, privacy: .public): \(counts, privacy: .public)")
            }
            // Without the actual file anchor no observation may admit mic audio.
            guard let origin = microphoneOrigin, origin.isFinite else {
                return MicMuteTimeline(bundleID: bundleID)
            }
            return MicMuteTimeline(bundleID: bundleID, observations: samples.map { sample in
                .init(timeSeconds: sample.timeSeconds - origin, state: sample.state)
            })
        }
    }

    private static func now() -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }

    private func poll() {
        let began = Self.now()
        let reading = readState(deadline: began + 0.18)
        let ended = Self.now()
        // A slow AX reply must not retrospectively authorise an entire gap.
        let reason = ended - began > 0.3 ? .pollTimeout : reading.reason
        if let reason {
            unknownCounts[reason, default: 0] += 1
        }
        let observation = MicMuteTimeline.Observation(timeSeconds: ended, state: reason == nil ? reading.state : .unknown)
        samples.append(observation)
        latest.withLock { $0 = observation }
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func state(_ element: AXUIElement, identifier: String) -> MicMuteTimeline.State {
        guard let enabled = attribute(element, kAXEnabledAttribute) as? Bool, enabled else { return .unknown }
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        if bundleID == Self.telemost, role == kAXCheckBoxRole {
            let value = (attribute(element, kAXValueAttribute) as? Int).map(String.init) ?? ""
            return MicMuteTimeline.state(bundleID: bundleID, role: role, identifier: identifier, value: value)
        }
        let title = attribute(element, kAXTitleAttribute) as? String ?? ""
        let description = bundleID == Self.telemost && role == kAXButtonRole
            ? attribute(element, kAXDescriptionAttribute) as? String ?? ""
            : ""
        return MicMuteTimeline.state(
            bundleID: bundleID, role: role, identifier: identifier, value: title, description: description
        )
    }

    private struct ElementKey: Hashable {
        let element: AXUIElement
        static func == (lhs: Self, rhs: Self) -> Bool {
            CFEqual(lhs.element, rhs.element)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(CFHash(element))
        }
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func readState(deadline: Double) -> ControlReading {
        guard AXIsProcessTrusted() else { return ControlReading(reason: .accessibilityDenied) }
        guard ["us.zoom.xos", Self.telemost].contains(bundleID),
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundleID
        else { return ControlReading(reason: .applicationUnavailable) }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.03)
        if bundleID != Self.telemost {
            guard let menu = elementAttribute(root, kAXMenuBarAttribute) else {
                return ControlReading(reason: .controlMissing)
            }
            return findControl(in: menu, deadline: deadline)
        }
        return readTelemost(root, deadline: deadline)
    }

    private func telemostWindow(_ root: AXUIElement) -> AXUIElement? {
        if let active = elementAttribute(root, kAXFocusedWindowAttribute) ?? elementAttribute(root, kAXMainWindowAttribute) {
            return active
        }
        guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement], windows.count == 1 else {
            return nil
        }
        return windows.first
    }

    private func readTelemost(_ root: AXUIElement, deadline: Double) -> ControlReading {
        guard let window = telemostWindow(root) else {
            telemostControl = nil
            return ControlReading(reason: .windowUnavailable)
        }
        if let cached = telemostControl, CFEqual(cached.window, window), Self.now() - cached.foundAt < 2,
           let owningWindow = elementAttribute(cached.control, kAXWindowAttribute), CFEqual(owningWindow, window),
           let identifier = attribute(cached.control, kAXIdentifierAttribute) as? String {
            let current = state(cached.control, identifier: identifier)
            if current != .unknown { return ControlReading(state: current, control: cached.control) }
        }
        let reading = findControl(in: window, deadline: deadline)
        telemostControl = reading.control.map { (window, $0, Self.now()) }
        return reading
    }

    private func findControl(in root: AXUIElement, deadline: Double) -> ControlReading {
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = Set<ElementKey>()
        var candidate: AXUIElement?
        var result = MicMuteTimeline.State.unknown
        while let (element, depth) = stack.popLast() {
            guard Self.now() < deadline, visited.count < 3000 else {
                return ControlReading(reason: .searchLimit)
            }
            guard visited.insert(ElementKey(element: element)).inserted else { continue }
            let identifier = attribute(element, kAXIdentifierAttribute) as? String ?? ""
            let matches = bundleID == Self.telemost
                ? identifier.hasSuffix("MainConferenceView.ControlPanelWidget.microphoneButton")
                : identifier == "onMuteAudio:"
            if matches {
                let found = state(element, identifier: identifier)
                guard found != .unknown else { return ControlReading(reason: .controlUnreadable) }
                if candidate != nil, result != found { return ControlReading(reason: .controlsConflict) }
                candidate = element
                result = found
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement], !children.isEmpty {
                guard depth < 24 else { return ControlReading(reason: .searchLimit) }
                stack.append(contentsOf: children.reversed().map { ($0, depth + 1) })
            }
        }
        guard let candidate else { return ControlReading(reason: .controlMissing) }
        return ControlReading(state: result, control: candidate)
    }
}
