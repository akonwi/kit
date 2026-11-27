# Homebrew with Kit Server

The `kit` formula and the `kit-app` cask once Kit for Mac includes `kit` and
Kit Server ([ADR 0076](../../../../docs/adrs/0076-include-the-kit-server-in-the-macos-app.md)).
The release session applies these to `../homebrew-tap` in its own steps:
the formula with the CLI release, the cask with the app release.

## Order

For the first app release that includes Kit Server:

1. Release the CLI that reaches `MIN_KIT` (`v0.68.0`). Its formula update adds
   the [Apple Silicon caveat](#formula-kit).
2. Release the app that includes that CLI.
3. Update the cask to the [shape below](#cask-kit-app) with the published app
   asset.

Later releases keep both shapes; only versions, URLs, and digests change.

## Formula `kit`

The formula stays the installation for Linux, Intel Macs, Macs without the
app, and SSH hosts. Add, after `install`:

```ruby
  def caveats
    return unless OS.mac? && Hardware::CPU.arm?

    <<~EOS
      On Apple Silicon Macs, Kit for Mac includes kit and Kit Server and keeps
      them up to date:
        brew install --cask akonwi/tap/kit-app
      Its Set up Kit checklist replaces this formula, asking before each change.
    EOS
  end
```

## Cask `kit-app`

Homebrew no longer accepts `conflicts_with formula:`; `conflicts_with` takes
only `cask:`, and a cask using `formula:` fails to load. The cask doesn't
declare the conflict. The formula's caveat and Set up Kit move users over.

```ruby
cask "kit-app" do
  version "A.B.C"
  sha256 "<SHA-256 of the published kit_macos-vA.B.C_darwin_arm64.zip>"

  url "https://github.com/akonwi/kit/releases/download/macos-v#{version}/kit_macos-v#{version}_darwin_arm64.zip"
  name "Kit"
  desc "Native desktop client for the Kit coding agent"
  homepage "https://github.com/akonwi/kit"

  livecheck do
    url :url
    regex(/^macos-v?(\d+(?:\.\d+)+)$/i)
    strategy :github_releases
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Kit.app"
  binary "#{appdir}/Kit.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"

  # Homebrew runs this on upgrade and reinstall too, not only on uninstall,
  # including a plain `brew upgrade` when the app is older than the cask. It
  # acts only on the default home. When Kit for Mac's installed server runs
  # there and no session is working or waiting, it stops that server. It
  # then removes ~/.kit/server only when no process runs from it; the rest
  # of ~/.kit stays. A busy server, or anything it can't check, keeps
  # ~/.kit/server. It never fails the uninstall.
  uninstall_preflight do
    kit = "#{appdir}/Kit.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"
    home = File.expand_path("~/.kit")
    server = File.join(home, "server")
    begin
      next unless File.directory?(server)

      root = "#{File.realpath(server)}/"
      # The executables of every process, or nil when ps fails.
      executables = lambda do
        listing = system_command("/bin/ps", args: ["-axwwo", "comm="], must_succeed: false)
        next nil unless listing.success?

        listing.stdout.lines.map(&:strip).reject(&:empty?).map { |path| File.realpath(path) rescue path }
      end
      if File.executable?(kit)
        env = { "KIT_HOME" => home }
        status = system_command(kit, args: ["server", "status", "--json"], env:, print_stderr: false,
                                     must_succeed: false)
        pid = status.success? ? JSON.parse(status.stdout)["pid"].to_i : 0
        command = if pid.positive?
          probe = system_command("/bin/ps", args: ["-wwo", "comm=", "-p", pid.to_s], must_succeed: false)
          probe.success? ? probe.stdout.strip : ""
        else
          ""
        end
        if !command.empty? && (File.realpath(command) rescue command).start_with?(root)
          # Stops that process only while it is idle; exits 3 and leaves it
          # running when it is busy or another server replaced it.
          stop = system_command(kit, args: ["server", "stop", "--if-idle", "--pid", pid.to_s], env:,
                                     print_stderr: false, must_succeed: false)
          opoo stop.stderr.sub(/\Akit: /, "").strip unless stop.success?
        end
      end
      running = executables.call
      if running && running.none? { |path| path.start_with?(root) }
        FileUtils.rm_rf(server)
      else
        opoo "Kit Server keeps running, and #{server} stays. Stop it with `kit server stop`, then reinstall or uninstall again."
      end
    rescue => e
      opoo "Kit Server was left in place: #{e.message}"
    end
  end

  caveats <<~EOS
    Kit for Mac includes kit and Kit Server and updates them with itself. On
    first launch, Set up Kit offers to move this Mac's server and kit command
    over from Homebrew's kit formula, asking before each change.

    Uninstalling, reinstalling, or upgrading this cask stops the Kit Server
    that Kit for Mac installed, but only while no session is working or
    waiting on you, then removes ~/.kit/server once nothing runs from it;
    otherwise both stay. Sessions and settings in ~/.kit stay. A
    ~/.local/bin/kit link that Set up Kit made then leads nowhere until Kit
    for Mac runs again.
  EOS
end
```

Homebrew runs `uninstall_preflight` before it removes `Kit.app`, so the
included `kit` is still there. If it isn't, or it fails, the block stops
nothing. It removes `~/.kit/server` only when `ps` lists no process running
from it, which also covers a server another `kit` started, since that one
runs from elsewhere; when `ps` fails, the folder stays. Kit for Mac installs the server
again the next time it launches.

The block needs `kit server stop --if-idle --pid N`, which the included `kit`
has from CLI `v0.68.0`; `MIN_KIT` keeps every app release that includes Kit
Server at or above it. The PID is checked under the server's startup lock and
idleness by the server itself, so a server that replaced the checked one, or
got busy after the status check, is never stopped. A server that starts from
`~/.kit/server` between the `ps` check and the removal, as when Kit for Mac
launches during the uninstall, would fail; the app installs and starts it
again on its next launch.

## With the formula and the cask both installed

Many users have both. What happens:

- **`brew upgrade`** upgrades the cask only when the installed app is older
  than the cask's version, because of `auto_updates true`
  (`HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS` turns that off); `--greedy`,
  `--greedy-auto-updates`, and `brew reinstall --cask` always do. Each runs
  the uninstall step, which stops the server Kit for Mac installed when it
  is idle. The
  formula upgrades as usual and keeps `$(brew --prefix)/bin/kit`.
- **Kit for Mac updates itself** outside Homebrew, so Homebrew's record of the
  cask stays at the version it installed, and the `binary` link appears only
  when Homebrew installs or reinstalls the cask.
- **Installing or reinstalling the cask while the formula is installed**:
  Homebrew finds the formula's `bin/kit`, warns "It seems there is already a
  Binary at '…/bin/kit' from formula kit; skipping link", and finishes. The
  formula's `kit` stays first on `PATH`.
- **Installing the formula while the cask's link exists**: the formula
  installs, and linking `bin/kit` fails on the existing link, so the cask's
  `kit` stays.
- **Set up Kit's Switch to Kit's kit** runs `brew uninstall akonwi/tap/kit`,
  which removes the formula's `bin/kit`, then links `~/.local/bin/kit` to the
  home's `Current` and adds the `PATH` line when needed. A later cask
  reinstall links `bin/kit` to Kit.app's `kit`, which runs the same `Current`.

## Checks the release session runs

Run `brew audit --cask --strict akonwi/tap/kit-app`, `brew style --cask
akonwi/tap/kit-app`, and `brew audit --strict akonwi/tap/kit` on the real tap
when updating it. They weren't run on these drafts. Tapping a scratch copy
changes the user's Homebrew state.
