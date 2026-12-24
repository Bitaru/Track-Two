import Foundation

struct ReleaseDiagnostic {
    var busy = [false, false, false, false]
    var format = [false, false, false, false]
    var defaultsFailed = false
    var moved = false
    var worker = false
    var unknown = false
    var other = false
    var unstable = false
    var pairFailed = false
    var reason = "unknown"
    var currentDefault = "none"
    var samples = 0
    var maxGap = 0.0
    var maxRead = 0.0
    var mediaReason: String?
    var processObservations: [ListeningRelease.ProcessObservation]?

    var message: String {
        let names = ["aInput", "bInput", "aOutput", "bOutput"]
        let busyRoles = names.indices.filter { busy[$0] }.map { names[$0] }.joined(separator: ",")
        let formatRoles = names.indices.filter { format[$0] }.map { names[$0] }.joined(separator: ",")
        return "busy=\(busyRoles.isEmpty ? "none" : busyRoles) "
            + "format=\(formatRoles.isEmpty ? "none" : formatRoles) "
            + "defaultsFailure=\(defaultsFailed) moved=\(moved) "
            + "worker=\(worker) unknown=\(unknown) other=\(other) unstable=\(unstable) "
            + "pairFailed=\(pairFailed) reason=\(reason) currentDefault=\(currentDefault) "
            + "samples=\(samples) maxGap=\(maxGap) maxRead=\(maxRead)"
    }
}
