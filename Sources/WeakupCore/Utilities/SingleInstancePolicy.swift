import Foundation

/// Chooses one process when the same menu-bar app is launched more than once.
/// The lower PID wins deterministically if two launches race.
public enum SingleInstancePolicy {
    public static func isSecondary(currentPID: Int32, otherPIDs: [Int32]) -> Bool {
        otherPIDs.contains { $0 > 0 && $0 != currentPID && $0 < currentPID }
    }
}
