import Darwin
import Foundation
import PhoneLink
import ProxyCore

let usage = """
  usage: nothering [--via auto|usb|hotspot] [--port 11080] [--host <phone address>] [--system-proxy]

  Forwards 127.0.0.1:<port> to the Nothering proxy on the iPhone.
    --via           link to the iPhone (auto tries USB first, then hotspot)
    --host          phone address for the hotspot link (default: the Mac's default gateway)
    --system-proxy  point macOS's SOCKS proxy at the forwarder while running
  If nothering is killed without cleanup, reset with:
    networksetup -setsocksfirewallproxystate <service> off   (for each service)
  """

setvbuf(stdout, nil, _IOLBF, 0)

var via = "auto"
var port: UInt16 = 11080
var host: String?
var useSystemProxy = false

var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
  switch argument {
  case "--via": via = arguments.next() ?? via
  case "--port": port = arguments.next().flatMap(UInt16.init) ?? port
  case "--host": host = arguments.next()
  case "--system-proxy": useSystemProxy = true
  default:
    print(usage)
    exit(argument == "--help" || argument == "-h" ? 0 : 64)
  }
}

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("nothering: \(message)\n".utf8))
  exit(1)
}

let remotePort: UInt16 = 11080
let connectUpstream: () throws -> Int32

if via == "usb" || (via == "auto" && host == nil), let deviceID = try? USBMux.findDevice(answeringOn: remotePort).deviceID {
  via = "usb"
  connectUpstream = { try USBMux.connect(deviceID: deviceID, port: remotePort) }
} else if via == "usb" {
  fail("no iPhone connected over USB")
} else {
  via = "hotspot"
  guard let phone = host ?? PhoneRoute.hotspotGateway() else {
    fail("no hotspot gateway; is the Mac joined to the iPhone's hotspot?")
  }
  connectUpstream = { try TCP.connect(host: phone, port: remotePort) }
}

do {
  Darwin.close(try connectUpstream())
} catch {
  fail("cannot reach Nothering on the iPhone via \(via): \(error.localizedDescription)")
}

let forwarder = LocalForwarder(port: port, connectUpstream: connectUpstream)
do {
  port = try forwarder.start()
} catch {
  fail("cannot listen on 127.0.0.1:\(port): \(error.localizedDescription)")
}
print("nothering: 127.0.0.1:\(port) -> iPhone via \(via)")

var systemProxy: SystemProxy?

// Installed before the system proxy is touched: a signal must not end the process while services
// point at the forwarder. The proxy is enabled on the same serial queue, so a signal during that
// waits until it is done. The main queue wouldn't do: waiting for a Process runs its handlers.
let signalQueue = DispatchQueue(label: "app.nothering.signals")
let signalNumbers = [SIGINT, SIGTERM, SIGHUP]
let signalsRegistered = DispatchGroup()
var signalSources: [DispatchSourceSignal] = []
for signalNumber in signalNumbers {
  let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: signalQueue)
  source.setEventHandler {
    let failures = systemProxy?.restore() ?? []
    forwarder.stop()
    let restored = systemProxy != nil && failures.isEmpty
    print("\nnothering: stopped\(restored ? ", system proxy restored" : "")")
    if !failures.isEmpty {
      fail("cannot restore system proxy:\n\(failures.joined(separator: "\n"))")
    }
    exit(0)
  }
  signalsRegistered.enter()
  source.setRegistrationHandler { signalsRegistered.leave() }
  source.resume()
  signalSources.append(source)
}
// The default action stays until the sources are registered, or a signal in between would be lost.
// Ending the process is still safe here, since nothing has been changed yet.
signalsRegistered.wait()
for signalNumber in signalNumbers {
  signal(signalNumber, SIG_IGN)
}
// Ctrl-C also ends a program our output is piped to, and the next print must not kill us.
signal(SIGPIPE, SIG_IGN)

if useSystemProxy {
  signalQueue.sync {
    do {
      let proxy = try SystemProxy()
      try proxy.enable(port: port)
      systemProxy = proxy
      print("nothering: system SOCKS proxy enabled on \(proxy.services.joined(separator: ", "))")
    } catch {
      fail("cannot set system proxy: \(error.localizedDescription)")
    }
  }
}

// iOS drops idle hotspot clients while the phone is locked, and the phone's app stops its proxy
// once no client has connected for a while; periodic connects keep both alive.
let keepalive = DispatchSource.makeTimerSource(queue: .global())
keepalive.schedule(deadline: .now() + 10, repeating: 10)
keepalive.setEventHandler {
  do {
    Darwin.close(try connectUpstream())
  } catch {
    FileHandle.standardError.write(Data("nothering: keepalive failed: \(error.localizedDescription)\n".utf8))
  }
}
keepalive.resume()

dispatchMain()
