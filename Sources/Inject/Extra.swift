import AppKit
import XCDriverCore

/// For a copy that outlives one job: it ends with its parent, and above 1 GB.
func watchParentAndMemory() {
    let parent = getppid()
    Thread.detachNewThread {
        while true {
            if getppid() != parent { say("END parent gone"); _exit(0) }
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            if ok == 0, info.ri_phys_footprint > CopyEnd.memoryLimitBytes {
                say(CopyEnd.memoryMarker + "\(info.ri_phys_footprint)")
                _exit(92)
            }
            usleep(500_000)
        }
    }
}
