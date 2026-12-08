# devbox-pty

Native, zero-dependency Linux/macOS terminal access to Windows Dev Boxes / Cloud PCs over **Microsoft Azure Dev Tunnels** + **Windows ConPTY** — no OpenSSH Server, no inbound firewall ports, no VPN, and no Active Directory Domain Controller (S4U2Self) dependency.

## Why?

On corporate/hybrid-joined or Entra ID Windows Dev Boxes, Windows OpenSSH public-key auth (`LsaLogonUser` / Kerberos S4U2Self) fails with `ERROR_NO_SUCH_DOMAIN (1355)` whenever an AD Domain Controller isn't directly reachable, and password auth doesn't work with passwordless/passkey accounts.

`devbox-pty` solves this cleanly by running a small loopback-only ConPTY terminal server directly inside your logged-in Windows session behind your private, Entra-ID-authenticated Azure Dev Tunnel:

- **Built-in persistent sessions (`tmux`-style detach/reattach):** disconnecting, closing your terminal tab, or sleeping your laptop leaves remote PowerShell / builds / agents running on Windows; reconnecting replays recent scrollback (128 KB) and reattaches right where you left off.
- **Multiple sessions & multiple clients:** open independent shells with `devbox -s work` or `devbox --new`; attaching two clients to the *same* session name cleanly detaches the previous client (`tmux attach -d` style) so stale half-open connections never block you.
- **Full native terminal experience** in Ghostty / Alacritty / Kitty / iTerm2 / tmux (UTF-8, 24-bit color, arrow keys, Tab completion, `Ctrl+C`, automatic `SIGWINCH` window resize, detach hotkey `Ctrl+] d`).
- **Zero external dependencies:** pure PowerShell + inline Win32 ConPTY (`CreatePseudoConsole`) on Windows; pure Python 3 stdlib on Linux/macOS.
- **Auto-starts on Windows logon** via a non-elevated hidden Scheduled Task (or `HKCU\...\Run` fallback) with a self-healing supervisor that automatically restarts `devtunnel host` after hibernation, sleep, or network drops.
- **Multi-DevBox support:** pair as many Windows machines as you want and switch with `devbox <name>`.

---

## Quick Start

### 1. On each Windows Dev Box (PowerShell)

Run this one-liner in a **normal (non-elevated) PowerShell window** *(or Admin PowerShell — the background Scheduled Task is still configured with `RunLevel=Limited` so remote shells stay non-elevated)*:

```powershell
irm https://raw.githubusercontent.com/changeforan/devbox-pty/main/windows/install.ps1 | iex
```

To set a custom name or port *(recommended when connecting to multiple Dev Boxes at the same time)*:

```powershell
$env:DEVBOX_NAME="work-box"; $env:DEVBOX_PORT="2223"
irm https://raw.githubusercontent.com/changeforan/devbox-pty/main/windows/install.ps1 | iex
```

The installer will:
1. Install `Microsoft.devtunnel` via `winget` if missing and prompt `devtunnel user login` if needed.
2. Generate a short, easy-to-type 10-character mixed alphanumeric pairing code (like `h7mGz9X4Kp`, excluding ambiguous `0/O/1/I/l`; or pass `$env:DEVBOX_TOKEN="yourCode9X"` for a custom secret >= 6 chars) in `%USERPROFILE%\.devbox-pty\token` (ACL restricted to your user, `SYSTEM`, and `Administrators`).
3. Create a **private (owner-only)** persistent Azure Dev Tunnel on loopback port `2222` (or your chosen port).
4. Install and start a hidden background supervisor (`DevboxPtyAgent`) that auto-starts at Windows logon and restarts `devtunnel host` automatically after sleep/hibernation.
5. Print the pairing code and command for Linux/macOS.

### 2. On Linux / macOS

Install the `devbox` client (and `devtunnel` CLI if missing):

```bash
curl -fsSL https://raw.githubusercontent.com/changeforan/devbox-pty/main/linux/install.sh | bash
devtunnel user login
```

Pair your Dev Box (omitting `--token` lets you paste the secret privately without saving it in shell history):

```bash
devbox add work-box --tunnel work-box --port 2222
```

Connect anytime from any terminal:

