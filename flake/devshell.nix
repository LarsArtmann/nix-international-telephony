# The per-system formatting + devshell surface, imported by flake.nix:
# `pre-commit.settings` (git-hooks.nix), `treefmt` (treefmt-nix) and
# `devShells.default` — the devshell consumes both configs' wrappers.
{
  pkgs,
  config,
}:
{
  pre-commit.settings = {
    hooks = {
      nixfmt.enable = true;
      # statix/deadnix moved to treefmt programs (checks.format +
      # `nix fmt` autofix); nixfmt stays a commit-time hook because
      # commit-time autofix of formatting is its own value.
      # git-hooks.nix HAS a built-in gitleaks hook at this pin: its
      # default args carry the modern CLI shape (`git --pre-commit
      # ...`), and overriding only `entry` merges OUR old-style
      # entry with THOSE args -> `gitleaks protect ... --pre-commit`
      # -> "unknown flag" + usage dump + exit 126 (the CI red since
      # 2026-10-15). Pin args empty so the proven staged scan runs
      # verbatim.
      gitleaks = {
        enable = true;
        name = "gitleaks";
        description = "Scan staged changes for hardcoded secrets";
        entry = "${pkgs.gitleaks}/bin/gitleaks protect --staged --redact";
        args = [ ];
        pass_filenames = false;
      };
      # Keep-a-Changelog decay: one `### <type>` heading per version.
      changelog-headings = {
        enable = true;
        name = "changelog-headings";
        description = "No repeated section headings inside one CHANGELOG version";
        entry = "${pkgs.python3}/bin/python3 ${../tests/changelog_headings.py} CHANGELOG.md";
        files = "CHANGELOG\\.md$";
        pass_filenames = false;
      };
      # Preventive lock-move tripwire (commit-msg stage): a staged
      # webphone rev move without a relock/lock-bump marker in the
      # message dies at the door — the auto-commit daemon never
      # bypasses hooks, and its heuristic messages never carry the
      # marker, so the FIFTH sweep class (2026-10-07, mid-ritual)
      # becomes a blocked commit instead of an attributed-after-
      # the-fact incident. always_run + pass_filenames: git hands
      # commit-msg hooks the message file path, which a `files`
      # filter would mis-match and pass_filenames=false would
      # strip; the script self-gates on what is staged.
      lock-move-guard = {
        enable = true;
        name = "lock-move-guard";
        description = "Staged tracked-input lock moves need a relock/lock-bump marker in the commit message";
        # The wrapper carries PYTHONPATH so the store copy can
        # import its tracked_inputs sibling (the lone-file store
        # path left the import unresolvable — the 2026-11-07
        # commit-msg breakage the self-heal canary class
        # documents).
        entry = "${pkgs.writeShellScript "lock-move-guard-entry" ''
          export PYTHONPATH="${../scripts}"
          exec "${pkgs.python3}/bin/python3" ${../scripts/lock_move_hook.py} "$@"
        ''}";
        stages = [ "commit-msg" ];
        always_run = true;
      };
      # Personal-data gate: real values from the gitignored
      # secrets/scrub-patterns.txt must not reach the tree (use
      # scripts/scrub-check.sh --history before any history surgery).
      scrub-check = {
        enable = true;
        name = "scrub-check";
        description = "Fail when tracked files contain listed personal data";
        entry = "${pkgs.bash}/bin/bash ${../scripts/scrub-check.sh}";
        pass_filenames = false;
      };
    };
  };

  devShells.default = pkgs.mkShellNoCC {
    packages = with pkgs; [
      config.treefmt.build.wrapper
      # Lint binaries BuildFlow orchestrates, pinned to this flake's
      # nixpkgs: without them it falls back to `nix run nixpkgs#X`
      # (registry revision, not the pinned one) — the same formatter
      # version-skew class as the oxfmt/prettier war in .buildflow.yml.
      bandit
      dprint
      lychee
      mypy
      prettier
      ruff
      shellcheck
      vulnix
      python3Packages.pytest
      python3Packages.pyupgrade
      python3Packages.vulture
      gh
      nil
      jq
    ];
    # git-hooks.nix's updater strips all hooks and reinstalls, but
    # `pre-commit install` refuses while ANY core.hooksPath is
    # visible — the global ~/.gitconfig points at a nonexistent
    # .githooks, so every config-regenerating `nix develop` entry
    # (any tracked-file edit) left the repo ungated. Hiding only
    # the global config during the updater lets install land in
    # the default .git/hooks (the script unsets the local value
    # itself) and its final line re-anchors local core.hooksPath
    # there, which wins over the broken global .githooks at commit
    # time. Saved/restored so the user's session env is untouched.
    shellHook = ''
      git_config_global_saved="''${GIT_CONFIG_GLOBAL:-}"
      export GIT_CONFIG_GLOBAL=/dev/null
      ${config.pre-commit.installationScript}
      if [ -n "$git_config_global_saved" ]; then
        export GIT_CONFIG_GLOBAL="$git_config_global_saved"
      else
        unset GIT_CONFIG_GLOBAL
      fi
    '';
  };

  treefmt = {
    projectRootFile = "flake.nix";
    programs = {
      nixfmt.enable = true;
      # statix/deadnix as treefmt programs: same lints, same flags
      # as the runCommands + pre-commit hooks they replace — one
      # checks.format gate and `nix fmt` autofix instead of three
      # parallel surfaces. repeated_keys stays disabled because
      # `services` is deliberately assigned in multiple mkIf-split
      # blocks (freeswitch / nginx / coturn activate under different
      # conditions) which cannot be merged into one attrset. The
      # repo-root statix.toml (restored 2026-10-12; only
      # `disabled` is load-bearing — ignore/nix_version proven
      # inert) carries the same disable for direct `statix check`
      # runs, which never see this treefmt config.
      statix = {
        enable = true;
        disabled-lints = [ "repeated_keys" ];
      };
      deadnix = {
        enable = true;
        no-lambda-pattern-names = true;
      };
      prettier = {
        enable = true;
        includes = [
          "packages/telephony-operator/webroot/*.js"
          "packages/telephony-operator/webroot/*.html"
          "packages/telephony-operator/webroot/*.css"
        ];
      };
    };
  };
}
