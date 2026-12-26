// SPDX-License-Identifier: Apache-2.0
// Reads the printer's PJL status replies on the CUPS back channel (file
// descriptor 3) while the job prints, and tells CUPS when the printer is
// out of paper, jammed or open, as HP's filters did.  The job header asks
// the printer for this status (@PJL USTATUS DEVICE/JOB/PAGE = ON).
//
// Copyright (C) 2026 hpjbig contributors.

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import HPJBIGCore

final class BackChannelStatus {
    private let lock = NSLock()
    private var tracker: PJLStateTracker
    private var splitter = PJLReplySplitter()
    private var gotData = false
    private var lastData = time(nil)
    private var closed = false

    /// Whether file descriptor 3 is CUPS's back channel (a pipe or socket
    /// from the backend).  Checked when the filter starts, before it opens
    /// anything that could get descriptor 3 itself, such as the raster file.
    static let present: Bool = {
        var st = stat()
        guard fstat(3, &st) == 0 else { return false }
        let kind = st.st_mode & S_IFMT
        return kind == S_IFIFO || kind == S_IFSOCK
    }()

    private init(style: HPStatusStyle) { tracker = PJLStateTracker(style: style) }

    /// Nil when there is no back channel (the filter run by hand or in tests).
    static func start(style: HPStatusStyle) -> BackChannelStatus? {
        guard present else { return nil }
        let s = BackChannelStatus(style: style)
        let t = Thread { s.loop() }
        t.stackSize = 1 << 20
        t.start()
        return s
    }

    private func emit(_ lines: [String]) {
        for l in lines { FileHandle.standardError.write(Data((l + "\n").utf8)) }
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            var p = pollfd(fd: 3, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 1000)
            if r < 0 { if errno == EINTR { continue }; break }
            if r == 0 { continue }
            let n = buf.withUnsafeMutableBytes { read(3, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; break }
            if n == 0 { break }   // the backend closed it
            lock.lock()
            gotData = true
            lastData = time(nil)
            let msgs = splitter.feed(Array(buf[0..<n]))
            var lines: [String] = []
            for m in msgs {
                let shown = ([m.header] + m.lines).joined(separator: " | ")
                lines.append("DEBUG: printer says: \(String(shown.prefix(300)))")
                lines += tracker.handle(m)
            }
            lock.unlock()
            emit(lines)
        }
        lock.lock()
        closed = true
        lock.unlock()
    }

    /// After the last byte of the job is written: waits until the printer
    /// reports the end of the job, so a printer that runs out of paper or
    /// jams on the last page still shows why.  Gives up when the printer
    /// says nothing at all (no back channel data within a few seconds), or
    /// stays quiet for 90 seconds while nothing is wrong.
    func waitForJobEnd(canceled: () -> Bool) {
        let start = time(nil)
        while !canceled() {
            lock.lock()
            let ended = tracker.jobEnded, stopped = tracker.stopped
            let any = gotData, quiet = time(nil) - lastData, isClosed = closed
            lock.unlock()
            if ended || isClosed { break }
            if !any && time(nil) - start >= 5 { break }
            if any && !stopped && quiet >= 90 { break }
            if time(nil) - start >= 4 * 3600 { break }
            usleep(250_000)
        }
        lock.lock()
        let lines = tracker.clearAll()
        lock.unlock()
        emit(lines)
    }
}
