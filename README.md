<h1>Nas-Stack<small><br>
  A series of scripts that run a home-built NAS running on Debian 12 and ZFS.
</small></h1>
<ul>
<li>Detailed color-coded CPU activity/temperature monitoring</li>
<li>Storage usage</li>
<li>Scheduled scrubs and SMART self-tests</li>
<li>Scheduled encrypted OS backups</li>
<li>Health-events counter</li>
<li>Integrated drive-bay fan regulation</li>
<li>Network Activity tracker</li>
<li>Color-coded internet connection monitoring</li>
<li>Self-monitoring to check for proper functionality</li>
</ul>
<p>
  <b>All of it fed to a compact conky status display on a small USB LCD panel</b><br>
  This is one household's working setup, published as-is. It is not a
  product, and it assumes the hardware and layout it was written for.<br>
  <b>Read it as a worked example rather than something to install unchanged.</b><br>
  Built for a mini-itx setup with 8 HDDs on RAIDZ2 and a BeadaPanel 5C LCD
</p>

<h2>Status Display<small><br>
This project was made to display to a BeadaPanel 5C connected via USB.
</small></h2>
<p>
The pre-existing driver for Linux used proved to be insufficient and
required significant customization.<br>
Its intended use was to act as a secondary monitor, and now works independent of the desktop environment.<br>
conky draws into a headless Xvfb server, and <code>nas-fbcopy</code> copies each changed frame to the panel's framebuffer.
</p>

<h2>Not affiliated with BeadaPanel or GitHub User JT365<small><br>
This project is unofficial.</small></h2>
<p>
  It is not affiliated with, sponsored by or endorsed by the maker of the BeadaPanel display, nor the user the driver was derived from. <br>
  BeadaPanel is its owner's trademark, named here only to say which hardware the conky code and driver were made to work with. <br>
  The driver used to connect to it is a derivative of
<a href="https://github.com/JT365/beada">JT365/beada</a> on its <code>ub-6.11.0</code> branch.<br>
  The conky code is customized for the 800x480 resolution of the panel.
</p>

## Layout

The tree mirrors the install paths:

| Path | What |
|---|---|
| `usr/local/bin/nas-*` | the scripts: `nas-maint`, `nas-backup`, `nas-doctor`, feeders, fan control, framebuffer copy |
| `etc/systemd/system/nas-*` | their units and timers |
| `opt/nas-conky/` | the panel: `poll.lua`, `nas-panel.conf`, test suites |
| `opt/backupservice/` | `nas-backup` test suites |
| `etc/` (other) | tmpfiles, logrotate, module and X config for the panel |
| `usr/src/beadadrm-1.0/` | the panel's DRM driver (DKMS), see below |
| `site.example/` | the shape of the untracked site directory |
| `tools/` | `install` and `scrub` |
| `hooks/` | `pre-commit` and `pre-push` |

Code comments cite design notes and bug numbers (`BUG-074`,
`BACKUP_PLAN.md`) from the author's private notes; those documents are
not part of this repository.

## Site directory

Values that belong to one machine (addresses, user names, drive
serials, the connection whitelist) live outside the code, in
`/etc/nas-stack/site/` (override with `NAS_SITE`). Copy `site.example/`
there and fill it in. A missing site file never stops the panel (it
draws with those rows unknown or unavailable); `nas-doctor` reports it,
and the scripts and `tools/install` refuse with the file's name.

## Install

As root, from a checkout:

    tools/install --dry-run    # list what would change
    tools/install

It copies each file to its path, keeping the file it replaces as
`<file>.bak.<UTC date>`, and does nothing else: reload systemd, restart
units and rebuild the driver by hand afterwards.

## Committing

`tools/scrub` checks a tree, the index or a commit against an untracked
deny list (`site.example/deny-list` shows the format) and the public
identity. Hooks are not cloned, so in each clone, once:

    git config core.hooksPath hooks
    git config user.name  "<public name>"
    git config user.email "<public email>"

Never edit this repository through a web interface: a web commit runs no
hook.

On Windows, git records new files without their executable bit, and
git skips a hook that is not executable. `.gitattributes` keeps every
file LF; after adding a script, run
`git update-index --chmod=+x <file>` (the pre-commit hook refuses a
staged `#!` script that lacks the bit, once the hooks themselves are
executable: check `git ls-files -s hooks` shows 100755).

## License

GPL-2.0-or-later (`LICENSE`), except `usr/src/beadadrm-1.0/`, which
keeps the licensing of its upstream: see that directory's
`README.provenance`.
