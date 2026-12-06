import Foundation
import dnssd

/// Queries the system resolver. All per-query state is confined to its serial queue.
final class DNSLocationProbe: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "pyp.dns-location")
    private var service: DNSServiceRef?
    private var completion: CheckedContinuation<Data?, Never>?
    private var acceptsRecord: @Sendable (Data) -> Bool = { _ in true }
    private var cancelled = false

    static func lookup() async -> NetworkLocation? {
        let nonce = String(format: "%08x", UInt32.random(in: .min ... .max))
        let hostname = "\(nonce).test.dnscheck.tools"
        let reply = await query(hostname, type: UInt16(kDNSServiceType_TXT)) { parseTXT($0) != nil }
        return reply.flatMap(parseTXT)
    }

    static func resolves(_ hostname: String) async -> Bool {
        let type = hostname.contains("-q") ? kDNSServiceType_AAAA : kDNSServiceType_A
        return await query(hostname, type: UInt16(type)) != nil
    }

    private static func query(_ hostname: String, type: UInt16,
                              acceptsRecord: @escaping @Sendable (Data) -> Bool = { _ in true }) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let query = DNSLocationProbe()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !query.cancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    query.completion = continuation
                    query.acceptsRecord = acceptsRecord
                    query.start(hostname, type: type)
                }
            }
        } onCancel: {
            queue.async {
                query.cancelled = true
                query.finish(nil)
            }
        }
    }

    private func start(_ hostname: String, type: UInt16) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        var handle: DNSServiceRef?
        let result = DNSServiceQueryRecord(&handle, 0, 0, hostname, type,
                                           UInt16(kDNSServiceClass_IN), { _, flags, _, error, _, _, _, length, bytes, _, context in
            guard let context else { return }
            let probe = Unmanaged<DNSLocationProbe>.fromOpaque(context).takeUnretainedValue()
            if error != kDNSServiceErr_NoError {
                probe.finish(nil)
            } else if flags & UInt32(kDNSServiceFlagsAdd) != 0, let bytes {
                let data = Data(bytes: bytes, count: Int(length))
                if probe.acceptsRecord(data) { probe.finish(data) }
            }
        }, context)
        guard result == kDNSServiceErr_NoError, let handle else {
            if let handle { DNSServiceRefDeallocate(handle) }
            finish(nil)
            return
        }
        service = handle
        guard DNSServiceSetDispatchQueue(handle, Self.queue) == kDNSServiceErr_NoError else {
            finish(nil)
            return
        }
        // Keep the callback context alive through both completion and timeout.
        Self.queue.asyncAfter(deadline: .now() + 4) { [self] in finish(nil) }
    }

    private func finish(_ result: Data?) {
        if let service { DNSServiceRefDeallocate(service) }
        service = nil
        completion?.resume(returning: result)
        completion = nil
    }

    static func parseTXT(_ data: Data) -> NetworkLocation? {
        var offset = data.startIndex
        while offset < data.endIndex {
            let length = Int(data[offset])
            let start = offset + 1
            let end = start + length
            guard end <= data.endIndex else { return nil }
            if let text = String(data: data[start..<end], encoding: .utf8),
               let reply = parseReply(text) { return reply }
            offset = end
        }
        return nil
    }

    private static func parseReply(_ text: String) -> NetworkLocation? {
        guard let match = text.wholeMatch(of: #/^FROM: ([0-9A-Fa-f:.]+)#\d+ \([^)]*\).* - ([A-Z]{2})$/#),
              let country = NetworkLocation.countryCode(String(match.2)) else { return nil }
        return NetworkLocation(ip: String(match.1), countryCode: country,
                               anycast: NetworkLocation.isKnownAnycast(text))
    }
}
