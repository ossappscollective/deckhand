import Foundation

/// ONC RPC v2 (RFC 5531) over TCP: message layout, replies and the record marking that frames them.
enum RPC {
    static let version: UInt32 = 2
    static let call: UInt32 = 0
    static let reply: UInt32 = 1

    enum AcceptStat: UInt32 {
        case success = 0, progUnavail, progMismatch, procUnavail, garbageArgs, systemErr
    }

    enum RejectStat: UInt32 {
        case rpcMismatch = 0, authError
    }

    enum AuthStat: UInt32 {
        case ok = 0, badCred, rejectedCred, badVerf, rejectedVerf, tooWeak
    }

    static let authNone: UInt32 = 0
    static let authSys: UInt32 = 1
    /// RFC 5531 caps the body of a credential or verifier.
    static let maxAuthBody = 400

    /// The accepted-reply header (and `body` after it) for `xid`.
    static func accepted(xid: UInt32, stat: AcceptStat, body: [UInt8] = [], mismatch: ClosedRange<UInt32>? = nil) -> [UInt8] {
        var out = XDRWriter(capacity: 32 + body.count)
        out.uint32(xid)
        out.uint32(reply)
        out.uint32(0)  // MSG_ACCEPTED
        out.uint32(authNone)  // verifier
        out.uint32(0)
        out.uint32(stat.rawValue)
        if stat == .progMismatch, let mismatch {
            out.uint32(mismatch.lowerBound)
            out.uint32(mismatch.upperBound)
        }
        var bytes = out.bytes
        bytes.append(contentsOf: body)
        return bytes
    }

    static func rpcMismatch(xid: UInt32) -> [UInt8] {
        var out = XDRWriter(capacity: 32)
        out.uint32(xid)
        out.uint32(reply)
        out.uint32(1)  // MSG_DENIED
        out.uint32(RejectStat.rpcMismatch.rawValue)
        out.uint32(2)
        out.uint32(2)
        return out.bytes
    }

    static func authError(xid: UInt32, _ stat: AuthStat) -> [UInt8] {
        var out = XDRWriter(capacity: 24)
        out.uint32(xid)
        out.uint32(reply)
        out.uint32(1)
        out.uint32(RejectStat.authError.rawValue)
        out.uint32(stat.rawValue)
        return out.bytes
    }
}

/// The credential of a call, as far as this server uses it (nothing: every client is the Mac user).
struct RPCCredential: Equatable {
    var flavor: UInt32
    var uid: UInt32 = 0
    var gid: UInt32 = 0
    var machine: String = ""
}

struct RPCCall {
    var xid: UInt32
    var program: UInt32
    var version: UInt32
    var procedure: UInt32
    var credential: RPCCredential
    /// Positioned at the arguments of the procedure.
    var arguments: XDRReader
}

enum RPCParsed {
    case call(RPCCall)
    /// The message cannot be served: this is the reply to send.
    case reply([UInt8])
    /// Not a call, or too short to name an xid: nothing to answer.
    case drop
}

enum RPCParser {
    /// Parses the header of a call and checks version and credentials, in the order of RFC 5531.
    static func parse(_ record: [UInt8]) -> RPCParsed {
        var reader = XDRReader(record)
        guard let xid = try? reader.uint32(), let type = try? reader.uint32(), type == RPC.call else { return .drop }
        guard let rpcVersion = try? reader.uint32() else { return .reply(RPC.accepted(xid: xid, stat: .garbageArgs)) }
        guard rpcVersion == RPC.version else { return .reply(RPC.rpcMismatch(xid: xid)) }
        guard let program = try? reader.uint32(), let version = try? reader.uint32(), let procedure = try? reader.uint32(),
              let credFlavor = try? reader.uint32(), let credBody = try? reader.opaque(maxLength: RPC.maxAuthBody + 1),
              (try? reader.uint32()) != nil, (try? reader.opaque(maxLength: RPC.maxAuthBody + 1)) != nil
        else { return .reply(RPC.accepted(xid: xid, stat: .garbageArgs)) }
        guard credBody.count <= RPC.maxAuthBody else { return .reply(RPC.authError(xid: xid, .badCred)) }
        var credential = RPCCredential(flavor: credFlavor)
        switch credFlavor {
        case RPC.authNone:
            break
        case RPC.authSys:
            var body = XDRReader(credBody)
            do {
                _ = try body.uint32()
                credential.machine = try body.string(maxLength: 255)
                credential.uid = try body.uint32()
                credential.gid = try body.uint32()
                let count = Int(try body.uint32())
                guard count <= 16 else { throw XDRError.tooLong }
                for _ in 0..<count { _ = try body.uint32() }
            } catch {
                return .reply(RPC.authError(xid: xid, .badCred))
            }
        default:
            return .reply(RPC.authError(xid: xid, .tooWeak))
        }
        return .call(RPCCall(xid: xid, program: program, version: version, procedure: procedure, credential: credential, arguments: reader))
    }
}

/// Reassembles RPC records from a TCP byte stream (RFC 5531 section 11): fragments with a 4 byte header whose top bit
/// marks the last one. A record or a run of fragments above the caps throws, because the stream cannot be resynchronised.
struct RecordAssembler {
    enum Failure: Error, Equatable {
        case oversized
        case tooManyFragments
    }

    let maxRecordSize: Int
    let maxFragments: Int
    private var buffer: [UInt8] = []
    private var cursor = 0
    private var current: [UInt8] = []
    private var fragments = 0

    init(maxRecordSize: Int, maxFragments: Int = 256) {
        self.maxRecordSize = maxRecordSize
        self.maxFragments = maxFragments
    }

    /// Bytes held that are not yet a whole record.
    var bufferedBytes: Int { buffer.count - cursor + current.count }

    mutating func append(_ data: UnsafeRawBufferPointer) throws -> [[UInt8]] {
        if cursor > 0, cursor == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            cursor = 0
        }
        buffer.append(contentsOf: data)
        var records: [[UInt8]] = []
        while buffer.count - cursor >= 4 {
            let header = UInt32(buffer[cursor]) << 24 | UInt32(buffer[cursor + 1]) << 16 | UInt32(buffer[cursor + 2]) << 8 | UInt32(buffer[cursor + 3])
            let last = header & 0x8000_0000 != 0
            let length = Int(header & 0x7fff_ffff)
            guard length <= maxRecordSize - current.count else { throw Failure.oversized }
            guard buffer.count - cursor - 4 >= length else { break }
            fragments += 1
            guard fragments <= maxFragments else { throw Failure.tooManyFragments }
            current.append(contentsOf: buffer[cursor + 4..<cursor + 4 + length])
            cursor += 4 + length
            if last {
                records.append(current)
                current = []
                fragments = 0
            }
        }
        if cursor > 65536 {
            buffer.removeSubrange(0..<cursor)
            cursor = 0
        }
        return records
    }

    mutating func append(_ bytes: [UInt8]) throws -> [[UInt8]] {
        try bytes.withUnsafeBytes { try append($0) }
    }

    /// `record` as one last fragment.
    static func frame(_ record: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(record.count + 4)
        let header = UInt32(record.count) | 0x8000_0000
        withUnsafeBytes(of: header.bigEndian) { out.append(contentsOf: $0) }
        out.append(contentsOf: record)
        return out
    }
}
