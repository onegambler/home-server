# hass-nuc host setup

This directory contains the Debian host bootstrap script. The Compose stack and
its environment file are maintained outside this repository.

## Debian 13 migration

Use a fresh Debian 13 (Trixie) install, then:

1. Create the normal admin user before running `setup.sh` with `sudo`. The
   script does not install an SSH server. If one is already installed and the
   user has an SSH public key in `~/.ssh/authorized_keys`, the script switches
   it to port 2222 and disables password login. Without a key, SSH settings are
   left unchanged, including password authentication.
2. Set a DHCP reservation or configure the static address through the network
   manager selected during Debian installation. The script intentionally does
   not replace Debian's network configuration. The expected address settings
   are `192.168.1.70/24`, gateway `192.168.1.1`, and DNS `192.168.1.229`.
3. Before reinstalling, stop services cleanly or use each database's native
   backup method. Back up `/opt/conf`, including MariaDB and application data,
   plus the external Compose project and its environment file. Keep a second
   copy off the NUC and verify that the archive can be listed and extracted.
   Don't copy a live MariaDB data directory and assume it is a consistent
   backup.
4. Install Debian with the NUC disconnected from the LAN or with a temporary
   address to avoid duplicate use of `192.168.1.70`. Configure the DHCP
   reservation and restore `/opt/conf` before running `setup.sh`, so Dockhand
   starts with its restored state.
5. Review the external Compose project before running the setup script, which
   starts Dockhand but does not start the other stacks:
   - Restrict MariaDB's published port to the clients that need it.
   - Review all published ports and create a Docker-aware firewall policy.
     Docker-published ports can bypass UFW rules.
   - Remove raw Docker socket mounts from Home Assistant and management
     containers unless a specific feature needs them. A Docker socket grants
     host-level control; use the restricted socket proxy where possible.
   - Replace fixed `/dev/ttyACM0` and `/dev/sda` references with the correct
     `/dev/disk/by-id/` or `/dev/serial/by-id/` paths on the new host.
   - Replace fixed Docker bridge IPs with endpoints appropriate to each
     service's network mode; host-networked containers can use host loopback
     for services published on the host.
   - Pin stateful service image versions instead of relying on `latest`.
6. Start services and verify Home Assistant, its database and MQTT connection,
   Zigbee adapter access, and each required LAN or remote entry point.

The setup adds the admin user to the `docker` group for CLI access. Treat that
account as root-equivalent. The script does not enable UFW. Review whether UFW
is already active, then apply a Docker-aware firewall policy for the external
Compose project's published ports.

The host script installs Docker Engine and GitHub CLI from Debian/Docker
repositories, clones or fast-forwards `onegambler/homelab-infra` to the admin
user's home directory, then starts Dockhand as a separate Compose project in
`/opt/dockhand`. If GitHub CLI has no authenticated account for that user, the
script prompts for the `gh auth login` browser/device flow. Run it from an
interactive terminal. GitHub CLI credentials persist for the admin user so
future script runs can update the checkout. The repository is mounted at
`/app/infra`.

On first setup, Dockhand listens on loopback only. Enable authentication and
create an admin user in its UI, then create an API token in your profile. The
script uses that token to ensure the local socket environment exists and to
register a `Downloader` Hawser Standard environment. It prompts for the
downloader's LAN address. After successful API configuration, the UI is exposed
at `http://192.168.1.70:3002`.

For a new Downloader environment, the script saves its Hawser token at
`/etc/hass-nuc/downloader-hawser-token`; configure the downloader agent with
that token and `AGENT_NAME=Downloader`. If Dockhand already has a Downloader
Hawser environment, the script preserves its existing token, which it cannot
read back; keep using the token already configured on the downloader. The Hass
setup does not install or change Hawser on the downloader. Restrict its port
2376 to connections from this host. Back up the Hawser token with the other
migration secrets.

Dockhand requires read/write access to the Docker socket, which grants broad
control over the host. Its state is stored in `/opt/conf/dockhand`; back that
directory up with the other service data.
