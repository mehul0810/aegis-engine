import AegisAssets
import Darwin
import Foundation

/// Disposable lab evidence for the existing fixed-step reaction route.
enum RigReactionCheckpoint {
    private struct Report: Encodable {
        let savedTick: Int
        let contactTick: Int
        let finalTick: Int
        let effectCount: Int
        let contactCount: Int
    }

    static func run(_ arguments: [String]) throws {
        guard arguments.count == 2, ["--record", "--interrupt", "--restore"].contains(arguments[0]),
              !arguments[1].isEmpty, !arguments[1].hasPrefix("-") else { throw DemoArgumentsError.usage }
        let mode = arguments[0]
        let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
        if mode != "--restore" && mkdir(directory.path, 0o700) != 0 { throw CheckpointStore.Failure.unavailable }
        let store = try CheckpointStore(directory: directory)
        func validate(_ bytes: Data) throws { _ = try RigMotion.restoreReactionFixture(bytes) }
        if mode != "--restore" {
            var motion = try RigMotion(curb: true, course: .level, longLegs: false, reaction: true,
                                       performance: false, phonemes: false, secondary: false, fixed: false)
            guard let onset = motion.reaction?.onset else { throw CheckpointStore.Failure.invalid }
            for _ in 0..<(onset - 1) { try motion.step() }
            guard let before = motion.reaction else { throw CheckpointStore.Failure.invalid }
            try store.save(before.checkpoint(at: motion.tick), validate: validate)
            try motion.step()
            guard let after = motion.reaction else { throw CheckpointStore.Failure.invalid }
            try store.save(after.checkpoint(at: motion.tick), validate: validate,
                           beforePublish: { if mode == "--interrupt" { _exit(73) } })
        }
        guard let bytes = try store.load() else { throw CheckpointStore.Failure.invalid }
        var restored = try RigMotion.restoreReactionFixture(bytes)
        let savedTick = restored.tick
        guard let reaction = restored.reaction else { throw CheckpointStore.Failure.invalid }
        let onset = reaction.onset
        let beforeCount = reaction.delivered.count
        var repeated = reaction
        try repeated.accept(savedTick)
        guard repeated.delivered.count == beforeCount else { throw CheckpointStore.Failure.invalid }
        var reference = try RigMotion(curb: true, course: .level, longLegs: false, reaction: true,
                                      performance: false, phonemes: false, secondary: false, fixed: false)
        for _ in 0..<savedTick { try reference.step() }
        guard reference.pose.locals == restored.pose.locals else { throw CheckpointStore.Failure.invalid }
        for _ in savedTick..<576 {
            try restored.step(); try reference.step()
            guard restored.pose.locals == reference.pose.locals,
                  restored.reaction?.delivered == reference.reaction?.delivered,
                  restored.reaction?.activated == reference.reaction?.activated else { throw CheckpointStore.Failure.invalid }
        }
        guard let final = restored.reaction, let expected = reference.reaction,
              restored.pose.locals == reference.pose.locals, final.delivered == expected.delivered,
              final.activated == onset, final.delivered.count == 13,
              final.delivered.filter({ $0.id == 5 }).count == 1 else { throw CheckpointStore.Failure.invalid }
        let report = Report(savedTick: savedTick, contactTick: onset, finalTick: restored.tick,
                            effectCount: final.delivered.count, contactCount: 1)
        print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
    }
}
