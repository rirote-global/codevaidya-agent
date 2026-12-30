# Code Vaidya agent

A small, read-only program that lets [Code Vaidya](https://codevaidya.riroteglobal.com) show the logs and errors of the apps on your server. Made by Rirote Global.

## Install
You need a Linux server with systemd (Ubuntu 20.04, Debian 10 or newer), `sudo`, and the project's secret key from Code Vaidya.

```bash
curl -fsSL https://github.com/rirote-global/codevaidya-agent/releases/latest/download/install.sh -o install.sh
sudo bash install.sh
```

Paste the key when it asks. To read the script first, run `less install.sh`.

## Update
Run the same two commands again. The saved key is kept.

## Change the key
```bash
sudo bash install.sh --new-key
```

## Uninstall
```bash
sudo bash install.sh --uninstall
```

If you no longer have `install.sh`, download it again with the first command above. Uninstalling removes the service, the agent, its user and its saved key. Your apps and logs stay as they are.

## What it can and can't do
| It can | It can't |
|---|---|
| Read the systemd journal | Run shell commands sent by Code Vaidya |
| Send errors, with up to 50 log lines before each | Restart, stop or change your apps |
| Answer live log and search requests from Code Vaidya | Change your files or database |

- It connects out over HTTPS, so your server needs no open port.
- Many secrets, such as passwords, tokens and card numbers, are masked before a line leaves the server. No automatic masking catches everything, so apps should not log secrets.
- It runs as its own user, `codevaidya`, which can't log in.

## What the installer changes
| Path | What it is |
|---|---|
| `/opt/codevaidya-agent` | The agent and its own copy of Node.js 22, from nodejs.org |
| `/var/lib/codevaidya-agent` | Its address and secret key, readable by its own user and root |
| `/etc/systemd/system/codevaidya-agent.service` | The service |

It checks the agent and Node.js downloads against their checksums. If this server loses its logs on every reboot, the installer offers to keep them on disk and does so only if you say yes.

## If something is wrong
```bash
sudo journalctl -u codevaidya-agent -n 50 --no-pager
```

| Message | What to do |
|---|---|
| `Connected` | All good |
| `Disconnected (could not connect)` | Code Vaidya can't be reached right now. The agent keeps trying by itself |
| `Disconnected (4003 Unknown key)` | The key was replaced. Run `sudo bash install.sh --new-key` |
