# Kido

Run one script to manage a Linux app. See what is installed, what is running, and which actions are available before you change anything.

An app that uses Kido ships one executable shell script. The script contains the app settings and the launcher. The menu works offline. It does not start the app, install packages, fetch updates or create folders when you open it.

## Use an existing launcher

Run the script in your app's checkout as your regular user. For example, run `./kodokuru.sh`. Enter a number and press Enter. Review the plan before you confirm. An empty answer cancels a change.

| Key | Action |
| --- | --- |
| 1 | Install, start manually or set up a service |
| 2 | Uninstall and keep data by default |
| 3 | Update the source or the installed app |
| 4 / 5 / 6 | Start / stop / restart |
| 7 | Register or remove a service and manage start at boot |
| 8 | Back up or restore data with the app stopped, or move an existing installation |
| 9 | Check the installation and find repair options |
| L / R | View logs / refresh the status |
| B / Q | Go back / quit the launcher |

Quit leaves the app running. A change that would delete verified app data requires the full confirmation phrase. Read the paths first. Kido keeps source files and shared system packages.

## Compare the source and the installed program

KamiruCho and KodoKuru keep their installed programs under `releases/` in their respective data folders. Replacing the checkout leaves the installed program available. If the launcher offers **8** then **3**, review the source and destination before you confirm the move.

The menu compares **Source version** with **Installed version**. The short ID beside each version identifies the Rust and web files used for that build. Two builds can have the same version number and different IDs. A new clone of the same files keeps the same ID. Older installations can have no ID.

## Update the application

In KamiruCho and KodoKuru, the menu shows only available actions. The numbers stay the same. Choose **3** for updates.

Each time you open the launcher, **3** shows only **Update**. Opening the menu or refreshing the status stays offline. After you confirm a source or application update and it succeeds, **Update** shows the result and check time until you quit. A failed update clears the previous result. Choose **3 → 1** to check and pull the source without starting or restarting the app.

| Key | Action |
| --- | --- |
| 1 | Update source code, including the launcher. Skip the build and leave the app alone. |
| 2 | Update the source and build the app. Start or restart it later to load the new version. |
| 3 | Update the source, build the app and restart it. This option needs a running app. |
| 4 | Rebuild from local source. A running app restarts after a successful build. A stopped app stays stopped. |
| 5 | Roll back and restart when a previous service build is available. |

On a fresh clone, **3** then **1** updates the source only. Choose **1** on the main menu to install. If the source and installed versions differ after a pull, use **3** then **4**. The developer commands for updating Kido separately stay available outside the app menu. A local build skips the Git pull. It can still need tools and dependencies.

The source ID is a local change detector. It excludes build outputs, checkout paths, timestamps and Git history. Use a trusted checkout and protect the whole data folder, which includes executables and private keys.

## Create a launcher

You need Linux, Bash and Python 3.10 or later. There are no pip dependencies. Use a current Python security release with the tar extraction filters for backups.

```bash
git clone https://github.com/effishen/Kido.git
cd Kido
./kido.sh
```

Select **1** to generate a file in your current directory. Or run this command from an app checkout that already contains the executable `bin/notebook`.

```bash
~/Kido/kido.sh init Notebook --entry bin/notebook
./notebook.sh kido-status
./notebook.sh
```

The generator refuses to overwrite an existing file. Edit the JSON block above the line `KIDO_APP`. Keep the executable in the foreground. Kido starts a separate session for a manual run. A daemon that forks itself needs a native adapter.

| Field | Use |
| --- | --- |
| `name`, `id`, `version` | Display name, lowercase service ID and application version label |
| `entry` | Executable relative to the launcher |
| `arguments` | Arguments for the program, one string per item |
| `build` | List of argument arrays to run in the checkout on Install or Repair |
| `packages` | Map each required command to its Debian package. Kido offers to install missing packages through APT |
| `data` | Optional absolute data path. The default is `~/<Name>Data`. The app receives it in `KIDO_DATA` |
| `install` | Optional absolute destination for a single executable. Leave it out to run from the checkout |
| `url`, `check`, `timeout` | Access URL, optional readiness command array and timeout in seconds |
| `service_args` | Optional argument list for a foreground service |
| `update_key` | Optional pinned ML-DSA-65 public key, encoded as base64 DER |

