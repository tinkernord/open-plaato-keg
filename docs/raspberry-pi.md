# Running the server on a Raspberry Pi

A Raspberry Pi 4 (or 3, 5, Zero 2 W) runs the server around the clock, so your kegs are always monitored. This guide uses Docker, which gives you one-click updates from the web interface.

You need: a Raspberry Pi with a power supply and a microSD card (16 GB or more), a computer to prepare the card, and a Wi-Fi network (or a network cable).

## 1. Prepare the SD card

1. Install [Raspberry Pi Imager](https://www.raspberrypi.com/software/) on your computer.
2. Choose your Pi model, and as the operating system **Raspberry Pi OS Lite (64-bit)**. The Docker image needs a 64-bit system.
3. Before writing, open the settings (the "edit settings" step) and fill in:
   - a **hostname** (for example `keg-server`),
   - a **username** and a strong password,
   - your **Wi-Fi** name and password (skip this if you use a cable),
   - **enable SSH**, preferably with your public key.
4. Write the card, put it in the Pi and power it on. Give it a couple of minutes.

## 2. Log in

First find the Pi's address on your network. Open your router's app or web page and look in the list of connected devices: the Pi shows up under the hostname you chose in step 1, with an address like `192.168.1.57`. (With a screen and keyboard connected to the Pi you can also run `hostname -I`.)

**Reserve that address for the Pi in your router** (often called "address reservation" or "static DHCP"). The kegs are told the server's address, so it must not change.

Then open a terminal on your computer (Terminal on a Mac or Linux, PowerShell or Windows Terminal on Windows 10/11; `ssh` is built in to all of them) and connect with the username from step 1:

```
ssh <username>@<the Pi's address>
```

For example `ssh brewer@192.168.1.57`. Answer `yes` to the question about the host's fingerprint, then give the password (or your key logs you in).

**Shortcut:** `ssh <username>@<hostname>.local` often works without looking anything up, for example `ssh brewer@keg-server.local`. The `.local` names are Apple's Bonjour system. They work on a Mac and usually on Windows 10/11, but not on every network, and Linux needs the `avahi-daemon` and `libnss-mdns` packages. If the name isn't found, use the numeric address.

If the Pi doesn't show up in the router's list after five minutes, check the Wi-Fi name and password you gave Imager (see [Troubleshooting](troubleshooting.md)), or try a network cable.

## 3. Install Docker

Follow Docker's official instructions for Raspberry Pi OS: <https://docs.docker.com/engine/install/raspberry-pi-os/>. They include the Docker Compose plugin. Then let your user run Docker without `sudo` and log in again:

```
sudo usermod -aG docker $USER
```

Check it works: `docker run --rm hello-world`.

## 4. Start the server

```
mkdir ~/open-plaato-keg && cd ~/open-plaato-keg
curl -O https://raw.githubusercontent.com/tinkernord/open-plaato-keg/master/docker-compose.pi.yaml
echo "UPDATE_TOKEN=$(openssl rand -hex 24)" > .env
mkdir -p data && sudo chown 65534:65534 data
docker compose -f docker-compose.pi.yaml up -d
```

The `.env` file holds a secret that lets the server ask its updater (Watchtower) for an update; keep it private. Your data lives in `./data` next to the file. The `chown` line makes that folder writable for the server, which runs as an unprivileged user (without it the container keeps restarting with a "permission denied" error).

Open `http://<the Pi's address>:8085`. The web interface shows no kegs yet.

## 5. Connect your kegs

See [Connecting a Plaato Keg](keg-setup.md). The server address to give the keg is the Pi's address, and the port is `1234`.

If you already have a server running elsewhere, see [Moving to a new server](moving-to-a-new-server.md) to take your taps, beverages and settings along.

## Updates

Nothing updates by itself. Once a day the server checks whether a newer release exists, and **Configure → System → Server Update** tells you (with a link to the release notes). **Update now** saves a backup of your setup, updates and restarts the server. The page reloads when it's back, and the kegs reconnect on their own.

To update by hand instead:

```
cd ~/open-plaato-keg
docker compose -f docker-compose.pi.yaml pull && docker compose -f docker-compose.pi.yaml up -d
```

To go back to an earlier release, change `:latest` in `docker-compose.pi.yaml` to that release's version, for example `ghcr.io/tinkernord/open-plaato-keg:2026.12.2`, and run the two commands above.

Backups made before each update are in `data/backups/` (the newest five are kept).

## Everyday commands

| What | Command |
|---|---|
| Is it running? | `docker compose -f docker-compose.pi.yaml ps` |
| Read the log | `docker logs -t --tail 100 open_plaato_keg` |
| Restart the server | `docker compose -f docker-compose.pi.yaml restart open_plaato_keg` |
| Stop everything | `docker compose -f docker-compose.pi.yaml down` |

Something not working? See [Troubleshooting](troubleshooting.md).
