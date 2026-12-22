import CoreMedia
import Foundation

/// Convert media timestamps to the same host-clock origin before comparing
/// recordings. Delegate delivery and actor scheduling are not media timestamps.
enum CaptureMediaClock {
    static func date(for timestamp: CMTime, clock: CMClock, now: Date = Date(),
                     hostNow: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> Date? {
        let hostTimestamp = CMSyncConvertTime(timestamp, from: clock, to: CMClockGetHostTimeClock())
        guard hostTimestamp.isNumeric, hostNow.isNumeric else { return nil }
        return now.addingTimeInterval((hostTimestamp - hostNow).seconds)
    }
}
