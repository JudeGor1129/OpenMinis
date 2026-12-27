# Computer providers

Provider definition files that give a chat a computer which is not a plain SSH machine: a sandbox
service, an emulator, or an SSH server with extra abilities.

Each folder holds one `provider.js` and a `README.md`. Start with the [top-level README](../README.md#computer-providers).

| Folder | What it shows |
|---|---|
| [`http-sandbox`](http-sandbox) | A sandbox service without SSH: streaming exec, stop, readiness check |
| [`ssh-with-phone-commands`](ssh-with-phone-commands) | An SSH server with the phone's `apple-*` / `minis-*` commands and a terminal |
| [`microterm-for-minis`](microterm-for-minis) | Alpine Linux in an emulator on the phone itself: no server, phone files and commands, terminal (adapts MicroTerm and TinyARM) |

To add one: copy the structure of an example, give it your own reverse-domain `static id`, and
open a pull request.
