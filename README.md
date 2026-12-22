# macOS Install Check Generator (v8.0)

A Bash tool that reads an installed macOS application, or a package receipt, and
generates four scripts for deploying it as an internal app in Workspace ONE UEM.

| Script | Purpose |
|---|---|
| `<id>_install_check.sh` | Decides whether the app needs to be installed |
| `<id>_preinstall.sh` | Stops unsafe installs and can ask the user to close the app |
| `<id>_postinstall.sh` | Verifies the result |
| `<id>_uninstall.sh` | Removes the app, its receipt and any components you list |

`<id>` is the bundle identifier with dots, dashes and spaces replaced by
underscores.

> [!WARNING]
> The generated scripts are meant to run as root, and the uninstall script
> permanently deletes files. Read every generated script and test it on a
> disposable Mac or VM snapshot before deploying it. No warranty is implied.

## Requirements

- A clean macOS reference Mac or VM with the app installed from the exact package
  you intend to deploy
- The app under `/Applications` (app mode)
- Only tools that ship with macOS. The script uses the system `/bin/bash`.

## Quick start

```bash
bash macOS_install_check_generator_v8.0.sh
```

With no `--app` or `--package-only` option, the script asks for the installer
type, the application, whether to add user interaction, and where to save.

To run it without the application prompts:

```bash
bash macOS_install_check_generator_v8.0.sh --app "/Applications/Example.app" --ui --output-dir "$HOME/Desktop"
```

Without `--output-dir`, a folder picker opens.

## Options

| Option | Effect |
|---|---|
| `--app PATH` | Application to read (the anchor app for a suite) |
| `--suite-app PATH` | Another required suite app (repeatable) |
| `--suite` | For a Microsoft app: anchor on Word and require Excel, PowerPoint and Outlook |
| `--output-dir DIR` | Where to save the scripts |
| `--package FILE` | Record the package's SHA-256 in the scripts |
| `--ui` | Ask the user to close the app, with deferrals |
| `--quit-running` | Without `--ui`, let preinstall quit a running app. Also applies to uninstall. |
| `--require-build` | Also require `CFBundleVersion` when versions are equal |
| `--force` | Overwrite existing output files |
| `-h`, `--help` | Show help |

### Components outside the app

Uninstall removes the app bundle and one detected receipt. Anything else must be
listed explicitly (app mode only, each option repeatable):

| Option | Effect |
|---|---|
| `--remove-path PATH` | Delete a file or folder |
| `--launchd-label LABEL` | Unload a job and delete its LaunchDaemon or LaunchAgent plist |
| `--stop-process NAME` | Stop a helper process by exact name |
| `--forget-receipt ID` | Forget another installer receipt |

`--remove-path` accepts paths under `/Applications`, `/Library/<folder>/` or
`/usr/local/<folder>/`. Some system folders are refused.

To find components, run these with the app open:

```bash
pkgutil --pkgs | grep -i "vendor"
```

```bash
ls /Library/LaunchDaemons /Library/LaunchAgents /Library/PrivilegedHelperTools
```

```bash
ps -axww -o pid=,command= | grep -i "vendor"
```

Example with a privileged helper:

```bash
bash macOS_install_check_generator_v8.0.sh --app "/Applications/Example.app" --ui \
  --launchd-label com.example.helper \
  --remove-path "/Library/PrivilegedHelperTools/com.example.helper" \
  --stop-process "com.example.helper"
```

### Package-only mode

For add-ons that install no app in `/Applications`:

```bash
bash macOS_install_check_generator_v8.0.sh --package-only --name "Example Add-on" \
  --receipt com.example.addon.pkg --version 3.5.2 \
  --anchor-path "/Library/Example/addon" --process exampled
```

`--anchor-path`, `--process` and `--identifier` are optional. The receipt must be
installed on the reference Mac.

## How the generated scripts behave

### Install check

| Exit code | Meaning |
|---|---|
| `0` | Install is needed |
| anything else | Skip; the item is treated as installed |

Every decision is logged on a `Decision:` line. Lines tagged `REVIEW` need a
person to look at the device. In app mode the check does not reinstall over a
newer version, or over a version string it cannot compare unless its numeric
prefix is clearly older.

### Preinstall with `--ui`

- The user can defer three times. An unanswered prompt (10 minutes) counts as a
  deferral.
- A deferral exits non-zero, which cancels that install attempt.
- After the last deferral the app is closed, with a 5 minute warning if it does
  not quit when asked, and then force-closed.
- If the app is running and nobody is at the console, the install is retried later.

### Uninstall

Preview it first:

```bash
sudo DRY_RUN=1 bash com_example_app_uninstall.sh
```

It stops if the app is running (unless generated with `--quit-running`), or if
the bundle identifier or signing Team ID does not match. User data is not
removed.

The generator checks that the install check and postinstall scripts behave as
expected on the reference Mac before saving. It never runs the uninstall script.

## Deploying in Workspace ONE UEM

Paste each script into the matching field on the app's **Scripts** tab. For
uninstall, choose the uninstall script method. See
[Deploy Internal macOS Applications](https://docs.omnissa.com/SoftwareDistributionManagement-VSaaS/DeployInternalmacOSApplications/).

Munki, which UEM uses for macOS apps,
[skips unattended installs while a blocking app is running](https://github.com/munki/munki/wiki/Blocking-Applications).
That can prevent the deferral prompt from appearing. An empty
`blocking_applications` array in the pkginfo plist disables this in Munki. Verify
the behavior in your own tenant.

## Limitations

- An Apple silicon-only app on an Intel Mac reads as installed. Exclude those
  Macs in the assignment.
- A newer but damaged install is left alone and also reads as installed.
- The install check compares the signing Team ID but does not verify the
  signature. Postinstall verifies it in app mode.
- Components outside the app are not discovered automatically. Recheck them for
  each new version.

## Test status

- App mode was tested on a macOS VM with two third-party apps, one of them with a
  privileged helper.
- Package-only mode and error paths were tested with stand-in system commands.
- Not yet tested: the Microsoft suite path, package-only mode on a real device,
  and deployment through a UEM tenant.