```bash
devbox                        # attach/create persistent 'main' session on default devbox
devbox work-box               # attach/create persistent 'main' session on work-box
devbox work-box -s build      # attach/create named persistent session 'build'
devbox work-box --new         # start an additional persistent session (s1, s2, ...)
devbox sessions work-box      # list live persistent sessions on work-box
devbox kill build work-box    # kill a remote persistent session
devbox list                   # list configured devboxes & live status
devbox default work-box       # set default devbox
devbox -c "cmd.exe /c whoami" # run a one-shot ephemeral command (does not touch 'main')
```

Inside an interactive persistent session, press **`Ctrl+]` then `d`** (or simply close the terminal tab) to detach while keeping remote processes running. Type `exit` to terminate the remote session normally.

### Multiple clients on the same Dev Box
- **Independent shells:** Open as many tabs/clients as you want using different session names (`devbox`, `devbox -s work`, `devbox --new`). Each runs its own persistent `pwsh` + ConPTY over the same Dev Tunnel.
- **Same session name:** If a second client attaches to a session that is already attached (e.g., `devbox` from another tab or after a Wi-Fi drop), the new client takes over and cleanly detaches the previous client (`tmux attach -d` style) without killing the remote shell.

---

## Architecture & Security Model

```text
[Linux/macOS Terminal]
  └─ ~/.local/bin/devbox         (raw TTY, SIGWINCH resize, binary framing)
       │  TCP 127.0.0.1:<port>   (loopback only)
       ▼
  └─ devtunnel connect <id>      (authenticated with your Entra ID / GitHub)
       │  TLS + SSH relay        (Microsoft Azure Dev Tunnels)
       ▼
[Windows Dev Box]
  └─ devtunnel host <id>         (outbound HTTPS only; zero open inbound ports)
       │  TCP 127.0.0.1:<port>   (loopback only)
       ▼
  └─ devbox-pty-server.ps1       (non-elevated user session, ConPTY)
       └─ pwsh.exe / powershell.exe
```

### Defense-in-depth layers
1. **Loopback-only binding:** Both the Windows server and local `devtunnel connect` bind exclusively to `127.0.0.1` — nothing is exposed to your LAN, Wi-Fi, or Azure VNet.
2. **Owner-only Dev Tunnel access:** Tunnels are created with default private access (`Access control: {}`, never `--allow-anonymous`). Only your Microsoft Entra ID (or GitHub) account can connect, and all traffic is encrypted in transit by Azure Dev Tunnels (TLS + SSH tunnel framing).
3. **PBKDF2-HMAC-SHA256 + Challenge-Response:** The short alphanumeric pairing code (10 unambiguous chars ≈ 58 bits of entropy, or a custom secret) is stretched to a 256-bit HMAC key via 100,000 rounds of PBKDF2-HMAC-SHA256 (legacy 64-char hex tokens remain supported). Before creating any ConPTY or process, the Windows server sends a fresh 32-byte cryptographic random nonce, verifies `HMAC-SHA256(key, nonce)` in constant time, and applies a 500ms delay on failed attempts. The secret is never sent over the wire and handshakes cannot be replayed.
4. **Least privilege:** The Windows auto-start task runs with `RunLevel=Limited` (non-elevated) under your logged-in user account.

### Auto-start & Windows Restart behavior
- **Hibernation / sleep / RDP disconnect:** Your Windows session stays logged in, and `supervisor.ps1` automatically reconnects `devtunnel host` if the network drops or the VM resumes from hibernation.
- **Full Windows reboot:** The `DevboxPtyAgent` Scheduled Task (`AtLogOn`, unlimited runtime, auto-restart) launches automatically as soon as you log in once. *(Windows Credential Manager / DPAPI keeps `devtunnel`'s login token encrypted under your user logon, so true pre-logon `LocalSystem` services cannot access it or spawn shells as your user without storing a static Windows password.)*
- **Tunnel expiration:** Azure Dev Tunnels expire after 30 days of inactivity; active use or `devtunnel update <name> --expiration 30d` refreshes them.

---

## Uninstall (Windows)

```powershell
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.devbox-pty\uninstall.ps1"
# Add -DeleteTunnel to also remove the Azure Dev Tunnel
```

## License

MIT
