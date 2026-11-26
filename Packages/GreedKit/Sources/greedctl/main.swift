import Foundation
import GreedProxy

let usage = """
greedctl: development and test tool for Greed (Mac side)

Reaching the phone: usbmux by default (--socket PATH or env GREED_USBMUXD_SOCKET, --udid UDID, --phone-port N),
or straight TCP with --tcp [HOST:]PORT for a simulator or a fake phone.
Every command takes --json. Device serial numbers are shortened unless --full-udid is given.

  devices [--all]                       list attached USB devices (read-only)
  status                                the phone's control-API status
  get <route> [--query q]               raw GET of a control route (ping status survey config log export pair time)
  config [--egress P] [--ipv4-literal S] show, or change (Lab mode on), the phone's lab config
  selftest [--speed --phone-bytes N --phone-seconds S]   POST /selftest; --speed also downloads on the phone over cellular
  mark <label>                          POST /mark
  forward [--port N] [--duration S] [--lan] [--monitor-bypass] [--manual ADDR]... [--store-dir DIR]
                                        run the forwarder on 127.0.0.1 (default \(47080)) with health probing; --lan adds the paired-LAN fallback
                                        when USB is absent or attached but not answering, --monitor-bypass counts bytes on the hotspot-facing interface that skip Greed
  probe link|speed|nat64|pin|load       device-test measurements, exit 0 only on a pass
      speed --url http://H/file [--seconds 60 --warmup 15 --phone-mbps X --min-mbps 3 --user-agent S]
                                        asks the phone to download up to --phone-bytes (default 10000000) for at most
                                        --phone-seconds (default 12) over cellular; --skip-selftest or --phone-mbps skips that
      load  --url http://H/file [--connections 300 --concurrency 100 --bytes 1048576 --bulk-url http://H/big --bulk-seconds 60 --min-mbps 50]
      nat64 [--targets 1.1.1.1:443,8.8.8.8:443 --strategies direct,pref64,gaiSynthesis,auto]
      pin | link [--count 20]           (all take --proxy PORT to use a running forwarder)
  soak <duration> [--interval 2] [--out soak.jsonl] [--min-ok 99.5]
  helper status | restore               ask the root helper (socket /var/run/app.greed.helper.sock, or --helper-socket PATH / env GREED_HELPER_SOCKET)
  tunnel up [--socks-port N] [--no-phone] [--duration S]   hold the Full tunnel until Ctrl-C (the helper restores when this exits)
  tunnel down                           ask the helper to tear the tunnel down (idempotent)
  proxy on [--bypass a,b] [--socks-port N] [--no-phone] [--duration S]   hold the System proxy until Ctrl-C
  proxy off                             ask the helper to put the proxy settings back (idempotent)
  verify-clean [--save F | --check F | --cycle tunnel|proxy [--settle S]]   read-only before/after diff of proxy, DNS, routes, Greed keys
  lan probe [--pair] [--manual ADDR[%iface]]... [--store-dir DIR] [--allow-loopback]   discover phone candidates and probe each with the HMAC handshake
  fake-phone [--port N] [--lab on|off] [--guard] [--hotspot] [--cellular satisfied|unsatisfied] [--lan-auth] [--duration S]
  fake-usbmuxd --socket PATH --map 41080:N [--udid U] [--no-device] [--silent] [--connect-delay S]
               [--drop-after BYTES] [--connect-result N] [--control-stdin]
  fake-origin                           a loopback HTTP origin (/hello /bytes/<n> /sink) for local runs

Exit codes: 0 success or pass, 1 failure or probe fail, 2 usage or environment problem.
"""

func entry() async -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    // The forwarder, the probes and the load test hold two descriptors per connection; the shell default is 256.
    FileDescriptorLimit.raise(toward: 4096)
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
        case "helper": return try await HelperCommands.helper(ctx)
        case "tunnel": return try await HelperCommands.tunnel(ctx)
        case "proxy": return try await HelperCommands.proxy(ctx)
        case "verify-clean": return try await HelperCommands.verifyClean(ctx)
        case "lan": return try await LanCommands.lan(ctx)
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
