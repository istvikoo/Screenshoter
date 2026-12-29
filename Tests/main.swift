import Cocoa
import Carbon.HIToolbox

var count = 0
func check(_ ok: Bool, line: Int = #line) {
    precondition(ok, "Failed at line \(line)")
    count += 1
}

check(Updater.isNewer("1.3.10", than: "1.3.9"))
check(!Updater.isNewer("1.3.3.0", than: "1.3.3"))
check(!Updater.isNewer("1.2.9", than: "1.3"))
for bad in ["", ".1", "1..4", "2.", "2.0-beta", "-1", "+2", "99999999999999999999999"] {
    check(Updater.components(bad) == nil)
}
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
// Окремі процеси стартують одночасно. Переможець тримає блокування
// до примусового завершення, решта мають одразу повернутися без нього.
let lockURL = root.appendingPathComponent("instance.lock")
if CommandLine.arguments.last == "--contender" {
    guard let lock = try InstanceLock(at: lockURL) else { exit(0) }
    _ = withExtendedLifetime(lock) { sleep(15) }
    exit(2)
}
let contenders = try (0..<8).map { _ -> Process in
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = [root.path, "--contender"]
    try child.run()
    return child
}
let limit = Date().addingTimeInterval(5)
while contenders.filter({ $0.isRunning }).count > 1 && Date() < limit {
    Thread.sleep(forTimeInterval: 0.02)
}
let winners = contenders.filter { $0.isRunning }
let busy = try InstanceLock(at: lockURL)
for child in winners { kill(child.processIdentifier, SIGKILL) }
for child in contenders { child.waitUntilExit() }
check(winners.count == 1)
check(busy == nil)
check(contenders.filter { $0.terminationReason == .exit && $0.terminationStatus == 0 }.count == 7)
let recovered = try InstanceLock(at: lockURL)
check(recovered != nil)
let output = root.appendingPathComponent("capture.png")
check(Action.area.captureArgs(output: nil) == ["-i", "-c"])
check(Action.fullScreen.captureArgs(output: nil) == ["-c"])
check(Action.area.captureArgs(output: output) == ["-i", "-t", "png", output.path])
check(Action.fullScreen.captureArgs(output: output) == ["-t", "png", output.path])
check(Action.area.mayBeCancellation(normalExit: true, status: 1, fileExists: false))
check(!Action.area.mayBeCancellation(normalExit: true, status: 1, fileExists: true))
check(!Action.area.mayBeCancellation(normalExit: false, status: 1, fileExists: false))
check(!Action.fullScreen.mayBeCancellation(normalExit: true, status: 1, fileExists: false))
check(Action.area.defaultShortcut != Action.fullScreen.defaultShortcut)
check(Shortcut.carbonModifiers(from: [.shift, .option]) == UInt32(shiftKey | optionKey))
let shortcut = Action.area.defaultShortcut
let roundTrip = try JSONDecoder().decode(Shortcut.self, from: JSONEncoder().encode(shortcut))
check(roundTrip == shortcut)

let domain = "local.screenshoter.tests." + UUID().uuidString
let defaults = UserDefaults(suiteName: domain)!
defer { defaults.removePersistentDomain(forName: domain) }
func first(_ path: String) -> Bool {
    LaunchAtLogin.shouldEnableByDefault(bundlePath: path, defaults: defaults)
}
let app = "/Applications/Screenshoter.app"
check(!first("/tmp/Screenshoter.app"))
check(first(app))
check(!first(app))
defaults.removePersistentDomain(forName: domain)
defaults.set(false, forKey: Keys.saveToFolder)
check(!first(app))

let date = Date()
let original = ScreenshotSaver.uniqueFile(in: root, date: date)
try Data([1]).write(to: original)
check(ScreenshotSaver.uniqueFile(in: root, date: date).lastPathComponent.hasSuffix(" (2).png"))
let folder = root.appendingPathComponent("saved")
var finished = 0
for i in 0..<4 {
    let source = root.appendingPathComponent("source-\(i)")
    try Data([UInt8(i)]).write(to: source)
    ScreenshotSaver.save(source, to: folder) { error in
        check(error == nil)
        finished += 1
    }
}
ScreenshotSaver.save(original, to: original) { error in
    check(error != nil)
    finished += 1
}
let deadline = Date().addingTimeInterval(5)
while finished < 5 && Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
check(finished == 5)
let saved = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
check(saved.count == 4)
let contents = try saved.map { try Data(contentsOf: $0) }
check(Set(contents) == Set((0..<4).map { Data([UInt8($0)]) }))
print("Passed \(count) checks")
