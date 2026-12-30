import Foundation

// One entry per board in the switcher, whatever addresses it answers on (PeerFleet.merged).
// `run.sh --scan` also sweeps the real network and prints what the switcher would list.

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print((ok ? "PASS: " : "FAIL: ") + name)
    if !ok { failures += 1 }
}
func hit(_ host: String, port: Int = 8080, machine: String? = nil, tailnet: Bool = false,
         lan: String? = nil, ids: Set<String> = [], isSelf: Bool = false) -> PeerFleet.Hit {
    PeerFleet.Hit(peer: Peer(host: host, port: port, user: "u", terminals: 1, working: 0,
                             isSelf: isSelf, machine: machine),
                  tailnet: tailnet, lan: lan, ids: ids)
}

@MainActor func run() async {
    let air = PeerFleet.merged([hit("100.64.0.6", machine: "air", tailnet: true, lan: "192.168.1.6"),
                                hit("192.168.1.6", machine: "air", lan: "192.168.1.6")])
    check("on the LAN and the tailnet: one entry, at the LAN address, the other kept",
          air.count == 1 && air[0].host == "192.168.1.6" && air[0].also == ["100.64.0.6"])
    check("the tooltip names both addresses",
          air[0].addresses == "http://192.168.1.6:8080 (100.64.0.6)")
    check("reachable over the tailnet only: listed there",
          PeerFleet.merged([hit("100.1.1.1", machine: "x", tailnet: true)]).map(\.host) == ["100.1.1.1"])
    let two = PeerFleet.merged([hit("192.168.1.20", machine: "x", lan: "192.168.1.30"),
                                hit("192.168.1.30", machine: "x", lan: "192.168.1.30")])
    check("Wi-Fi and Ethernet: one entry, at the address the machine names",
          two.count == 1 && two[0].host == "192.168.1.30")
    check("two accounts on one Mac stay two", PeerFleet.merged([
        hit("192.168.1.6", machine: "a"), hit("192.168.1.6", port: 8081, machine: "b")]).count == 2)
    check("two instances of one account stay two", PeerFleet.merged([
        hit("192.168.1.6", machine: "a"), hit("192.168.1.6", port: 8081, machine: "a")]).count == 2)
    check("two machines stay two", PeerFleet.merged([
        hit("192.168.1.6", machine: "a"), hit("192.168.1.7", machine: "b")]).count == 2)
    check("an older FleetView with no id: the same board by its contents", PeerFleet.merged([
        hit("100.1.1.1", tailnet: true, ids: ["p", "t"]), hit("192.168.1.9", ids: ["t", "p"])])
        .map(\.host) == ["192.168.1.9"])
    check("older ones that only share some of their contents stay two", PeerFleet.merged([
        hit("192.168.1.8", ids: ["p", "t"]), hit("192.168.1.9", ids: ["p", "t", "u"])]).count == 2)
    check("older ones with empty boards stay two", PeerFleet.merged([
        hit("192.168.1.8"), hit("192.168.1.9")]).count == 2)
    check("this Mac is itself on every address", PeerFleet.merged([
        hit("192.168.1.4", machine: "me", isSelf: true),
        hit("100.64.0.4", machine: "me", tailnet: true, isSelf: true)]).filter { !$0.isSelf }.isEmpty)

    let onTailnet = PeerFleet.merged([hit("100.64.0.6", machine: "air", tailnet: true)])[0]
    check("a selection made at the tailnet address is found again at the LAN one", air[0].sameBoard(as: onTailnet))
    let other = PeerFleet.merged([hit("192.168.1.6", machine: "mini")])[0]
    check("another machine that took over the address is not the one selected", !other.sameBoard(as: air[0]))

    if CommandLine.arguments.contains("--scan") {
        for p in await PeerFleet().scan() {
            print("\(p.isSelf ? "this Mac" : "peer    ")  \(p.label)  \(p.addresses)  \(p.terminals) terminals")
        }
    }
}
await run()
print(failures == 0 ? "all peer checks passed" : "\(failures) peer checks failed")
exit(failures == 0 ? 0 : 1)
