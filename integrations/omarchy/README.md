# phpup for Omarchy

The phpup bar widget opens a native Omarchy menu with Apache, PHP-FPM, and
MariaDB status, stack controls, database backups, and shortcuts to your site,
phpMyAdmin, website files, and the terminal dashboard.

From a phpup checkout on Omarchy, install the widget and make the CLI available
at its default location:

```bash
install -Dm755 phpup.sh "$HOME/phpup/phpup.sh"
plugin_dir="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins"
mkdir -p "$plugin_dir"
cp -R integrations/omarchy/phpup.stack "$plugin_dir/"
omarchy plugin validate "$plugin_dir/phpup.stack"
omarchy-shell shell reloadPlugins
omarchy bar put phpup.stack --section right
```

Click the phpup logo to open the menu. Click a service row to start or stop
Apache, the active PHP-FPM slot, or MariaDB individually. The menu checks status
on open and every five seconds while visible.

Click **Web root** to pick a directory. phpup validates the change and reloads
Apache if it is running.

Open **Apps** to launch a project from the active web root. The menu lists
project folders with a PHP or HTML index at the top level or under `public/`.

The menu also offers the terminal dashboard's actions, including Install or
Repair, Update, Switch PHP version, Backup, and Delete. Actions
open in your default terminal with phpup's usual sudo and confirmation prompts.

To use another local copy of the script, set its absolute path with
`omarchy bar set phpup.stack scriptPath /path/to/phpup.sh`. Copy the updated
script and widget files again when updating this integration.
