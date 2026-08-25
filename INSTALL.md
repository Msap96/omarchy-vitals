# Installing the Vitals plugin

## The easy way (from GitHub)

```bash
omarchy plugin add https://github.com/Msap96/omarchy-vitals --enable
```

Updates later: `omarchy plugin update`.

## Manual (from a zip)

1. Unzip so the folder lands at:

   ```
   ~/.config/omarchy/plugins/mss.vitals/
   ```

   (The folder name must stay `mss.vitals` — it has to match the plugin
   id in `manifest.json`.)

2. Check it, then enable it in the bar:

   ```bash
   omarchy plugin validate ~/.config/omarchy/plugins/mss.vitals
   omarchy plugin enable mss.vitals right
   ```

That's it — the shell hot-reloads and the pulse appears in the bar's
right section. See `README.md` for what everything means and the
available settings (refresh interval, `barMode: "full"` for the classic
multi-metric readout).

Requires: Omarchy with the Quickshell shell (any recent install), and a
Nerd Font in the bar (default). Battery/GPU sections appear only on
hardware that reports them.
