<h1>nas-stack<small><br>
  Monitoring, maintenance and backups for a home-built ZFS NAS on Debian 12
</small></h1>

<p>
  nas-stack is the software that runs one home NAS: eight hard drives in a
  ZFS RAIDZ2 pool, watched and maintained by a set of small programs, with
  everything reported on a 5-inch USB status panel in the front of the case
  and in a GUI on the desktop, a phone or a laptop.<br>
  It covers the whole life of the box: health monitoring, scheduled scrubs and
  SMART self-tests, OS backups in three tiers with file-level restore, fan
  control, and a self-check that confirms every part is actually running.
</p>

<p>
  <b>Built with:</b> POSIX shell, Python 3, Lua (conky), C (a Linux DRM
  driver, DKMS), systemd units and timers, ZFS, OpenSSH, GTK/WebKit and
  plain HTML/JS.
</p>

<p align="center">
  <img src="docs/panel.png" width="800" alt="The 800x480 status panel: pool state, CPU, temperatures, drive health, network connections">
  <br><small>The status panel (a test render: the connection rows use documentation addresses)</small>
</p>

<h2>What it does</h2>
<ul>
<li>Color-coded CPU activity and temperature monitoring, per core</li>
<li>Storage usage for the pool, its datasets and the boot disk</li>
<li>Scheduled scrubs and SMART self-tests, with retry limits and operator overrides</li>
<li>Weekly OS backups in three tiers: ZFS snapshots on the pool, an encrypted copy on the boot disk, and an on-demand sync to an offline, bootable rescue SSD</li>
<li>A latching health-events counter, so a fault stays visible until acknowledged</li>
<li>Drive-bay fan regulation from the hottest drive's temperature</li>
<li>Network activity and a classified list of live connections</li>
<li>A desktop and remote GUI whose buttons can start maintenance only when it is safe to</li>
<li>Self-monitoring: <code>nas-doctor</code> checks that every unit, timer, feeder and file is live</li>
</ul>

<h2>Architecture</h2>
<p align="center">
  <img src="docs/architecture.svg" width="1000" alt="Architecture: hardware, systemd jobs, shared state, the display pipeline and the GUI">
</p>
<p>
  Jobs that need root or that are slow (SMART health and self-tests, pool
  health, scrubs, backups) run from systemd timers and write small state files
  that the display reads. The display itself runs only a few quick read-only
  commands (<code>zpool list</code>, <code>zfs list</code>, <code>df</code>),
  every 30 to 60 seconds.<br>
  conky draws into a headless X server, and <code>nas-fbcopy</code> copies each
  changed frame to the panel through a patched DRM driver.<br>
  The GUI reads an allowlisted export of the same state. Its buttons never run
  anything directly: a press is written to a spool, and a separate service
  re-checks every condition before it starts a job.
</p>

<h2>Engineering highlights</h2>
<ul>
<li><b>Unknown is not shown as healthy.</b> Health readings that are missing,
  stale or unparseable fall back to grey, and a check that cannot get an answer (a <code>zpool status</code>
  that times out, say) counts as "unknown", which makes gates refuse rather
  than proceed.</li>
<li><b>Safe file handling.</b> Every state file is written to a temporary file
  and renamed into place, so readers never see half a file; writers to the shared
  events log hold a lock.</li>
<li><b>Maintenance on fixed anchors.</b> Each task has a calendar anchor and a
  tolerance window. A missed window is retried for a few days and then waits for
  the next anchor: no growing backlog after an outage. Failures are counted per
  anchor and capped, and the operator can suspend, skip or force any task.</li>
<li><b>Three backup tiers.</b> A weekly capture of the OS is kept as ZFS
  snapshots on the pool; each snapshot is also sent with <code>zfs send</code>,
  encrypted, to a recovery partition on the boot disk; and
  <code>tier3-sync</code> copies the latest capture to an offline, bootable
  rescue SSD on demand. Each capture includes the boot disk's partition table
  and a record of which disk it came from.</li>
<li><b>A narrow remote surface.</b> Remote GUI devices reach the box only
  through a dedicated <code>sshd</code> whose forced command accepts a short
  allowlist of requests; the web server listens on localhost only, inside a
  systemd sandbox.</li>
<li><b>Machine values kept out of the code.</b> Addresses, user names and drive
  serials live in an untracked site directory, and the commit hooks check every
  commit against a deny list before it can be made or pushed.</li>
</ul>

<h2>Testing</h2>
<p>
  28 fixture suites, more than 1,800 checks. Most run the real scripts against
  fake versions of <code>zpool</code>, <code>smartctl</code>,
  <code>systemctl</code> and the clock, in a scratch directory. A new check
  counts only after it has been shown to fail on a deliberately broken copy of
  the code.
