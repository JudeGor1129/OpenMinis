# SSH Server with Phone Commands

**Type:** computer provider · **`static id`:** `com.example.ssh-phone-commands`

## What it shows

A computer provider file on top of an ordinary SSH server. A plain SSH computer needs no file —
Settings → Computers adds one directly. The file is useful when the server should also get the
phone's capabilities:

- **`phoneCommands: true`** — the `apple-*` and `minis-*` commands are on the server's `PATH`.
  The file installs one small POSIX `sh` script in `~/.cache/minis/bin/` and links every command
  name to it; the script calls the phone over HTTP (`curl`) with the token the app put in the
  environment for this command. Programs on the server can call them like any other command,
  including in scripts and pipes.
- **a stop that really stops** — on `ctx.signal` (the user pressed Stop, or the time ran out) the
  command's process group is killed on the server.
- **an interactive terminal** — `terminal(req, ctx)` hands the chat's terminal to the server's
  login shell over the same SSH connection.
- **`describe(ctx)`** — reports what the test found (OS, architecture, home, shell) and checks that
  `curl` is installed before installing the stand-ins.

## Use it

On the server: a Linux machine with `sh` and `curl`, reachable over SSH from the phone.

With `minis-config`:

```sh
minis-config add computerProviders '{"url":"https://raw.githubusercontent.com/OpenMinis/MinisProviders/main/computer-providers/ssh-with-phone-commands/provider.js"}'
minis-config add computers '{"provider":"com.example.ssh-phone-commands","name":"My Server","config":{"host":"192.168.1.20","port":22,"user":"me","password":"$$SERVER_PASSWORD"}}'
minis-config set computers.<id>.test true
minis-config set computers.<id>.run '{"command":"uname -a && apple-device info"}'
```

Or in the app: Settings → Computers → **+** → **Add a Custom Computer Provider**, install the file,
add a computer and fill in host, port, user and either a password or a private key.

The first test shows the server's host key; Minis pins it and accepts no other afterwards.

## Notes

- Prefer a private key over a password. Both are typed as `secret` fields, so they live in the
  system keychain (or an environment variable referenced as `$$NAME`) and never in the file.
- The phone's commands only work inside commands Minis runs: the token ends with the command, and
  a background process started with `&` cannot use the phone.
- The server keeps the chat's files only through `minis-copy` (single files, up to 64 MB), since
  `phoneFiles` is declared refused. Mounting the chat's WebDAV folder (`rclone`, `davfs2`) would
  let you declare `phoneFiles: true`.
- `phoneNetwork: 'proxy'` lets programs on the server reach the phone's network through
  `$MINIS_PHONE_PROXY` when the user has switched Phone Network on.
- `static prestart` is not set, so the app connects to the server when a chat on it opens, which
  also verifies the connection. Set `static prestart = false` to defer the first connection to the
  first command.
- The stand-ins are installed again for every new connection; that keeps a server restored from a
  backup working without extra steps.