A generated launcher uses the checkout in place unless you specify a separate executable. Kido will not delete an original program in the checkout. In-place apps can remove their service from menu 7. The application owns its data layout. Only adapters that can check the data folder and identify its owner offer data deletion. A generic manual run discards console output. Use a service to keep output in the system journal.

## Update from a local ZIP

For an app distributed as a single executable, you can enable offline updates in its generated launcher. Set the starting version and add `zip_update` in the app's JSON. For example, these are the complete settings for Notebook.

```json
{
  "name": "Notebook",
  "id": "notebook",
  "entry": "bin/notebook",
  "version": "1.2.0",
  "zip_update": {
    "inbox": "~/NotebookTemp",
    "prefix": "Notebook"
  }
}
```

Create the inbox under your account. Use a folder you control. Keep the ZIP closed. To publish `Notebook-1.2.1.zip`, include exactly two regular files without a wrapper folder or directory entries.

- `kido.json` contains `{"id":"notebook","version":"1.2.1"}`.
- `bin/notebook` is the new executable at the configured entry path.

Use stored or deflated files. The ZIP and its expanded contents must each fit in 64 MiB. Use a trusted source. The manifest and ZIP checks cannot prove who published the software. For signed updates, set `zip_update.public_key` to the publisher's base64 DER ML-DSA-65 public key and put the detached signature beside the ZIP as `Notebook-1.2.1.zip.sig`. This key applies only to app ZIPs. The separate `update_key` controls launcher updates.

Choose **3 Update** or run `./notebook.sh zip-update`. Kido compares the three numbers in each matching filename. It skips invalid packages with a warning and offers the highest valid newer version. Conflicting executables for that version stop the update. Check the path and version before you confirm.

Kido replaces the installed executable and records the new version in the launcher. It leaves the inbox and app data in place. A running app restarts. A stopped app stays stopped. If verification or restart fails, Kido tries to restore the previous files and running state. Keep a separate backup for power loss or data migrations.

Omit `zip_update` to keep the existing menu. Apps with native launchers can reuse `select_local_zip` and `apply_local_files` with their own package checks, explicit destinations and process controls.

## Restore on another machine

1. Stop the app. Use **8** to create a private archive outside the data folder, or copy the complete data folder. Keep any external storage separate. Protect the archive like the original data. It is not encrypted.
2. Clone the app on the new host. Put the data folder in its original location or restore the archive with **8** before the first start. Restore requires an unused destination.
3. Run the launcher. Select **1** to build missing files. If you see a saved service preference, select **7** then **5** to review and register it on this machine.

Kido reads its version from the script. It keeps no version database. An integrated app can store the app ID and start-at-boot setting in its existing data folder. The launcher builds a local unit from trusted application code. It does not import startup commands from a backup. A systemd user service may need lingering to run before login. Enabling it affects the whole user account. Removing one service leaves that account setting alone.

## Maintain a launcher

Use `kido-version` and `kido-status` for read-only checks. Generated launchers also accept `install`, `install-start`, `start`, `stop`, `restart`, `service-install`, `service-remove`, `backup FILE`, `restore FILE`, `doctor`, `logs` and `uninstall`. Use `--yes` for automation after review. Apps with their own CLI retain their native commands and options.

```bash
./notebook.sh launcher-check
./notebook.sh launcher-update
./notebook.sh launcher-update --from /path/to/kido.sh --sha256 "$TRUSTED_SHA256"
```

The development channel checks the main branch of `effishen/Kido` over HTTPS. It requires an owner commit that GitHub reports as verified and committed by GitHub's web flow. It fetches the exact Git object and checks the version and script structure. This channel relies on GitHub and control of that repository. For a separate trust anchor, configure `update_key`. This switches network updates to versioned releases with `kido.sh` and `kido.sh.sig` and requires OpenSSL with ML-DSA-65 support. A trusted SHA-256 can pin a local file or a `--release` asset. A configured public key always requires a valid signature.

Kido replaces only a newer compatible engine. It preserves the app's JSON, native CLI and inspection code. Use `launcher-update --check` to verify without writing. Direct replacement changes a tracked file in a Git checkout. For an enrolled project, prefer the app's normal update path so the checkout stays clean.

Each enrolled repository can check for changes on a schedule, run its own build and tests, and publish only the exact launcher it checked. Increase the Kido version when changing the shared engine. The repository workflow does not update a running server. A failed check leaves the previous launcher in place.

## Licence

[GNU General Public License, version 3](LICENSE).
