# Finding servers

List the SMB servers on the local network, so that nobody has to type an
address.

## Overview

```swift
for await found in SMBServerBrowser().results {
    show(found.servers)
    if let refusal = found.refusal {
        show(refusal)
    }
}
```

Each element is the whole list, one entry for each machine, sorted by name. A
new one comes when something changes. The loop does not end by itself: leave it,
or cancel its task, and the search stops.

``SMBServerBrowser/Found/refusal`` is set when the system will not let the app
browse and nothing was found otherwise, usually because the person has refused
access to the local network.

## Connect to what was found

```swift
let client = SMBClient(host: server.host, port: server.port ?? 445, credentials: credentials)
```

Show ``SMBServer/name`` and connect to ``SMBServer/host``. Do not store
``SMBServer/id``; it is only good within one search. Finding a server signs in
nowhere.

## What the search sends

- It browses Bonjour for `_smb._tcp`, and connects to each service it finds to
  learn its address.
- Many servers, Windows among them, announce nothing. For those it **tries to
  connect to port 445 of every other address of the local subnet**, a /22 at
  most and otherwise the /24 around the device. It asks those that answer for
  their NetBIOS name, over UDP port 137. It does this at once and then every
  three minutes.

Where probing a network is not welcome, turn the second part off:

```swift
let browser = SMBServerBrowser(scansSubnet: false)
```

## What the app has to declare

`NSLocalNetworkUsageDescription`, and `_smb._tcp` under `NSBonjourServices`, in
the `Info.plist`. Without them the system refuses. A sandboxed macOS app also
needs the outgoing network connections entitlement,
`com.apple.security.network.client`.
