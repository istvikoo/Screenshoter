import Cocoa
import Darwin

/// Блокування належить відкритому файлу. Після завершення процесу, навіть
/// аварійного, ядро відпускає його. Сам файл не видаляємо, щоб не було гонки.
final class InstanceLock {
    private let descriptor: Int32

    init?(at url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

enum SingleInstance {
    static let reopen = Notification.Name("local.screenshoter.reopen")

    static func acquire() throws -> InstanceLock? {
        let fm = FileManager.default
        let id = Bundle.main.bundleIdentifier ?? "local.screenshoter"
        let directory = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                   appropriateFor: nil, create: true).appendingPathComponent(id)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let lock = try InstanceLock(at: directory.appendingPathComponent("instance.lock")) else {
            DistributedNotificationCenter.default().postNotificationName(
                reopen, object: id, userInfo: nil, deliverImmediately: true)
            return nil
        }

        // Старі версії ще не беруть блокування. Повторно відкриваємо саме
        // запущену копію, щоб спрацював її applicationShouldHandleReopen.
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != getpid() && $0.isFinishedLaunching && !$0.isTerminated }),
           let url = other.bundleURL {
            if !NSWorkspace.shared.open(url) { other.activate(options: []) }
            return nil
        }
        return lock
    }
}
