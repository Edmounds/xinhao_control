import Foundation
import PandaSTMCore

/// Record five non-overlapping device-time windows, independently of chart
/// pause and eviction. Promote a file only after seeing its closing boundary.
final class ADCRecording {
    let directory: URL
    private let board: BoardProfile
    private let range: ADCRange
    private let firmware: PongEvent
    private let hz: UInt16
    private let group: String
    private var start: UInt32?
    private var previous: UInt32?
    private var file: FileHandle?
    private var run = 1
    private(set) var progress = "1/5 · 0 s"
    private var partial: URL { directory.appendingPathComponent("\(group)_0\(run)_partial.csv") }

    init(directory: URL, initial: TelemetryEvent, firmware: PongEvent, hz: UInt16) throws {
        self.directory = directory
        self.board = initial.boardProfile
        self.range = initial.adcRange
        self.firmware = firmware
        self.hz = hz
        self.group = range.group(for: board)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func close() throws {
        try file?.close()
        file = nil
    }

    private func append(_ event: TelemetryEvent, time: UInt32, host: Date, status: String) throws {
        if file == nil {
            let header = TelemetrySample.csvHeader + ",run,fw_major,fw_minor,pinout,requested_hz,record_status\n"
            try Data(header.utf8).write(to: partial, options: .withoutOverwriting)
            file = try FileHandle(forWritingTo: partial)
            try file?.seekToEnd()
        }
        let sample = TelemetrySample(hostTime: host, relativeSeconds: Double(time) / 1000,
                                     event: event, scaleConfirmed: firmware.matchesPinout(event))
        let row = sample.csvRow + ",\(run),\(firmware.fwMajor),\(firmware.fwMinor),\(firmware.hwRev),\(hz),\(status)\n"
        try file?.write(contentsOf: Data(row.utf8))
    }

    /// Returns true once all five files are complete. Preserve the offending
    /// frame in the partial file, including original flags and device time.
    func receive(_ event: TelemetryEvent, host: Date) throws -> Bool {
        let t = event.tsMs
        if start == nil { start = t }
        let elapsed = t &- (start ?? t)
        let delta = previous.map { t &- $0 }
        let error: String?
        if !firmware.matchesPinout(event) || event.boardProfile != board || event.adcRange != range { error = "板型或量程改变" }
        else if !event.adcValid || event.sysState != .idle || event.waveMode != .off { error = "采样无效或控制器非空闲" }
        else if let delta, delta == 0 || delta > 1500 / UInt32(max(hz, 1)) { error = "设备时间间隔异常" }
        else { error = nil }
        if let error {
            try append(event, time: elapsed, host: host, status: error)
            throw RecordingFailure(reason: error)
        }
        previous = t
        if elapsed >= 60_000 {
            try close()
            try FileManager.default.moveItem(at: partial, to: directory.appendingPathComponent("\(group)_0\(run).csv"))
            if run == 5 { return true }
            run += 1
            start = t
        }
        let relative = t &- (start ?? t)
        try append(event, time: relative, host: host, status: "OK")
        progress = "\(run)/5 · \(relative / 1000) s"
        return false
    }

    private struct RecordingFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}