</p>
<pre>
bash opt/nas-conky/SCRUB_TESTS.sh
</pre>
<p>
  The suites are run as root on the box itself: some change file owners or
  drop to an unprivileged user, and <code>DOCTOR_HINT_TESTS.sh</code> reads
  the installed units and files. Two kinds go further.
  <code>REPLACE_TESTS.sh</code> builds a throwaway file-backed ZFS pool (never
  the real one) to rehearse a drive replacement.
  <code>LIVE_CONKY_TEST.sh</code> and <code>LIVE_SPOOL_TEST.sh</code> check
  the running system and are meant to be run by hand on the box itself.
</p>

<h2>Status display</h2>
<p>
  The panel is a BeadaPanel 5C, an 800x480 USB LCD. The existing Linux driver was
  built to make it a second monitor for the desktop and needed significant
  changes; it now runs independently of the desktop environment.<br>
  The conky layout is tuned to the panel's 800x480 resolution.
</p>

<h2>Repository layout</h2>
<p>The tree mirrors the install paths.</p>
<table>
<tr><th>Path</th><th>What</th></tr>
<tr><td><code>usr/local/bin/nas-*</code></td><td>the programs: <code>nas-maint</code>, <code>nas-backup</code>, <code>nas-doctor</code>, the feeders, fan control, framebuffer copy, the GUI's export, web server and request handler</td></tr>
<tr><td><code>usr/local/sbin/nas-remote-gate</code></td><td>the forced command for remote devices</td></tr>
<tr><td><code>etc/systemd/system/</code></td><td>units and timers</td></tr>
<tr><td><code>etc/</code> (other)</td><td>tmpfiles, logrotate, sshd, module and X configuration</td></tr>
<tr><td><code>opt/nas-conky/</code></td><td>the panel (<code>poll.lua</code>, <code>nas-panel.conf</code>) and the maintenance and panel test suites</td></tr>
<tr><td><code>opt/nas-gui/</code></td><td>the GUI bundle and its test suites</td></tr>
<tr><td><code>opt/backupservice/</code></td><td>backup test suites</td></tr>
<tr><td><code>usr/src/beadadrm-1.1/</code></td><td>the panel's DRM driver (DKMS)</td></tr>
<tr><td><code>device/</code></td><td>the helper a laptop or phone runs to show the GUI</td></tr>
<tr><td><code>site.example/</code></td><td>the shape of the untracked site directory</td></tr>
<tr><td><code>tools/</code></td><td><code>install</code>, <code>scrub</code> and <code>mkfont</code></td></tr>
<tr><td><code>hooks/</code></td><td><code>pre-commit</code> and <code>pre-push</code></td></tr>
<tr><td><code>docs/</code></td><td>the images in this README</td></tr>
</table>
<p>
  Code comments cite design notes and bug numbers (<code>BUG-074</code>,
  <code>BACKUP_PLAN.md</code>) from the author's private notes; those documents
  are not part of this repository.
</p>

<h2>Setup</h2>
<p>
  <b>Site directory.</b> Values that belong to one machine (addresses, user names,
  drive serials, the connection whitelist) live outside the code, in
  <code>/etc/nas-stack/site/</code> (override with <code>NAS_SITE</code>). Copy
  <code>site.example/</code> there and fill it in. A missing site file never stops
  the panel (it draws those rows as unknown); <code>nas-doctor</code> reports it,
  and the scripts and <code>tools/install</code> refuse with the file's name.
</p>
<p><b>Install.</b> As root, from a checkout:</p>
<pre>
tools/install --dry-run    # list what would change
tools/install
</pre>
<p>
  It copies each file to its path, keeping the file it replaces as
  <code>&lt;file&gt;.bak.&lt;UTC date&gt;</code> (with <code>.disabled</code>
  added under <code>/etc/logrotate.d</code>, so logrotate skips it), and does
  nothing else: reload
  systemd, restart units and rebuild the driver by hand afterwards.
</p>
<p>
  <b>Scope.</b> This is one household's working setup, published as a worked
  example rather than a product. It assumes the hardware it was written for: a
  Mini-ITX build with eight drives in RAIDZ2 and a BeadaPanel 5C.
</p>
<p>
  Contributing, commit hooks and the privacy checks: see
  <a href="CONTRIBUTING.md">CONTRIBUTING.md</a>.
</p>

<h2>Credits and trademarks</h2>
<p>
  This project is unofficial. It is not affiliated with, sponsored by or endorsed
  by the maker of the BeadaPanel display, nor by the author of the driver it
  derives from. BeadaPanel is its owner's trademark, named here only to say which
  hardware the code was made for.<br>
  The driver is a derivative of <a href="https://github.com/JT365/beada">JT365/beada</a>
  on its <code>ub-6.11.0</code> branch.
</p>

<h2>License</h2>
<p>
  GPL-2.0-or-later (<code>LICENSE</code>), except <code>usr/src/beadadrm-1.1/</code>,
  which keeps the licensing of its upstream: see that directory's
  <code>README.provenance</code>.
</p>
