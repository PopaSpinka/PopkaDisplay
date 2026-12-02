// Drives a debug build of PopkaTV without the mouse (player/tools/poke): a distributed notification with a command.
import Foundation
let args = Array(CommandLine.arguments.dropFirst())
guard let verb = args.first else { print("poke <command> [argument]"); exit(2) }
let name = verb == "cast" ? "com.popka.popkatv.local.debug.cast" : "com.popka.popkatv.local.debug"
let object = verb == "cast" ? args.dropFirst().joined(separator: " ") : args.joined(separator: " ")
DistributedNotificationCenter.default().postNotificationName(.init(name), object: object, userInfo: nil, deliverImmediately: true)
