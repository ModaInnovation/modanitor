import Foundation

struct SSDPoint: Sendable, Identifiable {
    let device: String
    let date: Date
    var seconds: Double
    var written: Double
    var id: Date { date }
    var rate: Double { written / seconds }
}

/// 整盘和进程具有独立的可观测时长，任一侧缺测都不影响另一侧。
struct SSDActivity {
    private(set) var recent: [SSDPoint] = []
    private var pending: [String: SSDPoint] = [:]
    var hasPending: Bool { !pending.isEmpty }

    mutating func pause() { recent = [] }

    mutating func flush() -> [SSDPoint] {
        defer { pending.removeAll(keepingCapacity: true) }
        return Array(pending.values)
    }

    mutating func record(_ interval: DiskInterval) -> [SSDPoint] {
        let end = interval.bucket.date
        let minute = Date(timeIntervalSince1970: floor(end.timeIntervalSince1970 / 60) * 60)
        recent.removeAll { $0.date < end - HistoryRange.live.seconds || $0.date >= end }
        recent.append(contentsOf: interval.drives)
        var finished: [SSDPoint] = []
        if let last = pending.values.first, last.date != minute { finished = flush() }
        for point in interval.drives {
            // 与进程历史同样按时长分摊，先取整再作差，保留每个字节。
            let earlier = min(point.seconds, max(0, minute.timeIntervalSince(point.date)))
            let bytes = (point.written * earlier / point.seconds).rounded()
            if earlier > 0 {
                finished.append(SSDPoint(device: point.device, date: minute - 60, seconds: earlier, written: bytes))
            }
            if earlier < point.seconds {
                var current = pending[point.device] ?? SSDPoint(device: point.device, date: minute, seconds: 0, written: 0)
                current.seconds += point.seconds - earlier
                current.written += point.written - bytes
                pending[point.device] = current
            }
        }
        return finished
    }
}
