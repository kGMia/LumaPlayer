import Foundation

@main enum SystemHDRSeekSmoke {
    static func main() {
        var state = SystemHDRSeekState()
        let old = state.request(10, precise: false, now: 1)!
        precondition(state.request(20, precise: false, now: 1.01) == nil)
        precondition(state.request(30, precise: false, now: 1.02) == nil)
        precondition(state.target == 30 && !state.acceptEnd())
        let latest = state.complete(old, finished: true, now: 1.1)!
        precondition(latest.target == 30 && !latest.precise)
        // Releasing the drag supersedes its preview. A late callback must not clear it.
        let precise = state.request(31, precise: true, now: 1.2)!
        precondition(!state.accepts(latest))
        precondition(state.complete(latest, finished: false, now: 1.3) == nil)
        precondition(state.active == precise && state.target == 31)
        precondition(state.complete(precise, finished: true, now: 1.4) == nil)
        precondition(state.target == nil && abs(state.completedMilliseconds! - 200) < 0.001)
        precondition(state.acceptEnd() && !state.acceptEnd()) // notification + polling: once
        let loop = state.request(0, precise: true, now: 2)!
        precondition(!state.ended && !state.acceptEnd())
        _ = state.complete(loop, finished: false, now: 2.1)
        precondition(state.lastFinished == false && state.completedMilliseconds == nil)
        // File switch, including the same filename: tokens must never be reused.
        let priorFile = state.request(40, precise: true, now: 3)!
        state.reset()
        let newFile = state.request(40, precise: false, now: 4)!
        precondition(!state.accepts(priorFile))
        _ = state.complete(priorFile, finished: true, now: 4.1)
        precondition(state.active == newFile)
        // New drag interrupts a precise seek; repeated previews remain coalesced.
        let final = state.request(50, precise: true, now: 5)!
        let nextDrag = state.request(60, precise: false, now: 5.1)!
        precondition(!state.accepts(final) && state.accepts(nextDrag))
        precondition(state.request(.nan, precise: true, now: 6) == nil)
        precondition(state.request(-1, precise: false, now: 6) == nil)
        state.reset()
        precondition(!state.accepts(nextDrag) && state.target == nil)
        print("PASS: HDR seek coalescing, exact release, stale callbacks, file reset, loop/EOF and measured completion")
    }
}
