import Darwin
import Foundation
import Testing
@testable import LabControl

@Suite(.serialized) struct HardwareLeaseTests {
    @Test func contentionAndIdempotentRelease() throws {
        let lease = try HardwareLease.acquire()
        defer { lease.release() }
        #expect(throws: HardwareLease.Problem.busy) { try HardwareLease.acquire() }
        lease.release()
        lease.release()
        let next = try HardwareLease.acquire()
        next.release()
    }

    @Test func reservationProtectsHardwareHandoff() throws {
        let reservation = try HardwareLease.acquireReservation()
        defer { reservation.release() }
        let controllerLease = try HardwareLease.acquire()
        controllerLease.release()
        #expect(throws: HardwareLease.Problem.busy) { try HardwareLease.acquireReservation() }
        let workerLease = try HardwareLease.acquire()
        reservation.release()
        #expect(throws: HardwareLease.Problem.busy) { try HardwareLease.acquire() }
        workerLease.release()
        let next = try HardwareLease.acquireReservation()
        next.release()
    }

    @Test func childProcessExitReleasesLease() throws {
        // Create the persistent inode before the child opens it independently.
        let initial = try HardwareLease.acquire()
        initial.release()
        let child = Process()
        let ready = Pipe()
        let finish = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = ["-e", """
            open(my $lock, '+<', $ARGV[0]) or die $!;
            flock($lock, 6) or die $!;
            $| = 1;
            print "1";
            read(STDIN, my $byte, 1);
            """, HardwareLease.lockPath]
        child.standardOutput = ready
        child.standardInput = finish
        try child.run()
        try ready.fileHandleForWriting.close()
        try finish.fileHandleForReading.close()
        let signalled = ready.fileHandleForReading.readData(ofLength: 1) == Data([49])
        if signalled {
            #expect(throws: HardwareLease.Problem.busy) { try HardwareLease.acquire() }
        }
        try finish.fileHandleForWriting.close()
        child.waitUntilExit()
        #expect(signalled)
        #expect(child.terminationStatus == 0)
        let lease = try HardwareLease.acquire()
        lease.release()
    }

    @Test func execDoesNotInheritLease() throws {
        let lease = try HardwareLease.acquire()
        defer { lease.release() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        lease.release()
        let next = try HardwareLease.acquire()
        next.release()
    }
}
