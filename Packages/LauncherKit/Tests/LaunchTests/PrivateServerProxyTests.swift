// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Network
import Testing
@testable import Launch

private let routing = SessionProxyRouting.starRailPrivateServer(targetHost: "127.0.0.1", targetPort: 21000)

@Suite(.timeLimit(.minutes(1))) struct PrivateServerProxyTests {
    @Test func factoryNormalizesAndMatchesOnlyRedirectDomains() {
        #expect(routing.targetHost == "127.0.0.1" && routing.targetPort == 21000)
        #expect(routing.redirectHosts.isEmpty && routing.blockConnectOnRedirectDomains)
        #expect(routing.redirectSuffixes == ["starrails.com", "bhsr.com", "hoyoverse.com", "mihoyo.com"])
        #expect(routing.passthroughHosts == ["autopatchos.starrails.com", "autopatchcn.bhsr.com"])
        for host in ["starrails.com", "globaldp-prod-os01.starrails.com", "a.b.hoyoverse.com", "mihoyo.com", "x.bhsr.com"] {
            #expect(routing.matchesRedirectDomain(host), "\(host)")
        }
        for host in ["127.0.0.1", "autopatchos.starrails.com", "autopatchcn.bhsr.com", "notstarrails.com",
                     "starrails.com.example.test", "hoyolab.com", "example.test"] {
            #expect(!routing.matchesRedirectDomain(host), "\(host)")
        }
    }

    @Test func customRoutingNormalizesHostsSuffixesAndHostHeader() {
        let custom = SessionProxyRouting(targetHost: "PS.Example.Test.", targetPort: 80, redirectHosts: ["Exact.Test."],
            redirectSuffixes: [".Suffix.Test", ""], passthroughHosts: ["Keep.Suffix.Test"])
        #expect(custom.targetHost == "ps.example.test" && custom.targetHostHeader == "ps.example.test")
        #expect(custom.redirectSuffixes == ["suffix.test"])
        #expect(custom.matchesRedirectDomain("exact.test") && !custom.matchesRedirectDomain("sub.exact.test"))
        #expect(custom.matchesRedirectDomain("a.suffix.test") && !custom.matchesRedirectDomain("keep.suffix.test"))
        #expect(routing.targetHostHeader == "127.0.0.1:21000")
        #expect(SessionProxyRouting(targetHost: "[::1]", targetPort: 21000).targetHostHeader == "[::1]:21000")
        #expect(SessionProxyRouting(targetHost: "::1", targetPort: 80).targetHostHeader == "[::1]")
    }

    @Test func plainHTTPIsRedirectedWithPathQueryAndRewrittenHost() async throws {
        let heads = ProxyTestBox<[String]>([])
        try await withRoutedProxy(origin: { peer in
            let head = try await peer.head(); heads.withLock { $0.append(head) }
            try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("GET http://globaldp-prod-os01.starrails.com/query_dispatch?version=OSPRODWin3.0.0&seed=a%20b HTTP/1.1\r\n"
                + "Host: globaldp-prod-os01.starrails.com\r\nUser-Agent: UnityPlayer\r\n\r\n")
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            #expect(try await client.exactly(2) == Data("ok".utf8))
            #expect(heads.withLock { $0 } == ["GET /query_dispatch?version=OSPRODWin3.0.0&seed=a%20b HTTP/1.1\r\n"
                + "User-Agent: UnityPlayer\r\nHost: 127.0.0.1:21000\r\nConnection: close\r\n\r\n"])
            #expect(connected.withLock { $0 } == ["127.0.0.1:21000"])
            #expect(logs.withLock { $0 } == ["globaldp-prod-os01.starrails.com:80 redirect"])
        }
    }

    @Test func headStaysHeadAndPostBodyIsRelayedAcrossPersistentRequests() async throws {
        let heads = ProxyTestBox<[String]>([]), bodies = ProxyTestBox<[Data]>([])
        let payload = Data([0, 13, 10, 255])
        try await withRoutedProxy(origin: { peer in
            let head = try await peer.head(); heads.withLock { $0.append(head) }
            if head.hasPrefix("POST") {
                let body = try await peer.exactly(payload.count); bodies.withLock { $0.append(body) }
                try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
            } else {
                try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 123\r\n\r\n")
            }
        }) { proxy, connected, _ in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("HEAD http://api.mihoyo.com/probe HTTP/1.1\r\n\r\n")
            #expect(try await client.head().contains("Content-Length: 123"))
            try await client.send(Data("POST http://hkrpg-sdk.hoyoverse.com/login HTTP/1.1\r\nContent-Length: 4\r\n\r\n".utf8) + payload)
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            #expect(try await client.exactly(2) == Data("ok".utf8))
            #expect(heads.withLock { $0 } == [
                "HEAD /probe HTTP/1.1\r\nHost: 127.0.0.1:21000\r\nConnection: close\r\n\r\n",
                "POST /login HTTP/1.1\r\nContent-Length: 4\r\nHost: 127.0.0.1:21000\r\nConnection: close\r\n\r\n",
            ])
            #expect(bodies.withLock { $0 } == [payload])
            #expect(connected.withLock { $0 } == ["127.0.0.1:21000", "127.0.0.1:21000"])
        }
    }

    @Test(arguments: ["globaldp-prod-os01.starrails.com", "starrails.com", "api.hoyoverse.com", "SDK.MiHoYo.com.",
                      "cndispatch.bhsr.com"])
    func connectToRedirectDomainFailsClosed(host: String) async throws {
        try await withRoutedProxy(origin: { _ in Issue.record("Refused tunnel reached an upstream") }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("CONNECT \(host):443 HTTP/1.1\r\n\r\n")
            #expect(String(decoding: try await client.all(), as: UTF8.self).hasPrefix("HTTP/1.1 403"))
            #expect(connected.withLock { $0 }.isEmpty)
            let normalized = SessionProxy.normalize(host: host)
            #expect(logs.withLock { $0 } == ["\(normalized):443 block"])
        }
    }

    @Test func passthroughHostsKeepTheirOwnUpstreamAndHost() async throws {
        let heads = ProxyTestBox<[String]>([])
        try await withRoutedProxy(origin: { peer in
            let head = try await peer.head(); heads.withLock { $0.append(head) }
            try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("GET http://autopatchcn.bhsr.com/file HTTP/1.1\r\n\r\n")
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            let tunnel = try await ProxyTestPeer.connect(proxy.port); defer { tunnel.cancel() }
            try await tunnel.send("CONNECT autopatchos.starrails.com:443 HTTP/1.1\r\n\r\n")
            #expect(try await tunnel.head().hasPrefix("HTTP/1.1 200"))
            #expect(heads.withLock { $0 } == ["GET /file HTTP/1.1\r\nHost: autopatchcn.bhsr.com:80\r\nConnection: close\r\n\r\n"])
            #expect(connected.withLock { $0 } == ["autopatchcn.bhsr.com:80", "autopatchos.starrails.com:443"])
            #expect(logs.withLock { $0 } == ["autopatchcn.bhsr.com:80 allow", "autopatchos.starrails.com:443 allow"])
        }
    }

    @Test func trafficToTheTargetIsNeverBlockedOrRewritten() async throws {
        let heads = ProxyTestBox<[String]>([])
        try await withRoutedProxy(blocked: ["127.0.0.1"], origin: { peer in
            let head = try await peer.head(); heads.withLock { $0.append(head) }
            try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("GET http://127.0.0.1:21000/x HTTP/1.1\r\n\r\n")
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            let tunnel = try await ProxyTestPeer.connect(proxy.port); defer { tunnel.cancel() }
            try await tunnel.send("CONNECT 127.0.0.1:21000 HTTP/1.1\r\n\r\n")
            #expect(try await tunnel.head().hasPrefix("HTTP/1.1 200"))
            // Another port on the same host is ordinary traffic, so the block list still applies.
            let other = try await ProxyTestPeer.connect(proxy.port); defer { other.cancel() }
            try await other.send("CONNECT 127.0.0.1:22000 HTTP/1.1\r\n\r\n")
            #expect(try await other.head().hasPrefix("HTTP/1.1 403"))
            #expect(heads.withLock { $0 } == ["GET /x HTTP/1.1\r\nHost: 127.0.0.1:21000\r\nConnection: close\r\n\r\n"])
            #expect(connected.withLock { $0 } == ["127.0.0.1:21000", "127.0.0.1:21000"])
            #expect(logs.withLock { $0 } == ["127.0.0.1:21000 allow", "127.0.0.1:21000 allow", "127.0.0.1:22000 block"])
        }
    }

    @Test func otherDomainsStillFollowTheBlockList() async throws {
        try await withRoutedProxy(blocked: ["blocked.test"], origin: { _ in }) { proxy, connected, logs in
            let lookalike = try await ProxyTestPeer.connect(proxy.port); defer { lookalike.cancel() }
            try await lookalike.send("CONNECT notstarrails.com:443 HTTP/1.1\r\n\r\n")
            #expect(try await lookalike.head().hasPrefix("HTTP/1.1 200"))
            let blocked = try await ProxyTestPeer.connect(proxy.port); defer { blocked.cancel() }
            try await blocked.send("GET http://blocked.test/x HTTP/1.1\r\n\r\n")
            #expect(String(decoding: try await blocked.all(), as: UTF8.self).hasPrefix("HTTP/1.1 403"))
            #expect(connected.withLock { $0 } == ["notstarrails.com:443"])
            #expect(logs.withLock { $0 } == ["notstarrails.com:443 allow", "blocked.test:80 block"])
        }
    }

    @Test func aPublisherTargetCannotOpenATunnelToItself() async throws {
        // Endpoint parsing refuses this; direct construction must still fail closed.
        let official = SessionProxyRouting.starRailPrivateServer(targetHost: "dispatch.starrails.com", targetPort: 443)
        #expect(official.matchesRedirectDomain("dispatch.starrails.com"))
        try await withRoutedProxy(routing: official, origin: { _ in Issue.record("Refused tunnel reached an upstream") }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("CONNECT dispatch.starrails.com:443 HTTP/1.1\r\n\r\n")
            #expect(String(decoding: try await client.all(), as: UTF8.self).hasPrefix("HTTP/1.1 403"))
            #expect(connected.withLock { $0 }.isEmpty)
            #expect(logs.withLock { $0 } == ["dispatch.starrails.com:443 block"])
        }
    }

    @Test func httpsDispatchIsReachedOverTLS() async throws {
        let secure = SessionProxyRouting.starRailPrivateServer(targetHost: "ps.example.test", targetPort: 443, targetUseTLS: true)
        #expect(secure.targetHostHeader == "ps.example.test")
        #expect(SessionProxyRouting(targetHost: "ps.example.test", targetPort: 8443, targetUseTLS: true).targetHostHeader
            == "ps.example.test:8443")
        let heads = ProxyTestBox<[String]>([])
        try await withRoutedProxy(routing: secure, origin: { peer in
            let head = try await peer.head(); heads.withLock { $0.append(head) }
            try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("GET http://globaldp-prod-os01.starrails.com/query_dispatch HTTP/1.1\r\n\r\n")
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            #expect(try await client.exactly(2) == Data("ok".utf8))
            #expect(heads.withLock { $0 } == ["GET /query_dispatch HTTP/1.1\r\nHost: ps.example.test\r\nConnection: close\r\n\r\n"])
            // Only the TLS connector was asked for the dispatch upstream.
            #expect(connected.withLock { $0 } == ["tls ps.example.test:443"])
            #expect(logs.withLock { $0 } == ["globaldp-prod-os01.starrails.com:80 redirect"])
        }
    }

    @Test func connectBlockingCanBeTurnedOff() async throws {
        let open = SessionProxyRouting(targetHost: "127.0.0.1", targetPort: 21000, redirectSuffixes: ["starrails.com"],
            blockConnectOnRedirectDomains: false)
        try await withRoutedProxy(routing: open, origin: { _ in }) { proxy, connected, _ in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("CONNECT api.starrails.com:443 HTTP/1.1\r\n\r\n")
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            #expect(connected.withLock { $0 } == ["api.starrails.com:443"])
        }
    }

    @Test func withoutRoutingNothingIsRedirectedOrRefused() async throws {
        let heads = ProxyTestBox<[String]>([])
        try await withRoutedProxy(routing: nil, blocked: ["blocked.test"], origin: { peer in
            let head = try await peer.head(); heads.withLock { $0.append(head) }
            if !head.isEmpty { try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") }
        }) { proxy, connected, logs in
            let client = try await ProxyTestPeer.connect(proxy.port); defer { client.cancel() }
            try await client.send("GET http://globaldp-prod-os01.starrails.com/x HTTP/1.1\r\n\r\n")
            #expect(try await client.head().hasPrefix("HTTP/1.1 200"))
            let tunnel = try await ProxyTestPeer.connect(proxy.port); defer { tunnel.cancel() }
            try await tunnel.send("CONNECT api.hoyoverse.com:443 HTTP/1.1\r\n\r\n")
            #expect(try await tunnel.head().hasPrefix("HTTP/1.1 200"))
            let blocked = try await ProxyTestPeer.connect(proxy.port); defer { blocked.cancel() }
            try await blocked.send("CONNECT blocked.test:443 HTTP/1.1\r\n\r\n")
            #expect(try await blocked.head().hasPrefix("HTTP/1.1 403"))
            #expect(heads.withLock { $0.first } == "GET /x HTTP/1.1\r\nHost: globaldp-prod-os01.starrails.com:80\r\nConnection: close\r\n\r\n")
            #expect(connected.withLock { $0 } == ["globaldp-prod-os01.starrails.com:80", "api.hoyoverse.com:443"])
            #expect(logs.withLock { $0 } == ["globaldp-prod-os01.starrails.com:80 allow", "api.hoyoverse.com:443 allow",
                "blocked.test:443 block"])
        }
    }
}

