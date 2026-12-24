import DriveKit
import Foundation

/// nfsstat3 (RFC 1813 section 2.6).
enum NFSStat: UInt32, Error {
    case ok = 0
    case perm = 1
    case noent = 2
    case io = 5
    case nxio = 6
    case acces = 13
    case exist = 17
    case xdev = 18
    case nodev = 19
    case notdir = 20
    case isdir = 21
    case inval = 22
    case fbig = 27
    case nospc = 28
    case rofs = 30
    case mlink = 31
    case nameTooLong = 63
    case notEmpty = 66
    case dquot = 69
    case stale = 70
    case remote = 71
    case badHandle = 10001
    case notSync = 10002
    case badCookie = 10003
    case notSupp = 10004
    case tooSmall = 10005
    case serverFault = 10006
    case badType = 10007
    case jukebox = 10008
}

enum NFSProgram {
    static let nfs: UInt32 = 100003
    static let mount: UInt32 = 100005
    static let version: UInt32 = 3

    /// NFS v3 procedure numbers.
    enum Procedure: UInt32 {
        case null = 0, getattr, setattr, lookup, access, readlink, read, write, create, mkdir, symlink, mknod, remove, rmdir, rename, link
        case readdir, readdirplus, fsstat, fsinfo, pathconf, commit
    }

    static let procedureCount: UInt32 = 22
    /// Mount v3 procedures.
    enum MountProcedure: UInt32 {
        case null = 0, mnt, dump, umnt, umntall, export
    }
}

/// nfs_fh3 sizes and the other limits of the protocol.
enum NFSLimits {
    static let handleSize = 24
    static let maxHandle = 64
    static let maxName = 255
    static let maxPath = 1024
}

struct NFSTime: Equatable {
    var seconds: UInt32
    var nanoseconds: UInt32

    init(seconds: UInt32, nanoseconds: UInt32) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    init(_ date: Date) {
        let interval = date.timeIntervalSince1970
        guard interval > 0, interval < Double(UInt32.max) else {
            self.init(seconds: interval >= Double(UInt32.max) ? UInt32.max : 0, nanoseconds: 0)
            return
        }
        let whole = interval.rounded(.down)
        self.init(seconds: UInt32(whole), nanoseconds: UInt32(min(999_999_999, (interval - whole) * 1_000_000_000)))
    }

    var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000) }
}

/// fattr3, the attributes a client sees.
struct NFSAttr: Equatable {
    static let regular: UInt32 = 1
    static let directory: UInt32 = 2
    static let link: UInt32 = 5
    static let socket: UInt32 = 6

    var type: UInt32
    var mode: UInt32
    var nlink: UInt32
    var uid: UInt32
    var gid: UInt32
    var size: UInt64
    var used: UInt64
    var fsid: UInt64
    var fileid: UInt64
    var atime: NFSTime
    var mtime: NFSTime
    var ctime: NFSTime

    var wcc: WccAttr { WccAttr(size: size, mtime: mtime, ctime: ctime) }
}

/// wcc_attr: what a client compares to know nobody else changed the object.
struct WccAttr: Equatable {
    var size: UInt64
    var mtime: NFSTime
    var ctime: NFSTime
}

extension XDRWriter {
    mutating func nfsTime(_ time: NFSTime) {
        uint32(time.seconds)
        uint32(time.nanoseconds)
    }

    mutating func fattr(_ attr: NFSAttr) {
        uint32(attr.type)
        uint32(attr.mode)
        uint32(attr.nlink)
        uint32(attr.uid)
        uint32(attr.gid)
        uint64(attr.size)
        uint64(attr.used)
        uint32(0)  // rdev
        uint32(0)
        uint64(attr.fsid)
        uint64(attr.fileid)
        nfsTime(attr.atime)
        nfsTime(attr.mtime)
        nfsTime(attr.ctime)
    }

    mutating func postOpAttr(_ attr: NFSAttr?) {
        if let attr {
            bool(true)
            fattr(attr)
        } else {
            bool(false)
        }
    }

    mutating func preOpAttr(_ attr: WccAttr?) {
        if let attr {
            bool(true)
            uint64(attr.size)
            nfsTime(attr.mtime)
            nfsTime(attr.ctime)
        } else {
            bool(false)
        }
    }

    mutating func wccData(pre: WccAttr?, post: NFSAttr?) {
        preOpAttr(pre)
        postOpAttr(post)
    }

    mutating func fileHandle(_ handle: [UInt8]) {
        opaque(handle)
    }

    mutating func postOpHandle(_ handle: [UInt8]?) {
        if let handle {
            bool(true)
            fileHandle(handle)
        } else {
            bool(false)
        }
    }
}

extension XDRReader {
    mutating func nfsTime() throws -> NFSTime {
        NFSTime(seconds: try uint32(), nanoseconds: try uint32())
    }

    mutating func fileHandle() throws -> [UInt8] {
        try opaque(maxLength: NFSLimits.maxHandle)
    }

    mutating func filename() throws -> String {
        let raw = try opaque(maxLength: NFSLimits.maxPath)
        guard let name = String(utf8Bytes: raw) else { throw XDRError.invalid }
        return name
    }
}

/// sattr3: which attributes a client wants set.
struct SetAttributes: Equatable {
    enum TimeSetting: Equatable {
        case unchanged
        case server
        case client(NFSTime)
    }

    var mode: UInt32?
    var uid: UInt32?
    var gid: UInt32?
    var size: UInt64?
    var atime: TimeSetting = .unchanged
    var mtime: TimeSetting = .unchanged

    static func decode(_ reader: inout XDRReader) throws -> SetAttributes {
        var out = SetAttributes()
        if try reader.bool() { out.mode = try reader.uint32() }
        if try reader.bool() { out.uid = try reader.uint32() }
        if try reader.bool() { out.gid = try reader.uint32() }
        if try reader.bool() { out.size = try reader.uint64() }
        out.atime = try decodeTime(&reader)
        out.mtime = try decodeTime(&reader)
        return out
    }

    private static func decodeTime(_ reader: inout XDRReader) throws -> TimeSetting {
        switch try reader.uint32() {
        case 0: return .unchanged
        case 1: return .server
        case 2: return .client(try reader.nfsTime())
        default: throw XDRError.invalid
        }
    }
}

/// How a `DeviceFileSystem` (or local disk) failure shows to an NFS client.
func nfsStatus(for error: Error) -> NFSStat {
    switch error {
    case let error as NFSStat:
        return error
    case let error as DeviceFileSystemError:
        switch error {
        case .notFound: return .noent
        case .alreadyExists: return .exist
        case .notEmpty: return .notEmpty
        case .notADirectory: return .notdir
        case .isADirectory: return .isdir
        case .permissionDenied: return .acces
        case .noSpace: return .nospc
        case .deviceGone, .failed: return .io
        }
    case let error as POSIXError:
        switch error.code {
        case .ENOSPC: return .nospc
        case .EDQUOT: return .dquot
        case .EFBIG: return .fbig
        case .EACCES, .EPERM: return .acces
        case .ENOENT: return .noent
        default: return .io
        }
    default:
        return .io
    }
}
