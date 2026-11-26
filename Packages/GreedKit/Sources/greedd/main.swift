#if os(macOS)
import Foundation
import GreedMacNet

HelperDaemon.main(arguments: CommandLine.arguments)
#else
print("greedd runs on macOS only")
#endif
