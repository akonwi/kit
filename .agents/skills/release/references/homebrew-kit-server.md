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
    return if !OS.mac? || !Hardware::CPU.arm?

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

  # Only ~/.kit/server, which Kit for Mac installs; the rest of ~/.kit is
  # shared with the kit formula.
  zap trash: "~/.kit/server"

  caveats <<~EOS
    Kit for Mac includes kit and Kit Server and updates them with itself. On
    first launch, Set up Kit offers to move this Mac's server and kit command
    over from Homebrew's kit formula, asking before each change.

    Uninstalling this cask leaves Kit Server running from ~/.kit/server, and a
    ~/.local/bin/kit link Set up Kit made keeps working. To remove them too,
    run `kit server stop`, then `brew uninstall --zap --cask kit-app`, and
    remove ~/.local/bin/kit. Sessions and settings in ~/.kit stay.
  EOS
end
```

The cask has no uninstall step, by choice. Homebrew's `uninstall_preflight`
block is deprecated. `uninstall_preflight_steps` could run a command that
decides for itself, but in a sandbox whose `HOME` is a temporary folder, so
that command would have to be handed or recover the real Kit home, with
declared access to it and network access to reach the server. It would also
run on every upgrade and reinstall. Leaving the server alone is simpler and
never cuts off running work. Upgrades and
reinstalls keep the running server, and the new app installs its newer
server when it launches. A plain uninstall leaves the server running from
`~/.kit/server`; `zap` removes that folder, and the caveat says to run
`kit server stop` first.

## With the formula and the cask both installed

Many users have both. What happens:

- **`brew upgrade`** upgrades the cask only when the installed app is older
  than the cask's version, because of `auto_updates true`
  (`HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS` turns that off); `--greedy`,
  `--greedy-auto-updates`, and `brew reinstall --cask` always do. None of
  them stops the server. The formula upgrades as usual and keeps
  `$(brew --prefix)/bin/kit`.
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
  home's `Current`. When `~/.local/bin` isn't on `PATH`, the item shows the
  line to add to the shell profile. A later cask
  reinstall links `bin/kit` to Kit.app's `kit`, which runs the same `Current`.

## Checks the release session runs

Run `brew audit --cask --strict akonwi/tap/kit-app`, `brew style --cask
akonwi/tap/kit-app`, and `brew audit --strict akonwi/tap/kit` on the real tap
when updating it. They weren't run on these drafts. Tapping a scratch copy
changes the user's Homebrew state.
