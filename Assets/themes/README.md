# LaLune UI themes

Flutter bundles only the three ZIPs for seasonal artwork. On launch it extracts the saved theme to a private temporary cache; switching themes does not restart LaLune or its tunnel. The active theme is stored in app preferences.

- **Default:** space artwork from `d563db9`; small twinkling stars.
- **Halloween:** artwork from `e40d158`; a small glowing pumpkin every five seconds.
- **Christmas:** artwork from `d86d1da`; snowfall.

The connection button uses historical artwork from the selected theme. Desktop and mobile launcher icons always use the classic moon, irrespective of the selected theme. The site uses the older loose artwork URLs, so these URLs remain as-is. Fonts, licenses and OpenWRT installation assets are not seasonal.

Run `python3 scripts/pack-ui-themes.py` from a checkout with Pillow installed and the original history to regenerate the archives.
