import Foundation

let usage = """
greedctl: development and test tool for Greed (Mac side)

Reaching the phone: usbmux by default (--socket PATH or env GREED_USBMUXD_SOCKET, --udid UDID, --phone-port N),
or straight TCP with --tcp [HOST:]PORT for a simulator or a fake phone.
Every command takes --json. Device serial numbers are shortened unless --full-udid is given.

  devices [--all]                       list attached USB devices (read-only)
  status                                the phone's control-API status
  get <route> [--query q]               raw GET of a control route (ping status survey config log export pair time)
  config [--egress P] [--ipv4-literal S] show, or change (Lab mode on), the phone's lab config
  selftest | mark <label>               POST /selftest, POST /mark
  forward [--port N] [--duration S]     run the forwarder on 127.0.0.1 (default \(47080)) with health probing
  probe link|speed|nat64|pin|load       device-test measurements, exit 0 only on a pass
      speed --url http://H/file [--seconds 60 --warmup 15 --phone-mbps X --min-mbps 3 --user-agent S]
      load  --url http://H/file [--connections 300 --concurrency 100 --bytes 1048576 --bulk-url http://H/big --bulk-seconds 60 --min-mbps 50]
      nat64 [--targets 1.1.1.1:443,8.8.8.8:443 --strategies direct,pref64,gaiSynthesis,auto]
      pin | link [--count 20]           (all take --proxy PORT to use a running forwarder)
  soak <duration> [--interval 2] [--out soak.jsonl] [--min-ok 99.5]
  fake-phone [--port N] [--lab on|off] [--guard] [--hotspot] [--cellular satisfied|unsatisfied] [--duration S]
  fake-usbmuxd --socket PATH --map 41080:N [--udid U] [--no-device] [--silent] [--connect-delay S]
               [--drop-after BYTES] [--connect-result N] [--control-stdin]
  fake-origin                           a loopback HTTP origin (/hello /bytes/<n> /sink) for local runs

Exit codes: 0 success or pass, 1 failure or probe fail, 2 usage or environment problem.
"""

func entry() async -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    let tokens = Array(CommandLine.arguments.dropFirst())
    guard let command = tokens.first, command != "help", command != "--help", command != "-h" else {
        print(usage)
        return tokens.isEmpty ? 2 : 0
    }
    do {
        let ctx = Context(try Arguments(tokens))
        switch command {
        case "devices": return try await BasicCommands.devices(ctx)
        case "status": return try await BasicCommands.status(ctx)
        case "get", "selftest", "mark": return try await BasicCommands.control(command, ctx)
        case "config": return try await BasicCommands.config(ctx)
        case "forward": return try await BasicCommands.forward(ctx)
        case "probe": return try await Probes.run(ctx)
        case "soak": return try await Soak.run(ctx)
        case "fake-phone": return try await FakeCommands.fakePhone(ctx)
        case "fake-usbmuxd": return try await FakeCommands.fakeUsbmuxd(ctx)
        case "fake-origin": return try await FakeCommands.fakeOrigin(ctx)
        default:
            printError("unknown command \(command)\n")
            print(usage)
            return 2
        }
    } catch let failure as CommandFailure {
        printError("greedctl: \(failure.description)")
        return failure.code
    } catch let usage as Arguments.UsageError {
        printError("greedctl: \(usage.description)")
        return 2
    } catch {
        printError("greedctl: \(error)")
        return 1
    }
}

exit(await entry())
