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

  # Homebrew runs this on upgrade and reinstall too, not only on uninstall.
  # It stops the default home's server only when Kit for Mac installed the
  # version it runs, then removes ~/.kit/server; sessions and settings in
  # the rest of ~/.kit stay. It never fails the uninstall.
  uninstall_preflight do
    kit = "#{appdir}/Kit.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"
    home = File.expand_path("~/.kit")
    server = File.join(home, "server")
    versions = File.join(server, "Versions")
    begin
      stopped = true
      if File.executable?(kit) && File.directory?(versions)
        env = { "KIT_HOME" => home }
        status = system_command(kit, args: ["server", "status", "--json"], env:, print_stderr: false,
                                     must_succeed: false)
        pid = status.success? ? JSON.parse(status.stdout)["pid"].to_i : 0
        if pid.positive?
          command = system_command("/bin/ps", args: ["-o", "comm=", "-p", pid.to_s], must_succeed: false).stdout.strip
          executable = File.realpath(command) rescue command
          if executable.start_with?("#{File.realpath(versions)}/")
            stopped = system_command(kit, args: ["server", "stop"], env:, print_stderr: false,
                                          must_succeed: false).success?
          end
        end
      end
      if stopped
        FileUtils.rm_rf(server)
      else
        opoo "Kit Server didn't stop, so #{server} stays. Stop it with `kit server stop`, then remove that folder."
      end
    rescue => e
      opoo "Kit Server was left in place: #{e.message}"
    end
  end

  caveats <<~EOS
    Kit for Mac includes kit and Kit Server and updates them with itself. On
    first launch, Set up Kit offers to move this Mac's server and kit command
    over from Homebrew's kit formula, asking before each change.

    Uninstalling or reinstalling this cask, including `brew upgrade --greedy`,
    stops the Kit Server that Kit for Mac installed, even with sessions
    running, and removes ~/.kit/server. Sessions and settings in ~/.kit stay.
    A ~/.local/bin/kit link that Set up Kit made then leads nowhere until Kit
    for Mac runs again.
  EOS
end
```

Homebrew runs `uninstall_preflight` before it removes `Kit.app`, so the
included `kit` is still there. If it isn't, or it fails, the block warns and
leaves the server alone. Kit for Mac installs the server again the next time
it launches.

## With the formula and the cask both installed

Many users have both. What happens:

- **`brew upgrade`** skips the cask, because `auto_updates true`; only
  `--greedy`, `--greedy-auto-updates`, or `brew reinstall --cask` touch it.
  The formula upgrades as usual and keeps `$(brew --prefix)/bin/kit`.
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
