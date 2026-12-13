# Wentello Dock Releases

Public release channel for [Wentello Dock](https://github.com/Wentello-Official).

This repository is updated automatically by the Wentello Dock release workflow.
Do not edit it by hand.

| File | Used by |
| --- | --- |
| `version-info.json` | Installed Wentello Dock servers, to show **Update available** and to run automatic updates |
| `install.sh` | New installations |

## Install Wentello Dock

```bash
curl -fsSL -o install.sh https://raw.githubusercontent.com/Wentello-Official/Wentello-Dock-releases/main/install.sh
chmod +x install.sh
./install.sh --check
sudo ./install.sh --accept-terms
```

Images are published at `ghcr.io/wentello-official/wentellodock`.
