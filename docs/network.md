# Talking to Folding@home

`FahNet.swift` follows the protocol of the desktop client, version 8.5 (`Unit.cpp` in
[fah-client-bastet](https://github.com/FoldingAtHome/fah-client-bastet)). Each request is JSON over HTTPS.

| Step | Request | Answer |
| --- | --- | --- |
| Assign | `POST https://assignN.foldingathome.org/api/assign`: who asks, with what hardware | A signed assignment: project, core package with its SHA-256, work server, deadline, credit |
| Download | `POST https://<work server>/api/assign`: the assignment | The unit's data, and which run, clone and generation it is |
| Return | `POST https://<work server>/api/results`: all of that, with the results. If the work server can't be reached: a collection server | Whether it was credited |
| Give back | The same with the status `dumped`, without results | |

## Identity and signatures

Each installation makes an RSA key of 4096 bits (`Identity.swift`). The SHA-256 of its modulus is the machine's Folding@home
ID, and the key signs each request and each result. The signature covers the text of the JSON, so `FJSON.swift` writes it
exactly as the desktop client's library does, including the order of the keys. `HTTP.swift` sends the same headers in the same
order.

The private key stays in the app's own folder on the device. It is never shown or logged.

## What the app says about itself

A client reports one operating system and one type of processor with each request, and the servers choose the core by that.
There is no core for iOS. So the app has two identities, each with a key of its own, and to Folding@home they are two
machines of the same user:

| | CPU units | GPU units |
| --- | --- | --- |
| Operating system | macOS, with the version number of the device's iOS | Windows |
| Processor | arm64, Apple | x86-64, Intel, with 0 cores for CPU work |
| GPU | none | Intel Arc Pro B50, with OpenCL 3.0 |
| Cores that come of it | a8, a9 for macOS | 27, 28 for Windows |

This describes the software that calculates, not the device. Before you hand out builds of this app, talk to Folding@home:
[their rules](https://foldingathome.org/faq/rules) ask not to redistribute modified clients that misrepresent themselves to
the assignment server.

## Which core a work unit needs

The assignment names the exact core package. The desktop client downloads it. The app can't, because iOS runs only what was
signed with it. So it compares the package's SHA-256, or its version and address if there is none, with the cores in the
build. If they differ, the unit is dumped immediately, for another client to take. Settings > Cores shows which core versions
Folding@home servers assigned last.

## Size of the CPU units

The servers choose CPU units by the number of processor cores only. Some projects with very long units are reserved for
machines with 6 cores or more, and an iPhone that folds only at night doesn't complete these in time. With "Ask for smaller
CPU units", the app reports 4 cores. It still folds with all of them.

## When requests are made

- Nothing is requested or sent by itself until you turn on "Automatically request new WUs" or "Automatically submit
  completed WUs". Both are off at first.
- The app holds one CPU unit and one GPU unit at a time.
- It asks up to three of the five assignment servers. If a server is busy or can't be reached, the request is repeated after
  2 seconds, then after twice as long each time, up to 512 seconds. Other errors are shown, and not repeated.
- A unit that wasn't completed by its deadline is deleted, like on the desktop.
- Results are sent only for units that were assigned to this app, and only after their core has passed the
  [check on a PC](verification.md). Results of a failed calculation are sent as failed.

Statistics and project descriptions come from `api.foldingathome.org`.

## What isn't done

The servers' signatures over assignments and units are not checked. The connection's certificate is, and so is the
SHA-256 of the downloaded data.
