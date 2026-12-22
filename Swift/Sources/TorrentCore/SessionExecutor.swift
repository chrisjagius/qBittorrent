import Dispatch

/// Runs a single session's actor jobs on a private serial Dispatch queue.
/// Explicit async submissions keep blocking engine calls off the cooperative
/// pool and make the ordering between jobs visible to Thread Sanitizer.
final class SessionExecutor: SerialExecutor {
  private let queue = DispatchQueue(label: "TorrentCore.session")

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    // Submit exactly once. The block retains this executor until the job
    // returns, including when Dispatch moves the queue to another thread.
    queue.async {
      unsafe job.runSynchronously(on: self.asUnownedSerialExecutor())
    }
  }
}
