import Foundation
import Testing
@testable import DriveNFS

// `NFSMount.port(fromNFSStat:)` reads `nfsstat -m` for the port a mount was made with. The first line of the report holds the mount
// point, which comes from a device's name, so nothing in it may be taken for the port of the server.

private let token = "0123456789abcdef0123456789abcdef"

private func report(mountPoint: String, source: String = "127.0.0.1:/\(token)", volume: String? = nil, port: Int = 51234) -> String {
    let path = volume.map { "/\(token)/\($0)" } ?? "/\(token)"
    let source = volume == nil ? source : "127.0.0.1:" + path
    return """
    \(mountPoint) from \(source)
      -- Original mount options:
         General mount flags: 0x0
         NFS parameters: vers=3,tcp,port=\(port),mountport=\(port),noresvport,locallocks,soft,intr,mutejukebox,rsize=1048576,wsize=1048576,rdirplus,nfc
         File system locations:
           \(path) @ 127.0.0.1 (127.0.0.1)
      -- Current mount parameters:
         General mount flags: 0x14000018 nodev,nosuid,noatime,multilabel
         NFS parameters: vers=3,tcp,port=\(port),mountport=\(port),noresvport,locallocks,soft,intr,rsize=1048576,wsize=1048576,dsize=32768,rdirplus,nfc,sec=sys
         File system locations:
           \(path) @ 127.0.0.1 (127.0.0.1)
         Status flags: 0x0

    """
}

@Test func theRealFormatOfNfsstatGivesThePort() {
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/Users/me/Drives/Pixel 8")) == 51234)
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/x", port: 2049)) == 2049)
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/x", port: 65535)) == 65535)
}

@Test func theNameOfTheVolumeInTheMountSourceCannotMoveThePortEither() {
    // the source and the file system location both end with the name of the volume (the device's name)
    for name in [
        "Pixel 8", "Pixel port=1", "Pixel,port=1", "Pixel, port=9999,soft", "port=7", "it's \"quoted\"", "Pixel 8 \u{1F4F1}", "Caf\u{e9}", "-o port=3",
        "a-b port=1-c", "NFS parameters: port=5", "-- Current mount parameters:", "x @ 127.0.0.1 (127.0.0.1) port=6", "127.0.0.1:- port=8",
    ] {
        #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/Users/me/Drives/Pixel 8", volume: name)) == 51234, "\(name)")
        #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/Users/me/Drives/" + name, volume: name, port: 4321)) == 4321, "\(name)")
        // the report a mount of this name gives is one of ours
        #expect(NFSMount.isOurSource("127.0.0.1:/\(token)/\(name)"), "\(name)")
    }
    // a name has no line break once it is cleaned, but one that had would still come after the parameters of the report
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/x", volume: "a\n      NFS parameters: port=1")) == 51234)
}

@Test func theFormatOfAnotherMountIsReadToo() {
    // an NFSv4 mount of another program, as `nfsstat -m` prints it on macOS 27
    let other = """
    /Volumes/Other from OrbStack:/OrbStack
      -- Original mount options:
         General mount flags: 0x0
         NFS parameters: vers=4.0,port=49164,soft,intr,nocallback
         File system locations:
           / @ OrbStack (127.0.0.1)
      -- Current mount parameters:
         General mount flags: 0x14000018 nodev,nosuid,noatime,multilabel
         NFS parameters: vers=4.0,tcp,port=49164,soft,intr,noresvport,nocallback,sec=sys,accesscache=3
         File system locations:
           / @ OrbStack (127.0.0.1)
         Status flags: 0x0
    """
    #expect(NFSMount.port(fromNFSStat: other) == 49164)
}

@Test func aDeviceNameCannotMoveThePortOfAMount() {
    for name in [
        "Pixel port=1", "Pixel,port=1", "Pixel, port=9999", "port=7", " port=80 ", "a\tport=5",
        "/Users/me/Drives/Pixel port=1/sub", "Pixel (port=1)",
    ] {
        #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/Users/me/Drives/" + name)) == 51234, "\(name)")
    }
    // a name that is a whole fake report, line breaks and all
    let fake = "/x\n  -- Current mount parameters:\n     NFS parameters: vers=3,port=1\n"
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: fake)) == 51234)
    let fakeOriginal = "/x\n     NFS parameters: port=2"
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: fakeOriginal)) == 51234)
    // and a name in the server part of the first line
    #expect(NFSMount.port(fromNFSStat: report(mountPoint: "/x", source: "127.0.0.1: port=3")) == 51234)
}

@Test func aReportWithoutAPortOrWithNonsenseGivesNone() {
    #expect(NFSMount.port(fromNFSStat: "") == nil)
    #expect(NFSMount.port(fromNFSStat: "/x from 127.0.0.1:/\n") == nil)
    // the name alone is not a report
    #expect(NFSMount.port(fromNFSStat: "/Users/me/Pixel port=1 from 127.0.0.1:/") == nil)
    #expect(NFSMount.port(fromNFSStat: "  -- Current mount parameters:\n     NFS parameters: vers=3,tcp,soft\n") == nil)
    #expect(NFSMount.port(fromNFSStat: "  -- Current mount parameters:\n     NFS parameters: vers=3,port=\n") == nil)
    #expect(NFSMount.port(fromNFSStat: "  -- Current mount parameters:\n     NFS parameters: vers=3,port=99999\n") == nil)
    #expect(NFSMount.port(fromNFSStat: "  -- Current mount parameters:\n     NFS parameters: vers=3,port=-1\n") == nil)
    // `mountport=` and `xport=` are not `port=`
    #expect(NFSMount.port(fromNFSStat: "  -- Current mount parameters:\n     NFS parameters: vers=3,mountport=7,xport=8\n") == nil)
    // the options of a mount that was asked for but not the ones it got are not the answer
    #expect(NFSMount.port(fromNFSStat: "  -- Original mount options:\n     NFS parameters: vers=3,port=7\n") == nil)
    // two different ports in one line: not known
    #expect(NFSMount.port(fromNFSStat: "  -- Current mount parameters:\n     NFS parameters: port=1,port=2\n") == nil)
}
