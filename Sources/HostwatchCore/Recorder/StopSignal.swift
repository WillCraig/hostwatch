import Darwin

/// Set to 1 by the signal handler. Only async-signal-safe stores are allowed in a handler.
nonisolated(unsafe) private var hostwatchStopFlag: sig_atomic_t = 0

private func hostwatchHandleStopSignal(_ signal: Int32) {
    hostwatchStopFlag = 1
}

/// Process-wide flag set when SIGTERM or SIGINT arrives.
///
/// The `run` command's recorder loop checks `requested` on every pass (at most 0.2 s apart), so shutdown does
/// not depend on the main run loop servicing a DispatchSource, which is how this used to work. On the
/// AddressSanitizer CI job the recorder was sometimes terminated by SIGTERM before it wrote its closing
/// "recorder_stopped" record: a DispatchSource signal only runs when the main queue is serviced, and if the
/// default disposition was still in effect the signal ended the process. A sigaction handler is installed
/// process-wide, so the signal can no longer terminate the recorder.
public enum StopSignal {
    public static var requested: Bool { hostwatchStopFlag != 0 }

    public static func install() {
        for sig in [SIGTERM, SIGINT] {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = hostwatchHandleStopSignal
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            sigaction(sig, &action, nil)
        }
        signal(SIGHUP, SIG_IGN)
    }
}
