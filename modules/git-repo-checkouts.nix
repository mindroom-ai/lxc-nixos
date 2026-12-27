{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.git-repo-checkouts;
in
{
  options.services.git-repo-checkouts = {
    enable = lib.mkEnableOption "managed Git checkouts for runtime repositories";

    repositories = lib.mkOption {
      default = { };
      description = "Named runtime Git checkouts that should exist on the host.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            path = lib.mkOption {
              type = lib.types.str;
              description = "Absolute path for the checkout.";
            };

            url = lib.mkOption {
              type = lib.types.str;
              description = "Git remote URL.";
            };

            branch = lib.mkOption {
              type = lib.types.str;
              description = "Branch to track.";
            };

            rev = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                Optional commit to pin the checkout to. When set and the
                working tree is clean, the service checks out exactly this
                commit (detached HEAD) instead of tracking the branch tip;
                dirty working trees are never touched. updateWhenClean and
                hardResetWhenDiverged only apply when rev is null.
              '';
            };

            user = lib.mkOption {
              type = lib.types.str;
              default = "root";
              description = "Service user used for clone, fetch, checkout, and pull.";
            };

            group = lib.mkOption {
              type = lib.types.str;
              default = "root";
              description = "Service group used for clone, fetch, checkout, and pull.";
            };

            invalidateFrontendDist = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Clean ignored frontend/dist after switching an existing checkout to a different pin.";
            };

            dirMode = lib.mkOption {
              type = lib.types.str;
              default = "0755";
              description = "Mode for the checkout directory created via tmpfiles.";
            };

            updateWhenClean = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Run ff-only pull when the working tree has no local changes.";
            };

            hardResetWhenDiverged = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = ''
                If true and the working tree is clean, reset hard to origin/<branch>
                when local and remote branch histories diverge.
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = lib.mapAttrsToList (
      _name: repo: "d ${repo.path} ${repo.dirMode} ${repo.user} ${repo.group} -"
    ) cfg.repositories;

    systemd.services = lib.mapAttrs' (
      name: repo:
      lib.nameValuePair "git-checkout-${name}" {
        description = "Ensure runtime git checkout: ${name}";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];
        path = with pkgs; [
          bash
          coreutils
          git
          git-lfs
          openssh
        ];
        serviceConfig = {
          Type = "oneshot";
          # Stay "active (exited)" after success so a changed unit (e.g. a
          # bumped pin) is restarted by nixos-rebuild switch.
          RemainAfterExit = true;
          User = repo.user;
          Group = repo.group;
          Restart = "on-failure";
          RestartSec = "10s";
        };
        script = ''
          set -euo pipefail

          repo_path=${lib.escapeShellArg repo.path}
          repo_url=${lib.escapeShellArg repo.url}
          repo_branch=${lib.escapeShellArg repo.branch}
          repo_rev=${lib.escapeShellArg (if repo.rev == null then "" else repo.rev)}
          update_when_clean=${if repo.updateWhenClean then "1" else "0"}
          hard_reset_when_diverged=${if repo.hardResetWhenDiverged then "1" else "0"}

          # Make sure the pinned commit exists locally; a rev can be ahead of
          # the last fetched branch tip (GitHub allows fetching bare commits).
          ensure_rev_present() {
            if ! git -C "$repo_path" rev-parse --verify --quiet "$repo_rev^{commit}" >/dev/null; then
              git -C "$repo_path" fetch origin "$repo_rev"
            fi
          }

          if [ ! -d "$repo_path/.git" ]; then
            if [ -d "$repo_path" ] && [ -n "$(ls -A "$repo_path")" ]; then
              echo "Refusing to clone into non-empty non-git directory: $repo_path" >&2
              exit 1
            fi
            mkdir -p "$repo_path"
            git clone --origin origin --branch "$repo_branch" "$repo_url" "$repo_path"
            if [ -n "$repo_rev" ]; then
              ensure_rev_present
              git -C "$repo_path" checkout --detach "$repo_rev"
            fi
            exit 0
          fi

          git -C "$repo_path" remote set-url origin "$repo_url"
          git -C "$repo_path" fetch --prune origin "$repo_branch"

          if [ -n "$repo_rev" ]; then
            if [ -n "$(git -C "$repo_path" status --porcelain)" ]; then
              echo "Working tree has local changes; leaving $repo_path untouched."
              exit 0
            fi
            ensure_rev_present
            if [ "$(git -C "$repo_path" rev-parse HEAD)" = "$(git -C "$repo_path" rev-parse "$repo_rev^{commit}")" ]; then
              exit 0
            fi
            echo "Checking out pinned revision $repo_rev in $repo_path."
            # Clean first: once HEAD matches the pin, a retry skips this step.
            ${lib.optionalString repo.invalidateFrontendDist ''
              git -C "$repo_path" clean -fdX -- frontend/dist
            ''}
            git -C "$repo_path" checkout --detach "$repo_rev"
            exit 0
          fi

          if git -C "$repo_path" show-ref --verify --quiet "refs/heads/$repo_branch"; then
            git -C "$repo_path" checkout "$repo_branch"
          else
            git -C "$repo_path" checkout -b "$repo_branch" --track "origin/$repo_branch"
          fi

          if [ "$update_when_clean" = "1" ]; then
            if [ -n "$(git -C "$repo_path" status --porcelain)" ]; then
              echo "Working tree has local changes; skipping pull for $repo_path."
            else
              local_head="$(git -C "$repo_path" rev-parse HEAD)"
              remote_head="$(git -C "$repo_path" rev-parse "origin/$repo_branch")"

              if [ "$local_head" = "$remote_head" ]; then
                exit 0
              fi

              if git -C "$repo_path" merge-base --is-ancestor "$local_head" "$remote_head"; then
                git -C "$repo_path" pull --ff-only origin "$repo_branch"
              elif [ "$hard_reset_when_diverged" = "1" ]; then
                echo "Branch diverged; resetting $repo_path to origin/$repo_branch."
                git -C "$repo_path" reset --hard "origin/$repo_branch"
              else
                echo "Branch diverged for $repo_path; refusing to update without hardResetWhenDiverged." >&2
                exit 1
              fi
            fi
          fi
        '';
      }
    ) cfg.repositories;
  };
}
