import Foundation
import Darwin

struct PmsetOperations: LowPowerSystemOperations {
    enum Failure: Error { case command, output }

    func write(_ enabled: Bool, source: LowPowerSource) throws {
        let flag = source == .battery ? "-b" : "-c"
        _ = try run([flag, "lowpowermode", enabled ? "1" : "0"])
    }

    func read(source: LowPowerSource) throws -> Bool {
        let output = try run(["-g", "custom"])
        return try Self.parse(output, source: source)
    }

    static func parse(_ output: String, source: LowPowerSource) throws -> Bool {
        let heading = source == .battery ? "Battery Power:" : "AC Power:"
        var inSection = false
        var found: Bool?
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inSection = trimmed == heading
                continue
            }
            guard inSection else { continue }
            let fields = trimmed.split(whereSeparator: { $0.isWhitespace })
            guard fields.first == "lowpowermode" else { continue }
            guard found == nil, fields.count == 2 else { throw Failure.output }
            switch fields[1] {
            case "0": found = false
            case "1": found = true
            default: throw Failure.output
            }
        }
        guard let found else { throw Failure.output }
        return found
    }

    private func run(_ arguments: [String]) throws -> String {
        let data = try TimedCommand.run(executable: "/usr/bin/pmset", arguments: arguments, timeout: 5)
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.command }
        return text
    }
}

struct TimedCommand {
    private final class OutputBox { var data = Data() }
    static func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> Data {
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { throw PmsetOperations.Failure.command }
        defer { close(descriptors[0]) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            close(descriptors[1])
            throw PmsetOperations.Failure.command
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors[0]) == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors[1]) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
            close(descriptors[1])
            throw PmsetOperations.Failure.command
        }
        let strings = ([executable] + arguments).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard strings.allSatisfy({ $0 != nil }) else {
            close(descriptors[1])
            throw PmsetOperations.Failure.command
        }
        var argv = strings + [nil]
        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, executable, &actions, nil, &argv, environ)
        close(descriptors[1])
        guard spawnResult == 0 else { throw PmsetOperations.Failure.command }
        let reader = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: false)
        let group = DispatchGroup()
        let output = OutputBox()
        group.enter()
        DispatchQueue.global().async {
            output.data = reader.readDataToEndOfFile()
            group.leave()
        }
        let deadline = DispatchTime.now() + max(0, timeout)
        var status: Int32 = 0
        var timedOut = false
        var waited: pid_t = 0
        while true {
            waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1 && errno != EINTR { break }
            if DispatchTime.now() >= deadline {
                timedOut = true
                kill(pid, SIGKILL)
                repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
                break
            }
            usleep(10_000)
        }
        group.wait()
        guard waited == pid, !timedOut, status == 0 else { throw PmsetOperations.Failure.command }
        return output.data
    }
}