/// Every upstream the proxy asks for is recorded, then served by one loopback origin.
private func withRoutedProxy(routing selected: SessionProxyRouting? = routing, blocked: [String] = [],
    origin handle: @escaping @Sendable (ProxyTestPeer) async throws -> Void,
    _ body: (SessionProxy, ProxyTestBox<[String]>, ProxyTestBox<[String]>) async throws -> Void) async throws {
    let origin = try await ProxyTestOrigin.start(handle)
    let connected = ProxyTestBox<[String]>([]), logs = ProxyTestBox<[String]>([])
    var options = SessionProxyOptions()
    options.connector = { host, port in
        connected.withLock { $0.append("\(host):\(port)") }
        return NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: origin.port)!, using: .tcp)
    }
    // The loopback origin speaks plain TCP; the label proves which connector was chosen.
    options.tlsConnector = { host, port in
        connected.withLock { $0.append("tls \(host):\(port)") }
        return NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: origin.port)!, using: .tcp)
    }
    let proxy = try await SessionProxy.start(blockedHosts: blocked, routing: selected,
        log: { line in logs.withLock { $0.append(line) } }, options: options)
    do { try await body(proxy, connected, logs) }
    catch { await proxy.stop(); await origin.stop(); throw error }
    await proxy.stop(); await origin.stop()
}
