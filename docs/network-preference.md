# Network preference

Settings › Advanced › **Network preference** chooses how Swiftlight reaches a computer when a stream starts. It is available on Mac, iPhone and iPad. A change applies to the next stream: a stream that is already playing keeps its connection.

| Choice | What it does |
| --- | --- |
| **Automatic** (default) | Connects the way your device normally does, using the system's own address order. This is how earlier versions behaved, and existing settings keep it. |
| **Prefer Ethernet** | When a wired Ethernet connection can reach the computer, the stream uses it, over IPv4 or IPv6. Without a wired connection, Swiftlight connects as Automatic. |
| **Prefer IPv4** | Tries the computer's IPv4 addresses before its IPv6 addresses and still uses IPv6 when IPv4 does not answer. This changes address order only. It is not an Ethernet or IPv4-only setting. |

On a Mac the choice is saved with the other stream settings, for one computer or as the global default. On iPhone and iPad it is saved with **Save**.

## When Ethernet can't be used

With **Prefer Ethernet**:

- If no wired connection is active, the stream starts like Automatic, without a message.
- If a wired connection is active but Swiftlight can't select it as the connection to this computer (it doesn't answer there, or the address it reaches is not the paired computer), the stream starts on your device's normal connection, the same way Automatic does. Swiftlight tells you: *"Swiftlight couldn’t select the preferred Ethernet connection, so this stream uses your device’s normal connection."* Your device chooses that connection, and it can still be Ethernet.
- If the wired connection changes or disappears while the stream is starting, the start stops with *"The Ethernet connection changed before the stream could start. Try again."* It never continues silently on another connection.

Pairing, the app list and launching a game use your device's normal connection. Prefer Ethernet applies to the stream itself: video, audio, input and stream control. Swiftlight only ever connects to the computer you paired, whichever connection it uses.

Swiftlight does not change your system's network settings, service order, Wi-Fi or VPN.
