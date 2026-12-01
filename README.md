# Auto CPU Freq

[![Built for Omarchy: Plugin](https://raw.githubusercontent.com/tcballard/omarchy-badges/75975e5b5bf75e7ede3764bcd2950046f7abfe2c/badges/v1/omarchy-plugin.svg)](https://github.com/tcballard/omarchy-badges)

Battery, [auto-cpufreq](https://github.com/AdnanHodzic/auto-cpufreq) power state,
and CPU tuning from the Omarchy bar.

![Auto CPU Freq bar widget](docs/showcase.png)

Listed in the [Omarchy plugin marketplace](https://omarchyplugins.com/plugin.html?id=othmane-wadi.autocpufreq).

One popover for the battery, the auto-cpufreq state, and the two controls that
change behavior: governor override (Auto / Saver / Perf) and turbo policy
(Auto / Never / Always). Left-click opens it; right-click toggles the battery
percentage beside the bar icon.

Two popover styles, picked in the widget settings:

- **Clean** (default) — built from the shell's own panel components: battery
  hero, charge level, time left / time to full, rate, health, the last 24
  hours, and the two pickers.
- **Preamp** — the original denser layout with status phrases, battery health,
  the last sleep's drain, and the live `--stats` / `--monitor` views.

The Clean style follows the active Omarchy theme (`shell.toml` and
`colors.toml`); the Preamp style reads `colors.toml` directly.

Kinds: `service`, `bar-widget`

## Requirements

- Omarchy 4 with shell-plugin support (Arch Linux).
- `auto-cpufreq` — the installer builds it from the AUR if it is missing.
- No TLP or power-profiles-daemon running alongside it. The installer masks
  power-profiles-daemon for you; TLP is only reported.

## Install

The marketplace listing is a **manual setup** plugin: add it, then run the
installer once to install the backend and the privileged helper.

From the [marketplace page](https://omarchyplugins.com/plugin.html?id=othmane-wadi.autocpufreq),
or directly:

```bash
omarchy plugin add https://github.com/wixisse/omarchy-auto-cpufreq.git --enable
```

Then run the installer from the plugin folder:

```bash
cd ~/.config/omarchy/plugins/othmane-wadi.autocpufreq
bash extras/install.sh
```

The installer is safe to re-run. It uses `sudo` when a terminal is available and
`pkexec` otherwise, so it also works from a GUI launcher.

For a local checkout, replace the `omarchy plugin add` step with:

```bash
omarchy plugin add "$(pwd)" --enable
```

### What the installer does

- Installs `auto-cpufreq` (official repo, or the AUR snapshot built with
  `makepkg`).
- Disables and masks `power-profiles-daemon`; warns if TLP is running.
- Enables and starts `auto-cpufreq.service`.
- Installs `/usr/local/bin/autocpufreq-priv` and
  `/etc/sudoers.d/autocpufreq` so governor/turbo changes need no password.
- Enables this plugin on the right side of the bar.
- Disables the built-in `omarchy.power` and `omarchy.battery` plugins so there
  is only one battery UI and one low-battery warning.

Useful flags:

```bash
bash extras/install.sh --no-plugin             # backend + helper only
bash extras/install.sh --no-helper             # no sudoers drop-in
bash extras/install.sh --keep-power            # leave power-profiles-daemon alone
bash extras/install.sh --keep-battery-plugins  # keep the built-in battery UI
bash extras/install.sh --daemon-only           # backend only
```

## Usage

- **Left-click** the bar icon to open the popover.
- **Right-click** it to show or hide the battery percentage.
- Pick **Auto / Saver / Perf** and **turbo Auto / Never / Always** from the chips.
- In the Preamp style, the stats and monitor buttons open the live auto-cpufreq views.

Time left and rate fall back to a local estimate when the firmware reports no
current draw (some laptops expose neither `current_now` nor `power_now`): the
plugin watches how fast the battery's energy changes over a rolling minute. The
first value appears about a minute after the shell starts on battery.

Battery health (full capacity versus design capacity) and the last sleep's
drain come from `omarchy-battery-status --shell`; each row stays hidden when the
machine does not report it.

The 24-hour chart in the Clean style reads the hourly tallies Omarchy's own
battery service writes to `$XDG_STATE_HOME/omarchy/battery/usage.json` (usually
`~/.local/state/omarchy/battery/usage.json`). Each column is one hour's charge
level, with a strip for the time spent on external power; hovering an hour
shows the level change. The section hides itself when that file does not exist.

## Update

```bash
omarchy plugin update othmane-wadi.autocpufreq
```

Re-run the installer after an update so the privileged helper matches the plugin:

```bash
cd ~/.config/omarchy/plugins/othmane-wadi.autocpufreq
bash extras/install.sh
```

## Remove

From the plugin folder, remove the helper first, then the plugin:

```bash
sudo bash extras/install-privilege.sh --uninstall
omarchy plugin remove othmane-wadi.autocpufreq
```

The auto-cpufreq package and its service are left in place. Remove them with:

```bash
sudo systemctl disable --now auto-cpufreq.service
sudo pacman -Rns auto-cpufreq
sudo systemctl unmask power-profiles-daemon.service
```

Re-enable the built-in battery UI if you want it back:

```bash
omarchy plugin enable omarchy.power --section right
omarchy plugin enable omarchy.battery
```

## Troubleshooting

```bash
systemctl status auto-cpufreq.service
journalctl -u auto-cpufreq.service -f
bash bin/autocpufreq-status
```

If mode/turbo changes prompt for a password, reinstall the helper:

```bash
sudo bash extras/install-privilege.sh --user "$USER"
```

## Validation

```bash
./tests/run
omarchy plugin validate .
```

## Permissions and system changes

The plugin itself runs as your user. The installer is the only part that needs
root; it changes exactly these things:

| Change | Why |
| --- | --- |
| Installs `auto-cpufreq` and enables `auto-cpufreq.service` | The backend that applies CPU power settings |
| Masks `power-profiles-daemon` | It conflicts with auto-cpufreq |
| Installs `/usr/local/bin/autocpufreq-priv` (root, `0755`) | Fixed-verb helper for governor/turbo overrides |
| Installs `/etc/sudoers.d/autocpufreq` (root, `0440`) | Lets your user run only that helper without a password |
| Enables this plugin and disables `omarchy.power` / `omarchy.battery` | One battery UI and one low-battery warning |

Pass `--keep-power` or `--keep-battery-plugins` to skip the hand-off changes.

## Security

Omarchy plugins run as unsandboxed code inside `omarchy-shell`. Review the code
before enabling it.

The privileged helper accepts only two fixed verbs (`force
powersave|performance|reset`, `turbo always|auto|never`) and maps each to one
fixed `auto-cpufreq` invocation. The sudoers drop-in lists those six exact
commands, with no wildcards. No caller-supplied string reaches a shell or builds
a path, so it does not grant a general-purpose root shell.

## License

MIT © 2026 othmane-wadi
